import CryptoKit
import Foundation
import SwiftData

private enum BackgroundExemplarWriteOutcome: Sendable {
    case written
    case deleted
    case missing
}

private struct PersistedDictionaryWordSuppressionSnapshot: Sendable {
    let id: UUID
    let spoken: String
    let written: String
    let isAutoLearned: Bool
    let isSuppressed: Bool
    let timestamp: Date
}

/// An edited dictation span accepted as a reusable style exemplar, surfaced
/// once so the user knows Resonant learned from the edit and can undo it.
struct EditExemplarActivation: Equatable, Sendable {
    let eventID: UUID
    let before: String
    let after: String
    let surfaceName: String?
}

/// Metadata for a newly persisted correction event that qualified as an edit exemplar.
struct RecordedEditExemplarInfo: Equatable, Sendable {
    let eventID: UUID
    let exemplar: DictationEditExemplar
    let surfaceName: String?
}

/// Extracts a concise before -> after summary from a pasted -> edited pair
/// while preserving case and punctuation edits.
enum EditExemplarDiffSummary {
    static let maxSideCharacters = 42

    static func summarize(original: String, edited: String) -> (before: String, after: String)? {
        let origTrimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let editTrimmed = edited.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !origTrimmed.isEmpty, !editTrimmed.isEmpty, origTrimmed != editTrimmed else {
            return nil
        }

        let origTokens = origTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let editTokens = editTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !origTokens.isEmpty, !editTokens.isEmpty else {
            return nil
        }

        var prefix = 0
        while prefix < origTokens.count, prefix < editTokens.count, origTokens[prefix] == editTokens[prefix] {
            prefix += 1
        }

        var suffix = 0
        while prefix + suffix < origTokens.count,
              prefix + suffix < editTokens.count,
              origTokens[origTokens.count - 1 - suffix] == editTokens[editTokens.count - 1 - suffix] {
            suffix += 1
        }

        var origStart = prefix
        var origEnd = origTokens.count - suffix
        var editStart = prefix
        var editEnd = editTokens.count - suffix

        // Pull one adjacent anchor token when an edit is a pure insertion or deletion.
        if origStart >= origEnd || editStart >= editEnd {
            if origStart > 0 && editStart > 0 {
                origStart -= 1
                editStart -= 1
            } else if origEnd < origTokens.count && editEnd < editTokens.count {
                origEnd += 1
                editEnd += 1
            }
        }

        let rawBefore = origTokens[origStart..<origEnd].joined(separator: " ")
        let rawAfter = editTokens[editStart..<editEnd].joined(separator: " ")
        let before = truncate(rawBefore.isEmpty ? origTrimmed : rawBefore)
        let after = truncate(rawAfter.isEmpty ? editTrimmed : rawAfter)
        guard before != after, !before.isEmpty, !after.isEmpty else {
            return nil
        }
        return (before, after)
    }

    private static func truncate(_ text: String) -> String {
        guard text.count > maxSideCharacters else { return text }
        let limit = maxSideCharacters - 1
        let prefix = String(text.prefix(limit))
        if let lastSpace = prefix.lastIndex(of: " "), lastSpace > prefix.startIndex {
            return String(prefix[..<lastSpace]) + "…"
        }
        return prefix + "…"
    }
}

/// Ensures style exemplars preserve meaning across negation, factual substitutions,
/// and semantic numeric markers (sign, currency, percentage) across Swift and Windows.
enum EditExemplarSemanticGuard {
    private static let discourseFillers: Set<String> = [
        "please", "kindly", "um", "uh", "hey", "hi", "hello", "thanks", "cheers", "regards",
    ]
    private static let leadingFirstPersonAuxiliaries: Set<String> = [
        "will", "am", "have", "would",
    ]
    private static let semanticNumericSymbols: Set<Character> = [
        "+", "-", "\u{2212}", "%", "\u{2030}", "\u{2031}",
        "$", "€", "£", "¥", "₹", "¢", "₩", "₽", "₪", "₿",
        "<", ">", "=", "≠", "≤", "≥", "±", "°",
    ]
    private static let standaloneSemanticSymbols: Set<Character> =
        semanticNumericSymbols.subtracting(["-"])
    private static let outerWrapperPunctuation: Set<Character> = [
        "(", ")", "[", "]", "{", "}", "\"", "'", "\u{2018}", "\u{2019}", ",", ";", ":",
    ]
    private static let contractionExpansions: [String: [String]] = [
        "i'm": ["i", "am"], "i'll": ["i", "will"], "i've": ["i", "have"], "i'd": ["i", "would"],
        "you're": ["you", "are"], "you'll": ["you", "will"], "you've": ["you", "have"], "you'd": ["you", "would"],
        "we're": ["we", "are"], "we'll": ["we", "will"], "we've": ["we", "have"], "we'd": ["we", "would"],
        "they're": ["they", "are"], "they'll": ["they", "will"], "they've": ["they", "have"], "they'd": ["they", "would"],
        "he's": ["he", "is"], "she's": ["she", "is"], "he'll": ["he", "will"], "she'll": ["she", "will"],
        "it's": ["it", "is"], "that's": ["that", "is"], "there's": ["there", "is"],
        "what's": ["what", "is"], "who's": ["who", "is"], "here's": ["here", "is"],
        "let's": ["let", "us"],
        "cannot": ["can", "not"], "can't": ["can", "not"], "won't": ["will", "not"],
        "don't": ["do", "not"], "doesn't": ["does", "not"], "didn't": ["did", "not"],
        "isn't": ["is", "not"], "aren't": ["are", "not"], "wasn't": ["was", "not"], "weren't": ["were", "not"],
        "haven't": ["have", "not"], "hasn't": ["has", "not"], "hadn't": ["had", "not"],
        "shouldn't": ["should", "not"], "wouldn't": ["would", "not"], "couldn't": ["could", "not"], "mustn't": ["must", "not"],
        "okay": ["ok"],
        "gonna": ["going", "to"], "wanna": ["want", "to"],
    ]

    static func verifiedCandidate(original: String, edited: String) -> DictationEditExemplar? {
        guard let candidate = DictationEditExemplarFilter.candidate(
            original: original,
            edited: edited
        ), preservesMeaning(original: candidate.original, edited: candidate.edited) else {
            return nil
        }
        return candidate
    }

    static func preservesMeaning(original: String, edited: String) -> Bool {
        let beforeCanon = canonicalizeStyleTokens(original)
        let afterCanon = canonicalizeStyleTokens(edited)
        guard !beforeCanon.isEmpty, !afterCanon.isEmpty else { return false }
        if beforeCanon == afterCanon { return true }
        let coreBefore = beforeCanon.filter { !discourseFillers.contains($0) }
        let coreAfter = afterCanon.filter { !discourseFillers.contains($0) }
        guard !coreBefore.isEmpty, !coreAfter.isEmpty else { return false }
        let beforeSlice = coreBefore[...]
        let afterSlice = coreAfter[...]
        return beforeSlice == afterSlice
            || droppingOptionalLeadingFirstPerson(coreBefore) == afterSlice
            || beforeSlice == droppingOptionalLeadingFirstPerson(coreAfter)
    }

    private static func droppingOptionalLeadingFirstPerson(_ tokens: [String]) -> ArraySlice<String> {
        guard tokens.count >= 2,
              tokens[0] == "i",
              leadingFirstPersonAuxiliaries.contains(tokens[1]) else {
            return tokens[...]
        }
        return tokens.dropFirst()
    }

    private static func isStandaloneMinusToken(_ raw: String) -> Bool {
        var slice = raw[...]
        while let first = slice.first, outerWrapperPunctuation.contains(first) {
            slice = slice.dropFirst()
        }
        while let last = slice.last, outerWrapperPunctuation.contains(last) {
            slice = slice.dropLast()
        }
        return slice == "-"
    }

    private struct StyleAlignmentToken {
        let surface: String
        let canonical: String
        let isContractionPart: Bool
    }

    static func alignedChangedTokenPairs(
        original: String,
        edited: String
    ) -> [(spoken: String, written: String)] {
        let orig = styleAlignmentTokens(original)
        let edit = styleAlignmentTokens(edited)
        guard !orig.isEmpty, !edit.isEmpty, orig.count <= 256, edit.count <= 256 else {
            return []
        }

        let rows = orig.count
        let cols = edit.count
        var dp = Array(repeating: Array(repeating: 0, count: cols + 1), count: rows + 1)
        for i in stride(from: rows - 1, through: 0, by: -1) {
            for j in stride(from: cols - 1, through: 0, by: -1) {
                if orig[i].canonical == edit[j].canonical {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var anchors: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < rows && j < cols {
            if orig[i].canonical == edit[j].canonical {
                anchors.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        var results: [(spoken: String, written: String)] = []
        var seen: Set<String> = []
        func emit(_ spoken: String, _ written: String) {
            guard !spoken.isEmpty, !written.isEmpty, spoken != written else { return }
            let key = "\(spoken.lowercased())\u{1F}\(written)"
            if seen.insert(key).inserted {
                results.append((spoken: spoken, written: written))
            }
        }

        var runOrig: [String] = []
        var runEdit: [String] = []
        func flushRun() {
            if runOrig.count >= 2 && runOrig.count <= 4 {
                emit(runOrig.joined(separator: " "), runEdit.joined(separator: " "))
            }
            runOrig.removeAll(keepingCapacity: true)
            runEdit.removeAll(keepingCapacity: true)
        }

        var prevOrig = 0
        var prevEdit = 0
        for (ai, aj) in anchors + [(rows, cols)] {
            if ai > prevOrig || aj > prevEdit {
                flushRun()
                let aGap = orig[prevOrig..<ai]
                let bGap = edit[prevEdit..<aj]
                if !aGap.isEmpty && !bGap.isEmpty {
                    if aGap.count == bGap.count {
                        for (a, b) in zip(aGap, bGap) where a.isContractionPart == b.isContractionPart || aGap.count == 1 {
                            emit(a.surface, b.surface)
                        }
                    }
                    if aGap.count <= 3 && bGap.count <= 3
                        && aGap.allSatisfy({ !$0.isContractionPart })
                        && bGap.allSatisfy({ !$0.isContractionPart }) {
                        emit(
                            aGap.map(\.surface).joined(separator: " "),
                            bGap.map(\.surface).joined(separator: " ")
                        )
                    }
                }
            }
            if ai < rows && aj < cols {
                let a = orig[ai]
                let b = edit[aj]
                if a.isContractionPart == b.isContractionPart && a.surface != b.surface {
                    emit(a.surface, b.surface)
                    if !a.isContractionPart {
                        runOrig.append(a.surface)
                        runEdit.append(b.surface)
                    } else {
                        flushRun()
                    }
                } else {
                    flushRun()
                }
            } else {
                flushRun()
            }
            prevOrig = ai + 1
            prevEdit = aj + 1
        }
        return results
    }

    private static func canonicalizeStyleTokens(_ text: String) -> [String] {
        styleAlignmentTokens(text).map(\.canonical)
    }

    private static func styleAlignmentTokens(_ text: String) -> [StyleAlignmentToken] {
        let visible = text.replacingOccurrences(
            of: #"\[redacted-[^\]]+\]"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        let rawTokens = visible.split(whereSeparator: \.isWhitespace).map(String.init)
        var expanded: [StyleAlignmentToken] = []
        var tokenIndex = 0
        while tokenIndex < rawTokens.count {
            if isStandaloneMinusToken(rawTokens[tokenIndex]), tokenIndex + 1 < rawTokens.count {
                let nextSurface = normalizeSemanticStyleTokenPreservingCase(rawTokens[tokenIndex + 1])
                let nextClean = normalizeApostrophesForMatching(nextSurface).lowercased()
                if nextClean.contains(where: \.isNumber) {
                    if !nextClean.hasPrefix("-"), !nextClean.hasPrefix("+"), !nextClean.hasPrefix("\u{2212}") {
                        expanded.append(StyleAlignmentToken(
                            surface: "-\(nextSurface)",
                            canonical: "-\(nextClean)",
                            isContractionPart: false
                        ))
                        tokenIndex += 2
                        continue
                    }
                    expanded.append(StyleAlignmentToken(surface: "-", canonical: "-", isContractionPart: false))
                    tokenIndex += 1
                    continue
                }
                if nextClean.count == 1,
                   let symbol = nextClean.first,
                   standaloneSemanticSymbols.contains(symbol),
                   tokenIndex + 2 < rawTokens.count,
                   normalizeSemanticStyleToken(rawTokens[tokenIndex + 2]).contains(where: \.isNumber) {
                    expanded.append(StyleAlignmentToken(surface: "-", canonical: "-", isContractionPart: false))
                    tokenIndex += 1
                    continue
                }
                tokenIndex += 1
                continue
            }
            let surface = normalizeSemanticStyleTokenPreservingCase(rawTokens[tokenIndex])
            let clean = normalizeApostrophesForMatching(surface).lowercased()
            tokenIndex += 1
            guard !clean.isEmpty else { continue }
            if let mapped = contractionExpansions[clean] {
                let isPart = mapped.count > 1
                for part in mapped {
                    expanded.append(StyleAlignmentToken(
                        surface: surface,
                        canonical: part,
                        isContractionPart: isPart
                    ))
                }
            } else {
                expanded.append(StyleAlignmentToken(
                    surface: surface,
                    canonical: clean,
                    isContractionPart: false
                ))
            }
        }
        var collapsed: [StyleAlignmentToken] = []
        collapsed.reserveCapacity(expanded.count)
        var index = 0
        while index < expanded.count {
            if index + 1 < expanded.count,
               expanded[index].canonical == "thank",
               expanded[index + 1].canonical == "you" {
                collapsed.append(StyleAlignmentToken(
                    surface: "\(expanded[index].surface) \(expanded[index + 1].surface)",
                    canonical: "thanks",
                    isContractionPart: false
                ))
                index += 2
            } else {
                collapsed.append(expanded[index])
                index += 1
            }
        }
        return collapsed
    }

    nonisolated static func normalizeApostrophesForMatching(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
    }

    private static func isApostrophe(_ character: Character) -> Bool {
        character == "'" || character == "\u{2018}" || character == "\u{2019}"
    }

    private static func normalizeSemanticStyleToken(_ raw: String) -> String {
        normalizeApostrophesForMatching(normalizeSemanticStyleTokenPreservingCase(raw)).lowercased()
    }

    private static func normalizeSemanticStyleTokenPreservingCase(_ raw: String) -> String {
        let hasDigit = raw.contains(where: \.isNumber)
        let allowedSymbols = hasDigit ? semanticNumericSymbols : standaloneSemanticSymbols
        var slice = raw[...]
        while let first = slice.first {
            let preserveDecimalDot = first == "." && (slice.dropFirst().first?.isNumber == true)
            guard !preserveDecimalDot,
                  !first.isLetter && !first.isNumber && !isApostrophe(first) && !allowedSymbols.contains(first) else {
                break
            }
            slice = slice.dropFirst()
        }
        while let last = slice.last,
              !last.isLetter && !last.isNumber && !isApostrophe(last) && !allowedSymbols.contains(last) {
            slice = slice.dropLast()
        }
        while let first = slice.first, isApostrophe(first) {
            slice = slice.dropFirst()
        }
        while let last = slice.last, isApostrophe(last) {
            slice = slice.dropLast()
        }
        return String(slice)
    }
}

enum ProtectedURLHostValidator {
    static func isValidHost(_ rawHost: Substring) -> Bool {
        let host = rawHost.hasSuffix(".") ? rawHost.dropLast() : rawHost
        guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix(".") else { return false }
        if host.lowercased() == "localhost" {
            return true
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty }) else { return false }
        if labels.count == 4 && labels.allSatisfy({ label in
            !label.isEmpty
                && label.count <= 3
                && label.allSatisfy { $0.isASCII && $0.isNumber }
                && (label.count == 1 || label.first != "0")
                && UInt8(label) != nil
        }) {
            return true
        }
        guard labels.count >= 2 else { return false }
        for label in labels.dropLast() {
            guard (1...63).contains(label.count),
                  let first = label.first,
                  let last = label.last,
                  first.isLetter || first.isNumber,
                  last.isLetter || last.isNumber,
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                return false
            }
        }
        guard let tld = labels.last else { return false }
        let lowerTLD = tld.lowercased()
        if lowerTLD.hasPrefix("xn--") {
            let body = lowerTLD.dropFirst(4)
            return (6...63).contains(tld.count)
                && !body.isEmpty
                && body.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                && body.first != "-"
                && body.last != "-"
        }
        return (2...63).contains(tld.count) && tld.allSatisfy(\.isLetter)
    }
}

extension MemoryNote {
    static func editLearned(_ activation: EditExemplarActivation) -> MemoryNote {
        let trimmedBefore = activation.before.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAfter = activation.after.trimmingCharacters(in: .whitespacesAndNewlines)
        let pair = WordLearningPair(spoken: trimmedBefore, written: trimmedAfter)
        return MemoryNote(
            signal: .editLearned,
            text: trimmedAfter,
            pair: pair,
            undoToken: activation.eventID.uuidString,
            noveltyKey: Self.editLearnedDigest(before: trimmedBefore, after: trimmedAfter),
            surfaceName: activation.surfaceName
        )
    }

    private static func editLearnedDigest(before: String, after: String) -> String {
        opaquePreferenceDigest("\(before)\u{1F}\(after)")
    }

    private static func opaquePreferenceDigest(_ payload: String) -> String {
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func preferenceFormatHabit(
        id: UUID,
        category: FormatCorrectionCategory,
        scopeKey: String,
        preferredValue: String
    ) -> MemoryNote {
        let value = preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let opaqueDigest = opaquePreferenceDigest("\(scope.lowercased())\u{1F}\(value.lowercased())")
        let rawNovelty = "\(category.rawValue):\(scope.lowercased()):\(value.lowercased())"
        switch category {
        case .emailCasing:
            return .formatHabit(
                written: "Email casing your way",
                preferenceID: id.uuidString,
                noveltyKey: "emailCasing:\(opaqueDigest)"
            )
        case .phoneStyle:
            return .formatHabit(
                written: "Phone numbers your way",
                preferenceID: id.uuidString,
                noveltyKey: "phoneStyle:\(opaqueDigest)"
            )
        case .wordCasing:
            if DictationEditExemplarSanitizer.containsSensitiveLearningText(value) {
                return .formatHabit(
                    written: "Casing your way",
                    preferenceID: id.uuidString,
                    noveltyKey: "wordCasing:\(opaqueDigest)"
                )
            }
            let isLowercase = value.lowercased() == value
            return .formatHabit(
                spoken: isLowercase ? nil : value.lowercased(),
                written: isLowercase ? "Writes \(value)" : value,
                preferenceID: id.uuidString,
                noveltyKey: rawNovelty
            )
        case .urlExpansionRevert:
            if DictationEditExemplarSanitizer.containsSensitiveLearningText(value) || scope.contains("@") {
                return .formatHabit(
                    written: "Keeps words as spoken",
                    preferenceID: id.uuidString,
                    noveltyKey: "urlExpansionRevert:\(opaqueDigest)"
                )
            }
            let hasHost = !scope.isEmpty && scope != FormatCorrectionClassifier.globalScope
            return .formatHabit(
                spoken: hasHost ? scope : nil,
                written: hasHost ? value : "Keeps \(value) as a word",
                preferenceID: id.uuidString,
                noveltyKey: rawNovelty
            )
        case .punctuation:
            return .formatHabit(
                written: "Punctuation your way",
                preferenceID: id.uuidString,
                noveltyKey: rawNovelty
            )
        }
    }
}

extension DictationEditExemplarSanitizer {
    static func containsSensitiveLearningText(_ text: String) -> Bool {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar)
                || (0x200B...0x200F).contains(scalar.value)
                || (0x202A...0x202E).contains(scalar.value)
                || (0x2060...0x206F).contains(scalar.value)
                || scalar.value == 0xFEFF
                || scalar.value == 0x3C
                || scalar.value == 0x3E
                || scalar.value == 0x60 {
                return true
            }
        }
        if raw.contains("@") || raw.contains("://") {
            return true
        }
        let sanitized = sanitize(raw)
        return sanitized.contains("[redacted-email]")
            || sanitized.contains("[redacted-url]")
            || sanitized.contains("[redacted-phone]")
            || sanitized.contains("[redacted-identifier]")
            || sanitized.contains("[redacted-prompt]")
    }

    static func isSensitiveLearningPair(spoken: String, written: String) -> Bool {
        containsSensitiveLearningText(spoken) || containsSensitiveLearningText(written)
    }

    static func filterSafeCandidates(
        _ candidates: [CorrectionDiffEngine.Candidate]
    ) -> [CorrectionDiffEngine.Candidate] {
        candidates.filter { !isSensitiveLearningPair(spoken: $0.spoken, written: $0.written) }
    }
}

extension PersonalizationMemoryStore {
    func persistCorrectionEventOrRollBack(_ event: DictationCorrectionEventSnapshot) async -> Bool {
        guard let dataStore else { return true }
        let outcome = await dataStore.performBackgroundWrite { modelContext in
            modelContext.insert(Self.model(from: event))
            return BackgroundExemplarWriteOutcome.written
        }
        guard outcome == .written else {
            recentEditExemplars.removeAll { $0.eventID == event.id }
            return false
        }
        return true
    }

    func performRecordFeedback(_ event: DictationFeedbackEvent) async {
        guard event.capabilities.allowsCorrectionDerivedMutations else {
            return
        }
        let habitSeqBefore = formatHabitActivationSequence
        for correction in event.corrections {
            await recordCorrection(
                spoken: correction.spoken,
                written: correction.written,
                spokenIsRealWord: correction.spokenIsRealWord,
                context: event.context,
                capabilities: event.capabilities
            )
        }

        let recordedExemplar = await recordCorrectionEventReturningExemplar(
            pastedText: event.pastedText,
            editedText: event.editedText,
            rawTranscript: event.rawTranscript,
            corrections: event.corrections,
            context: event.context,
            wasEdited: event.wasEdited,
            capabilities: event.capabilities
        )
        await recordStyleTransition(StyleTransitionFeedbackRequest(
            pastedText: event.pastedText,
            editedText: event.editedText,
            context: event.context,
            capabilities: event.capabilities,
            appliedStylePolicy: event.appliedStylePolicy
        ))
        recordFormatCorrections(
            pasted: event.pastedText,
            edited: event.editedText,
            context: event.context,
            capabilities: event.capabilities
        )
        await recordScreenEntityUsage(
            pastedText: event.pastedText,
            editedText: event.editedText,
            rawTranscript: event.rawTranscript,
            corrections: event.corrections,
            context: event.context,
            boostInsertedTerms: Set(event.ctcAppliedTerms.map { $0.lowercased() }),
            capabilities: event.capabilities
        )
        await saveChanges()

        let habitActivated = formatHabitActivationSequence != habitSeqBefore
        if let info = recordedExemplar,
           !event.didEmitWordLearnNotification,
           !habitActivated,
           let record = recentEditExemplars.first(where: { $0.eventID == info.eventID }),
           !isEditExemplarSuppressed(record),
           let activation = sanitizedSummaryActivation(
               eventID: info.eventID,
               exemplar: info.exemplar,
               surfaceName: info.surfaceName
           ) {
            if exemplarReviewMode() == .filter {
                if let completedReview = record.review {
                    if completedReview.acceptsStyleExample {
                        onEditExemplarLearned?(activation)
                    }
                } else if exemplarReviewTasks[info.eventID] != nil {
                    pendingFilteredExemplarNotices[info.eventID] = info.surfaceName
                }
            } else {
                onEditExemplarLearned?(activation)
            }
        }
    }

    func notifyFilteredExemplarIfApproved(eventID: UUID, review: JevExemplarReview) {
        guard let boxedSurface = pendingFilteredExemplarNotices.removeValue(forKey: eventID) else {
            return
        }
        guard review.acceptsStyleExample,
              let record = recentEditExemplars.first(where: { $0.eventID == eventID }),
              !isEditExemplarSuppressed(record),
              let activation = sanitizedSummaryActivation(
                  eventID: eventID,
                  exemplar: record.exemplar,
                  surfaceName: boxedSurface
              ) else {
            return
        }
        onEditExemplarLearned?(activation)
    }

    private func sanitizedSummaryActivation(
        eventID: UUID,
        exemplar: DictationEditExemplar,
        surfaceName: String?
    ) -> EditExemplarActivation? {
        guard let sanitized = DictationEditExemplarSanitizer.sanitizedCandidate(exemplar),
              let summary = EditExemplarDiffSummary.summarize(
                  original: sanitized.original,
                  edited: sanitized.edited
              ) else {
            return nil
        }
        return EditExemplarActivation(
            eventID: eventID,
            before: summary.before,
            after: summary.after,
            surfaceName: surfaceName
        )
    }

    func finishExemplarReviewTask(eventID: UUID) {
        exemplarReviewTasks.removeValue(forKey: eventID)
        pendingFilteredExemplarNotices.removeValue(forKey: eventID)
    }

    func emitFormatHabitActivated(_ activation: FormatHabitActivation) {
        formatHabitActivationSequence &+= 1
        onFormatHabitActivated?(activation)
    }

    nonisolated static func isSurfaceEligibleForEditExemplar(_ surface: SurfaceDescriptor) -> Bool {
        if WritingStyleRuleEngine.effectiveSurfaceScope(for: surface) == .email {
            return false
        }
        if EmailContextSupport.isEmailContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL
        ) || surface.bundleId?.lowercased() == "com.readdle.smartemail-mac" {
            return false
        }
        let cleanupProfile = CloudProcessingSupport.cleanupPromptProfile(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL,
            surface: surface
        )
        if cleanupProfile == .emailFull || cleanupProfile == .emailFragment {
            return false
        }
        if WritingStyleRuleEngine.isBrowserSurface(surface) {
            return WritingStyleRuleEngine.verifiedHost(for: surface) != nil
        }
        return true
    }

    func appendEditExemplarIfEligible(
        eventID: UUID,
        pasted: String,
        edited: String,
        surface: SurfaceDescriptor,
        timestamp: Date,
        wasEdited: Bool,
        corrections: [StoredCorrectionPair] = []
    ) -> RecordedEditExemplarInfo? {
        guard wasEdited,
              Self.isSurfaceEligibleForEditExemplar(surface),
              let exemplar = EditExemplarSemanticGuard.verifiedCandidate(
                  original: pasted,
                  edited: edited
              ) else {
            return nil
        }
        recentEditExemplars.insert(
            EditExemplarRecord(
                eventID: eventID,
                surfaceKind: surface.kind.rawValue,
                appScope: Self.normalizedOptional(surface.bundleId),
                surface: surface,
                exemplar: exemplar,
                recordedAt: timestamp,
                corrections: corrections
            ),
            at: 0
        )
        if recentEditExemplars.count > Self.maxEditExemplarBufferCount {
            recentEditExemplars.removeLast(recentEditExemplars.count - Self.maxEditExemplarBufferCount)
        }
        let surfaceName = Self.displayOptional(surface.appName) ?? Self.displayOptional(surface.siteName)
        return RecordedEditExemplarInfo(eventID: eventID, exemplar: exemplar, surfaceName: surfaceName)
    }

    nonisolated static func displayOptional(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Source-compatible fail-closed adapter for callers missing permissions.
    func recordCorrectionEvent(
        pastedText: String,
        editedText: String,
        rawTranscript: String?,
        corrections: [StoredCorrectionPair],
        context: CorrectionObservationContext,
        wasEdited: Bool
    ) async {
        await recordCorrectionEvent(
            pastedText: pastedText,
            editedText: editedText,
            rawTranscript: rawTranscript,
            corrections: corrections,
            context: context,
            wasEdited: wasEdited,
            capabilities: .none
        )
    }

    /// Reverts a learned-edit exemplar when the user presses Undo on its whisper.
    /// Confirms database deletion before mutating in-memory exemplars so failed
    /// writes are never reported as undone.
    @discardableResult
    func undoLearnedEditExemplar(eventID: UUID) async -> Bool {
        guard beginMutation() else { return false }
        defer { endMutation() }
        if let dataStore {
            let outcome = await dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<DictationCorrectionEvent>(
                    predicate: #Predicate { $0.id == eventID }
                )
                descriptor.fetchLimit = 1
                guard let model = try context.fetch(descriptor).first else {
                    return BackgroundExemplarWriteOutcome.missing
                }
                context.delete(model)
                return BackgroundExemplarWriteOutcome.deleted
            }
            guard outcome == .deleted else { return false }
        }
        if let pendingTask = exemplarReviewTasks.removeValue(forKey: eventID) {
            pendingTask.cancel()
        }
        pendingFilteredExemplarNotices.removeValue(forKey: eventID)
        let countBefore = recentEditExemplars.count
        recentEditExemplars.removeAll { $0.eventID == eventID }
        return dataStore != nil || recentEditExemplars.count < countBefore
    }

    @discardableResult
    func suppressFormatPreferenceConfirmingPersistence(id: UUID) async -> Bool {
        let wasDirty = dirtyFormatPreferenceIDs.contains(id)
        let previous = formatPreferencesByKey.first(where: { $0.value.id == id })
        guard let outcome = await applyFormatPreferenceSuppression(id: id, isSuppressed: true) else {
            return false
        }
        if outcome.persisted {
            return true
        }
        if let previous,
           let current = formatPreferencesByKey[previous.key],
           current.id == id,
           current.touchSequence == outcome.appliedTouchSequence {
            formatPreferencesByKey[previous.key] = previous.value
            if !wasDirty {
                dirtyFormatPreferenceIDs.remove(id)
            }
        }
        return false
    }

    func deletePersistedPersonalizationRecords() async -> Bool {
        guard let dataStore else { return true }
        let persisted = await dataStore.performBackgroundWrite { context in
            try Self.deleteAll(LearnedContextEntity.self, in: context)
            try Self.deleteAll(LearnedStyleProfile.self, in: context)
            try Self.deleteAll(LearnedFormatPreference.self, in: context)
            try Self.deleteAll(DictationCorrectionEvent.self, in: context)
            return true
        }
        return persisted == true
    }

    private nonisolated static func deleteAll<T: PersistentModel>(
        _ type: T.Type,
        in context: ModelContext
    ) throws {
        for row in try context.fetch(FetchDescriptor<T>()) {
            context.delete(row)
        }
    }

    private nonisolated static func matchesSuppressedDictionaryPair(
        spoken: String,
        written: String,
        using isSuppressedPair: (String, String) -> Bool
    ) -> Bool {
        if isSuppressedPair(spoken, written) { return true }
        let normSpoken = EditExemplarSemanticGuard.normalizeApostrophesForMatching(spoken)
        let normWritten = EditExemplarSemanticGuard.normalizeApostrophesForMatching(written)
        if (normSpoken != spoken || normWritten != written), isSuppressedPair(normSpoken, normWritten) {
            return true
        }
        let trimSet = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let spokenCore = spoken.trimmingCharacters(in: trimSet)
        let writtenCore = written.trimmingCharacters(in: trimSet)
        guard !spokenCore.isEmpty, !writtenCore.isEmpty else { return false }
        if isSuppressedPair(spokenCore, writtenCore) { return true }
        let normSpokenCore = EditExemplarSemanticGuard.normalizeApostrophesForMatching(spokenCore)
        let normWrittenCore = EditExemplarSemanticGuard.normalizeApostrophesForMatching(writtenCore)
        return (normSpokenCore != spokenCore || normWrittenCore != writtenCore)
            && isSuppressedPair(normSpokenCore, normWrittenCore)
    }

    private nonisolated static func suppressedDictionaryPairKey(
        spoken: String,
        written: String
    ) -> String? {
        let trimmedSpoken = EditExemplarSemanticGuard.normalizeApostrophesForMatching(
            spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let trimmedWritten = EditExemplarSemanticGuard.normalizeApostrophesForMatching(
            written.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !trimmedSpoken.isEmpty, !trimmedWritten.isEmpty else { return nil }
        return "\(trimmedSpoken.lowercased())\u{1F}\(trimmedWritten)"
    }

    nonisolated static func filteredEntitiesForBias(
        _ records: [EntityRecord],
        isSuppressedPair: (String, String) -> Bool
    ) -> [EntityRecord] {
        records.compactMap { record in
            let keptAliases = record.aliases.filter {
                !Self.matchesSuppressedDictionaryPair(
                    spoken: $0,
                    written: record.value,
                    using: isSuppressedPair
                )
            }
            if record.source == .correctionMemory && !record.isUserPinned && keptAliases.isEmpty {
                let entityItselfSuppressed = Self.matchesSuppressedDictionaryPair(
                    spoken: record.normalizedValue,
                    written: record.value,
                    using: isSuppressedPair
                )
                if !record.aliases.isEmpty || entityItselfSuppressed {
                    return nil
                }
            }
            guard keptAliases.count != record.aliases.count else { return record }
            var updated = record
            updated.aliases = keptAliases
            updated.spokenForms = Self.spokenForms(
                for: updated.value,
                type: updated.type,
                aliases: keptAliases
            )
            return updated
        }
    }

    func filteredEntitiesForBias(_ records: [EntityRecord]) -> [EntityRecord] {
        if dictionarySuppressionUnverifiedProvider?() == true {
            return Self.unverifiedDictionarySuppressionFiltered(records)
        }
        guard let isSuppressedPair = dictionaryPairSuppressionProvider else { return records }
        return Self.filteredEntitiesForBias(records, isSuppressedPair: isSuppressedPair)
    }

    private nonisolated static func unverifiedDictionarySuppressionFiltered(
        _ records: [EntityRecord]
    ) -> [EntityRecord] {
        records.compactMap { record in
            if record.source == .correctionMemory && !record.isUserPinned {
                return nil
            }
            guard !record.aliases.isEmpty else { return record }
            var updated = record
            updated.aliases = []
            updated.spokenForms = Self.spokenForms(
                for: updated.value,
                type: updated.type,
                aliases: []
            )
            return updated
        }
    }

    static func filteredPersistedEntities(
        from rawEntityRecords: [EntityRecord],
        dataStore: DataStore
    ) async -> [EntityRecord] {
        let reconciled = Array(reconciledEntitiesByKey(from: rawEntityRecords).values)
        let dictionarySnapshots: [PersistedDictionaryWordSuppressionSnapshot]
        do {
            dictionarySnapshots = try await dataStore.fetchMappedInBackgroundChecked(
                FetchDescriptor<DictionaryWord>(),
                operation: "personalization_memory_dictionary_suppression"
            ) { word in
                PersistedDictionaryWordSuppressionSnapshot(
                    id: word.id,
                    spoken: word.spoken,
                    written: word.written,
                    isAutoLearned: word.isAutoLearned,
                    isSuppressed: word.isSuppressed,
                    timestamp: max(word.lastSeenAt, word.createdAt)
                )
            }
        } catch {
            // Fail closed when dictionary suppression cannot be verified.
            return Self.unverifiedDictionarySuppressionFiltered(reconciled)
        }
        let validSnapshots = dictionarySnapshots.filter {
            !$0.spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let reconciledWords = DictionaryStore.reconcileEntries(
            validSnapshots,
            id: \.id,
            spoken: \.spoken,
            written: \.written,
            isAutoLearned: \.isAutoLearned,
            isSuppressed: \.isSuppressed,
            timestamp: \.timestamp
        )
        let suppressedSet = Set(
            reconciledWords.values.compactMap { entry -> String? in
                guard entry.isSuppressed else { return nil }
                return Self.suppressedDictionaryPairKey(spoken: entry.spoken, written: entry.written)
            }
        )
        guard !suppressedSet.isEmpty else { return reconciled }
        return Self.filteredEntitiesForBias(reconciled) { spoken, written in
            guard let key = Self.suppressedDictionaryPairKey(spoken: spoken, written: written) else {
                return false
            }
            return suppressedSet.contains(key)
        }
    }

    private nonisolated static func surfaceScopeTokens(for surface: SurfaceDescriptor) -> Set<String> {
        var tokens: Set<String> = [
            surface.kind.rawValue.lowercased(),
            WritingStyleRuleEngine.effectiveSurfaceScope(for: surface).rawValue.lowercased(),
            styleKey(for: surface),
        ]
        if let site = normalizedOptional(surface.siteHost) {
            tokens.insert(site)
        }
        if let verified = WritingStyleRuleEngine.verifiedHost(for: surface) {
            tokens.insert(verified)
        }
        if let bundle = normalizedOptional(surface.bundleId) {
            tokens.insert(bundle)
        }
        if let app = normalizedOptional(surface.appName) {
            tokens.insert(app)
        }
        return tokens
    }

    private nonisolated static func recordScopeTokens(for record: EditExemplarRecord) -> Set<String> {
        var tokens: Set<String> = []
        if let recordSurface = record.surface {
            tokens.formUnion(surfaceScopeTokens(for: recordSurface))
        }
        if let appScope = normalizedOptional(record.appScope) {
            tokens.insert(appScope)
        }
        if let rawKind = normalizedOptional(record.surfaceKind) {
            tokens.insert(rawKind)
            if let parsedKind = SurfaceKind(rawValue: rawKind) {
                tokens.insert(WritingStyleRuleEngine.surfaceScope(for: parsedKind).rawValue.lowercased())
            }
        }
        return tokens
    }

    private nonisolated static func normalizedFormatScopeKey(_ raw: String) -> String {
        var normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        return normalized
    }

    private nonisolated static func insertCasingVariants(_ preferred: String, into set: inout Set<String>) {
        set.insert(preferred)
        let normalized = EditExemplarSemanticGuard.normalizeApostrophesForMatching(preferred)
        if normalized != preferred {
            set.insert(normalized)
        }
    }

    private nonisolated static func matchesCasingVariants(_ preferred: String, in set: Set<String>) -> Bool {
        let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !set.isEmpty else { return false }
        if set.contains(trimmed) {
            return true
        }
        let normalized = EditExemplarSemanticGuard.normalizeApostrophesForMatching(trimmed)
        return set.contains(normalized)
    }

    private func suppressedCasingValues(
        for record: EditExemplarRecord,
        targetSurface: SurfaceDescriptor?
    ) -> Set<String> {
        var suppressedGlobal: Set<String> = []
        var suppressedScoped: Set<String> = []
        var activeScoped: Set<String> = []
        var cachedSuppressionScopes: Set<String>?
        var cachedActiveScopes: Set<String>?

        func resolveSuppressionScopes() -> Set<String> {
            if let existing = cachedSuppressionScopes { return existing }
            var scopes = Self.recordScopeTokens(for: record)
            if let targetSurface {
                scopes.formUnion(Self.surfaceScopeTokens(for: targetSurface))
            }
            cachedSuppressionScopes = scopes
            return scopes
        }

        func resolveActiveScopes() -> Set<String> {
            if let existing = cachedActiveScopes { return existing }
            let scopes: Set<String>
            if let targetSurface {
                scopes = Self.surfaceScopeTokens(for: targetSurface)
            } else {
                scopes = Self.recordScopeTokens(for: record)
            }
            cachedActiveScopes = scopes
            return scopes
        }

        for pref in formatPreferencesByKey.values {
            guard pref.category == .wordCasing || pref.category == .emailCasing else {
                continue
            }
            let preferred = pref.preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preferred.isEmpty else { continue }
            let prefScope = Self.normalizedFormatScopeKey(pref.scopeKey)
            guard !prefScope.isEmpty else { continue }

            if prefScope == FormatCorrectionClassifier.globalScope {
                if pref.isSuppressed {
                    Self.insertCasingVariants(preferred, into: &suppressedGlobal)
                }
            } else if pref.isSuppressed {
                if resolveSuppressionScopes().contains(prefScope) {
                    Self.insertCasingVariants(preferred, into: &suppressedScoped)
                }
            } else if Self.isFormatPreferenceEligible(pref),
                      resolveActiveScopes().contains(prefScope) {
                Self.insertCasingVariants(preferred, into: &activeScoped)
            }
        }

        return suppressedScoped.union(suppressedGlobal.subtracting(activeScoped))
    }

    func isEditExemplarSuppressed(
        _ record: EditExemplarRecord,
        for targetSurface: SurfaceDescriptor? = nil
    ) -> Bool {
        if isFormatPreferenceSuppressionUnverified || dictionarySuppressionUnverifiedProvider?() == true {
            return true
        }
        let suppressedCasings = suppressedCasingValues(for: record, targetSurface: targetSurface)
        let dictCheck = dictionaryPairSuppressionProvider
        guard dictCheck != nil || !suppressedCasings.isEmpty else { return false }
        let isSuppressedPair: (String, String) -> Bool = { spoken, written in
            if let dictCheck, dictCheck(spoken, written) {
                return true
            }
            guard !suppressedCasings.isEmpty else { return false }
            let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.isCaseOnlyPair(spoken: spoken, written: trimmedWritten)
                && suppressedCasings.contains(trimmedWritten)
        }
        if record.corrections.contains(where: {
            Self.matchesSuppressedDictionaryPair(
                spoken: $0.spoken,
                written: $0.written,
                using: isSuppressedPair
            )
        }) {
            return true
        }
        if Self.matchesSuppressedDictionaryPair(
            spoken: record.exemplar.original,
            written: record.exemplar.edited,
            using: isSuppressedPair
        ) {
            return true
        }
        if EditExemplarSemanticGuard.alignedChangedTokenPairs(
            original: record.exemplar.original,
            edited: record.exemplar.edited
        ).contains(where: {
            Self.matchesSuppressedDictionaryPair(
                spoken: $0.spoken,
                written: $0.written,
                using: isSuppressedPair
            )
        }) {
            return true
        }
        if let rawSummary = EditExemplarDiffSummary.summarize(
            original: record.exemplar.original,
            edited: record.exemplar.edited
        ), Self.matchesSuppressedDictionaryPair(
            spoken: rawSummary.before,
            written: rawSummary.after,
            using: isSuppressedPair
        ) {
            return true
        }
        if let sanitized = DictationEditExemplarSanitizer.sanitizedCandidate(record.exemplar) {
            if let cleanSummary = EditExemplarDiffSummary.summarize(
                original: sanitized.original,
                edited: sanitized.edited
            ), Self.matchesSuppressedDictionaryPair(
                spoken: cleanSummary.before,
                written: cleanSummary.after,
                using: isSuppressedPair
            ) {
                return true
            }
            if EditExemplarSemanticGuard.alignedChangedTokenPairs(
                original: sanitized.original,
                edited: sanitized.edited
            ).contains(where: {
                Self.matchesSuppressedDictionaryPair(
                    spoken: $0.spoken,
                    written: $0.written,
                    using: isSuppressedPair
                )
            }) {
                return true
            }
        }
        return false
    }

    func isEditExemplarEligibleForSnapshot(
        _ record: EditExemplarRecord,
        for targetSurface: SurfaceDescriptor
    ) -> Bool {
        guard Self.isSurfaceEligibleForEditExemplar(targetSurface) else { return false }
        let targetScope = WritingStyleRuleEngine.effectiveSurfaceScope(for: targetSurface)
        let targetIsBrowser = WritingStyleRuleEngine.isBrowserSurface(targetSurface)
        let targetHost = WritingStyleRuleEngine.verifiedHost(for: targetSurface)

        if let recordSurface = record.surface {
            guard Self.isSurfaceEligibleForEditExemplar(recordSurface),
                  WritingStyleRuleEngine.effectiveSurfaceScope(for: recordSurface) == targetScope,
                  WritingStyleRuleEngine.isBrowserSurface(recordSurface) == targetIsBrowser else {
                return false
            }
            if targetIsBrowser {
                guard let targetHost,
                      let recordHost = WritingStyleRuleEngine.verifiedHost(for: recordSurface),
                      recordHost == targetHost else {
                    return false
                }
            } else if record.surfaceKind != targetSurface.kind.rawValue {
                return false
            }
        } else {
            guard !targetIsBrowser,
                  let rawKind = record.surfaceKind,
                  let recordKind = SurfaceKind(rawValue: rawKind),
                  recordKind != .email,
                  recordKind == targetSurface.kind,
                  WritingStyleRuleEngine.surfaceScope(for: recordKind) == targetScope else {
                return false
            }
            if let appScope = record.appScope {
                if EmailContextSupport.isBrowserApp(appName: nil, bundleId: appScope)
                    || EmailContextSupport.isEmailContext(
                        appName: nil,
                        bundleId: appScope,
                        windowTitle: nil,
                        browserURL: nil
                    )
                    || appScope.lowercased() == "com.readdle.smartemail-mac" {
                    return false
                }
            }
        }

        guard exemplarReviewMode() != .filter || record.review?.acceptsStyleExample == true else {
            return false
        }
        guard EditExemplarSemanticGuard.preservesMeaning(
            original: record.exemplar.original,
            edited: record.exemplar.edited
        ) else {
            return false
        }
        return !isEditExemplarSuppressed(record, for: targetSurface)
    }

    func resolveActiveFormatPreferences(
        category: FormatCorrectionCategory
    ) -> [FormatPreferenceRecord] {
        // Gate word-casing consumption before reading the cache so a failed dictionary
        // load cannot serve previously learned casing preferences fail-open.
        if isFormatPreferenceSuppressionUnverified {
            return []
        }
        if category == .wordCasing && dictionarySuppressionUnverifiedProvider?() == true {
            return []
        }
        if let cached = cachedActiveFormatPreferencesByCategory[category] {
            return cached
        }
        let computed = Self.rankedFormatPreferences(
            from: Array(formatPreferencesByKey.values),
            category: category,
            includeSuppressed: false
        )
        cachedActiveFormatPreferencesByCategory[category] = computed
        return computed
    }

    func resolvedCasingPreferences(
        category: FormatCorrectionCategory,
        for surface: SurfaceDescriptor?
    ) -> [FormatPreferenceRecord] {
        if isFormatPreferenceSuppressionUnverified {
            return []
        }
        if category == .wordCasing && dictionarySuppressionUnverifiedProvider?() == true {
            return []
        }
        let surfaceScopes: Set<String> = surface.map { Self.surfaceScopeTokens(for: $0) } ?? []
        var suppressedGlobal: Set<String> = []
        var suppressedScoped: Set<String> = []
        var eligibleScoped: [FormatPreferenceRecord] = []
        var eligibleGlobal: [FormatPreferenceRecord] = []

        for pref in formatPreferencesByKey.values where pref.category == category {
            let preferred = pref.preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preferred.isEmpty else { continue }
            let prefScope = Self.normalizedFormatScopeKey(pref.scopeKey)
            guard !prefScope.isEmpty else { continue }
            if prefScope == FormatCorrectionClassifier.globalScope {
                if pref.isSuppressed {
                    Self.insertCasingVariants(preferred, into: &suppressedGlobal)
                } else if Self.isFormatPreferenceEligible(pref) {
                    eligibleGlobal.append(pref)
                }
            } else if surfaceScopes.contains(prefScope) {
                if pref.isSuppressed {
                    Self.insertCasingVariants(preferred, into: &suppressedScoped)
                } else if Self.isFormatPreferenceEligible(pref) {
                    eligibleScoped.append(pref)
                }
            }
        }

        var result: [FormatPreferenceRecord] = []
        var coveredLowercased: Set<String> = []
        let rankedScoped = Self.rankedFormatPreferences(
            from: eligibleScoped,
            category: category,
            includeSuppressed: false
        )
        for record in rankedScoped {
            let trimmed = record.preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.matchesCasingVariants(trimmed, in: suppressedScoped) else { continue }
            if coveredLowercased.insert(trimmed.lowercased()).inserted {
                result.append(record)
            }
        }
        let rankedGlobal = Self.rankedFormatPreferences(
            from: eligibleGlobal,
            category: category,
            includeSuppressed: false
        )
        for record in rankedGlobal {
            let trimmed = record.preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowercased = trimmed.lowercased()
            guard !coveredLowercased.contains(lowercased),
                  !Self.matchesCasingVariants(trimmed, in: suppressedScoped),
                  !Self.matchesCasingVariants(trimmed, in: suppressedGlobal) else {
                continue
            }
            coveredLowercased.insert(lowercased)
            result.append(record)
        }
        return result
    }
}

struct DirectCleanupDispatchInputs: Sendable {
    let dictionaryTerms: [String]
    let styleInstruction: String?
    let editExemplars: [DictationEditExemplar]
}

struct DirectCleanupPostAIFormattingSnapshot: Sendable {
    let styleRule: WritingStyleRule?
    let polishLevel: DictationPolishLevel
    let directAICleanupAllowed: Bool
    let autoPunctuationEnabled: Bool
    let dictionaryTerms: [String]
    let confirmedDictionaryTerms: [String]
    let eligibleDictionaryWrittenForms: [String]
    let learnedWordCasings: [String: String]
    let forbiddenContextTerms: [String]
    let contextPacket: ContextPacket?
}

extension TranscriptionResult {
    func withContextPacket(_ contextPacket: ContextPacket?) -> TranscriptionResult {
        TranscriptionResult(
            text: text,
            rawTranscript: rawTranscript,
            pauseAnnotatedTranscript: pauseAnnotatedTranscript,
            duration: duration,
            captureDiagnostics: captureDiagnostics,
            recognitionDiagnostics: recognitionDiagnostics,
            segmentRecoveryTrace: segmentRecoveryTrace,
            postProcessingTrace: postProcessingTrace,
            contextEntityRepairProvenance: contextEntityRepairProvenance,
            styleApplicationProvenance: styleApplicationProvenance,
            recordingURL: recordingURL,
            selectedText: selectedText,
            rawSelectedText: rawSelectedText,
            selectedRange: selectedRange,
            targetApp: targetApp,
            targetBundleId: targetBundleId,
            windowTitle: windowTitle,
            browserURL: browserURL,
            codeFileName: codeFileName,
            slackRecipient: slackRecipient,
            focusedFieldContent: focusedFieldContent,
            visibleTextSnippets: visibleTextSnippets,
            contextPacket: contextPacket,
            coldContextTask: coldContextTask,
            vocabularyBoostAudit: vocabularyBoostAudit,
            transcriptionLanguage: transcriptionLanguage
        )
    }
}

extension PersonalizationMemoryStore {
    func surfaceForEditExemplar(eventID: UUID) -> SurfaceDescriptor? {
        recentEditExemplars.first(where: { $0.eventID == eventID })?.surface
    }

    func filterActiveEditExemplars(
        _ candidates: [DictationEditExemplar],
        for surface: SurfaceDescriptor
    ) -> [DictationEditExemplar] {
        guard !candidates.isEmpty else { return [] }
        let active = Set(
            recentEditExemplars
                .filter { isEditExemplarEligibleForSnapshot($0, for: surface) }
                .map(\.exemplar)
        )
        return candidates.filter { active.contains($0) }
    }
}

extension AIEngineService {
    @MainActor
    static func canConsumeDirectCleanupEditExemplars(
        settings: SettingsManager,
        surface: SurfaceDescriptor? = nil,
        appleAvailable: Bool = AppleFoundationModelProvider.isAvailable
    ) -> Bool {
        guard !settings.hipaaMode,
              settings.autoLearnVocabularyEnabled,
              settings.aiDictationCleanupEnabled else {
            return false
        }
        if let surface {
            guard PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(surface) else {
                return false
            }
            let cleanupProfile = CloudProcessingSupport.cleanupPromptProfile(
                appName: surface.appName,
                bundleId: surface.bundleId,
                windowTitle: surface.windowTitle,
                browserURL: surface.browserURL,
                surface: surface
            )
            guard cleanupProfile == .default || cleanupProfile == .message else {
                return false
            }
            let effectiveScope = WritingStyleRuleEngine.effectiveSurfaceScope(for: surface)
            guard effectiveScope != .email else {
                return false
            }
            if WritingStyleRuleEngine.isBrowserSurface(surface),
               WritingStyleRuleEngine.verifiedHost(for: surface) == nil {
                return false
            }
            let liveRule = WritingStyleRuleEngine.hasValidTargetContext(for: surface)
                && !settings.writingStyleRules.isEmpty
                ? WritingStyleRuleEngine.resolve(
                    rules: settings.writingStyleRules,
                    surface: surface,
                    surfaceScopeOverride: effectiveScope
                )
                : nil
            let polishLevel = liveRule?.resolvedPolishLevel
                ?? settings.dictationPolishSettings.level(for: effectiveScope)
            guard polishLevel != .verbatim else {
                return false
            }
        } else {
            guard settings.dictationPolishSettings.chat != .verbatim
                || settings.dictationPolishSettings.other != .verbatim
                || settings.writingStyleRules.contains(where: {
                    $0.enabled && $0.scope == .app && ($0.resolvedPolishLevel.map { $0 != .verbatim } ?? false)
                }) else {
                return false
            }
        }

        let byokProvider = settings.aiBYOKProviderEnum
        let byokBaseURL = settings.aiBYOKBaseURL
        let byokKey = settings.byokAPIKey(for: byokProvider, customBaseURL: byokBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let byokEndpoint = byokProvider.resolvedEndpointURL(customBaseURL: byokBaseURL)
        let hasValidBYOK = !byokKey.isEmpty
            && (byokProvider != .custom || LocalAIMeetingRefiner.isAllowedEndpointURL(byokEndpoint))
        let localEndpoint = settings.localAIEndpointURL
        let hasAllowedLocal = LocalAIMeetingRefiner.isAllowedEndpointURL(localEndpoint)
        let localAllowsExemplars = hasAllowedLocal
            && (settings.cloudPersonalizationExamplesEnabled
                || LocalAIMeetingRefiner.isLoopbackEndpointURL(localEndpoint))

        switch settings.aiProcessingModeEnum {
        case .offline:
            return false
        case .apple, .cli:
            return appleAvailable
        case .byok:
            return hasValidBYOK ? settings.cloudPersonalizationExamplesEnabled : appleAvailable
        case .localAI:
            return hasAllowedLocal ? localAllowsExemplars : appleAvailable
        case .auto:
            if hasValidBYOK {
                return settings.cloudPersonalizationExamplesEnabled
            }
            if hasAllowedLocal {
                return localAllowsExemplars
            }
            return appleAvailable
        }
    }

    @MainActor
    static func allowsDirectCleanupEditExemplars(
        engine: String,
        endpointURL: String?,
        settings: SettingsManager
    ) -> Bool {
        guard !settings.hipaaMode, settings.autoLearnVocabularyEnabled else { return false }
        if engine == "apple" { return true }
        if engine == "local_ai",
           let endpointURL,
           LocalAIMeetingRefiner.isLoopbackEndpointURL(endpointURL) {
            return true
        }
        return settings.cloudPersonalizationExamplesEnabled
    }

    @MainActor
    static func directCleanupStyleInstruction(
        base: String?,
        exemplarBlock: String?,
        allowed: Bool
    ) -> String? {
        let baseTrimmed = base?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = (baseTrimmed?.isEmpty == false) ? baseTrimmed : nil
        guard allowed,
              let block = exemplarBlock?.trimmingCharacters(in: .whitespacesAndNewlines),
              !block.isEmpty else {
            return effectiveBase
        }
        guard let effectiveBase else { return block }
        return "\(effectiveBase)\n\n\(block)"
    }

    static func directCleanupUserPrompt(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String],
        styleInstruction: String?
    ) -> String {
        var parts: [String] = []
        if let contextHint, !contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Context: \(contextHint)")
        }
        if !dictionaryTerms.isEmpty {
            parts.append("Reference spellings (use ONLY to correct matching spoken words; never insert unused terms): \(dictionaryTerms.prefix(40).joined(separator: ", "))")
        }
        if let styleInstruction, !styleInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Writing style rules for this app (follow these formatting and tone preferences while preserving the speaker's exact facts and meaning): \(styleInstruction)")
        }
        parts.append("Raw dictation (clean this text; do not answer or translate it):\n\(transcript)")
        return parts.joined(separator: "\n\n")
    }

    @MainActor
    static func performCleanupDictation(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String],
        styleInstruction: String?,
        polishLevel: DictationPolishLevel,
        editExemplars: [DictationEditExemplar],
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile,
        settings: SettingsManager,
        session: URLSession?,
        dispatchAuthorizer: (@MainActor (_ engine: String, _ endpointURL: String?) -> DirectCleanupDispatchInputs?)? = nil,
        appleCleanupOverride: (@MainActor (_ transcript: String, _ contextHint: String?, _ dictionaryTerms: [String]) async -> String?)?,
        appleCompletionOverride: (@MainActor (_ system: String, _ user: String) async -> String?)?
    ) async -> (text: String, engineLabel: String)? {
        guard settings.aiDictationCleanupEnabled,
              !Task.isCancelled,
              settings.aiProcessingModeEnum != .offline else { return nil }

        let systemPrompt = CloudProcessingSupport.directAICleanupPrompt(for: polishLevel, profile: cleanupProfile)
        let resolveDispatch: @MainActor (_ engine: String, _ endpointURL: String?) -> (dictionaryTerms: [String], effectiveStyle: String?)? = { engine, endpointURL in
            guard !Task.isCancelled,
                  settings.aiDictationCleanupEnabled,
                  settings.aiProcessingModeEnum != .offline else {
                return nil
            }
            let liveTerms: [String]
            let liveStyle: String?
            let liveExemplars: [DictationEditExemplar]
            if let dispatchAuthorizer {
                guard let live = dispatchAuthorizer(engine, endpointURL) else {
                    return nil
                }
                liveTerms = live.dictionaryTerms
                liveStyle = live.styleInstruction
                liveExemplars = live.editExemplars
            } else {
                liveTerms = dictionaryTerms
                liveStyle = styleInstruction
                liveExemplars = editExemplars
            }
            let allowed = allowsDirectCleanupEditExemplars(
                engine: engine,
                endpointURL: endpointURL,
                settings: settings
            )
            let exemplarBlock = allowed
                ? CloudProcessingSupport.editExemplarInstruction(
                    exemplars: liveExemplars,
                    profile: cleanupProfile
                )
                : nil
            let effectiveStyle = directCleanupStyleInstruction(
                base: liveStyle,
                exemplarBlock: exemplarBlock,
                allowed: allowed
            )
            return (liveTerms, effectiveStyle)
        }
        let makePrompt: @MainActor (_ engine: String, _ endpointURL: String?) -> String? = { engine, endpointURL in
            guard let resolved = resolveDispatch(engine, endpointURL) else {
                return nil
            }
            return directCleanupUserPrompt(
                transcript: transcript,
                contextHint: contextHint,
                dictionaryTerms: resolved.dictionaryTerms,
                styleInstruction: resolved.effectiveStyle
            )
        }

        if shouldBypassProbeForAppleDictationCleanup(settings: settings) {
            guard let resolved = resolveDispatch("apple", nil) else {
                return nil
            }
            if let appleCleanupOverride {
                if let appleCleaned = await appleCleanupOverride(transcript, contextHint, resolved.dictionaryTerms) {
                    let stripped = strippingLeadingThinkBlocks(appleCleaned)
                    guard !stripped.isEmpty else { return nil }
                    return (stripped, "Apple Intelligence (On-device)")
                }
                return nil
            }
            if let appleCompletionOverride {
                let userPrompt = directCleanupUserPrompt(
                    transcript: transcript,
                    contextHint: contextHint,
                    dictionaryTerms: resolved.dictionaryTerms,
                    styleInstruction: resolved.effectiveStyle
                )
                if let appleCleaned = await appleCompletionOverride(systemPrompt, userPrompt) {
                    let stripped = strippingLeadingThinkBlocks(appleCleaned)
                    guard !stripped.isEmpty else { return nil }
                    return (stripped, "Apple Intelligence (On-device)")
                }
                return nil
            }
            if let appleCleaned = await AppleFoundationModelProvider.cleanupDictation(
                transcript: transcript,
                contextHint: contextHint,
                dictionaryTerms: resolved.dictionaryTerms,
                styleInstruction: resolved.effectiveStyle,
                polishLevel: polishLevel,
                cleanupProfile: cleanupProfile,
                shouldReplenish: { @MainActor @Sendable in
                    settings.aiDictationCleanupEnabled && settings.aiProcessingModeEnum != .offline
                }
            ) {
                let stripped = strippingLeadingThinkBlocks(appleCleaned)
                guard !stripped.isEmpty else { return nil }
                return (stripped, "Apple Intelligence (On-device)")
            }
            return nil
        }

        guard let completion = await complete(
            system: systemPrompt,
            userProvider: makePrompt,
            task: .dictationCleanup,
            settings: settings,
            maxTokens: 700,
            session: session,
            appleCompletionOverride: appleCompletionOverride
        ) else {
            return nil
        }
        let stripped = strippingLeadingThinkBlocks(completion.text)
        guard !stripped.isEmpty else { return nil }
        return (stripped, completion.engineLabel)
    }
}

extension DictionaryStore {
    var isAutoLearningBlocked: Bool {
        isWorkspaceWriteSuspended || isSuppressionStateUnverified
    }
    func performCheckedSetup(store: DataStore) {
        do {
            let entries = try store.fetchChecked(
                FetchDescriptor<DictionaryWord>(),
                operation: "dictionary_store_setup"
            )
            let snapshots = entries.map(WordSnapshot.init(word:))
            applySetupSnapshots(snapshots, store: store)
            isSuppressionStateUnverified = false
            onVocabularyTermsChanged?()
        } catch {
            markSuppressionStateUnverified(store: store)
        }
    }

    func performCheckedSetupAsync(store: DataStore) async {
        // Fail closed while an async reload is in flight so concurrent personalization
        // setup cannot leak suppressed terms if dictionary loading fails or races.
        isSuppressionStateUnverified = true
        do {
            let snapshots = try await store.fetchMappedInBackgroundChecked(
                FetchDescriptor<DictionaryWord>(),
                operation: "dictionary_store_setup_async"
            ) { WordSnapshot(word: $0) }
            applySetupSnapshots(snapshots, store: store)
            isSuppressionStateUnverified = false
            onVocabularyTermsChanged?()
        } catch {
            markSuppressionStateUnverified(store: store)
        }
    }

    private func markSuppressionStateUnverified(store: DataStore) {
        applySetupSnapshots([], store: store)
        isSuppressionStateUnverified = true
        onVocabularyTermsChanged?()
    }

    func hasSuppressedMapping(spoken: String, written: String) -> Bool {
        if isSuppressionStateUnverified { return true }
        let normalizedSpoken = Self.apostropheNormalizedKey(spoken)
        let normalizedWritten = Self.apostropheNormalizedText(written)
        guard !normalizedSpoken.isEmpty, !normalizedWritten.isEmpty else { return false }
        let rawKey = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedSpoken.contains("'") {
            guard let exact = words[rawKey],
                  exact.isSuppressed,
                  Self.apostropheNormalizedText(exact.written) == normalizedWritten else {
                return false
            }
            return true
        }
        var hasSuppressedMatch = false
        for entry in words.values {
            guard Self.apostropheNormalizedKey(entry.spoken) == normalizedSpoken,
                  Self.apostropheNormalizedText(entry.written) == normalizedWritten else {
                continue
            }
            if !entry.isAutoLearned && !entry.isSuppressed {
                return false
            }
            if entry.isSuppressed {
                hasSuppressedMatch = true
            }
        }
        return hasSuppressedMatch
    }

    /// Suppresses auto-learned words and confirms SwiftData persistence before
    /// an Undo whisper transitions to `"Undone"`, rolling back on write failure.
    @discardableResult
    func suppressAutoLearnedConfirmingPersistence(pairs: [WordLearningPair]) async -> Bool {
        guard !isWorkspaceWriteSuspended, !pairs.isEmpty else { return false }
        await waitForScheduledAndActivePersistence()
        guard !isWorkspaceWriteSuspended else { return false }

        var normalizedPairs: [(spoken: String, written: String)] = []
        var seenPairKeys = Set<String>()
        for pair in pairs {
            let spoken = pair.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = pair.written.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !written.isEmpty else { return false }
            let pairKey = "\(spoken.lowercased())\u{1F}\(written)"
            if seenPairKeys.insert(pairKey).inserted {
                normalizedPairs.append((spoken: spoken, written: written))
            }
        }
        guard !normalizedPairs.isEmpty else { return false }

        var matched: [(key: String, entry: DictionaryWord)] = []
        var seenIDs = Set<UUID>()
        for pair in normalizedPairs {
            let matchesEntry: (DictionaryWord) -> Bool = { entry in
                entry.isAutoLearned
                    && !entry.isSuppressed
                    && entry.written.trimmingCharacters(in: .whitespacesAndNewlines) == pair.written
            }
            let candidate: (key: String, value: DictionaryWord)?
            if !pair.spoken.isEmpty {
                let lookupKey = pair.spoken.lowercased()
                if let direct = words[lookupKey], matchesEntry(direct) {
                    candidate = (key: lookupKey, value: direct)
                } else {
                    candidate = words.first { _, entry in
                        matchesEntry(entry)
                            && entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                                .caseInsensitiveCompare(pair.spoken) == .orderedSame
                    }
                }
            } else {
                candidate = words.first { _, entry in matchesEntry(entry) }
            }
            guard let found = candidate, seenIDs.insert(found.value.id).inserted else {
                return false
            }
            matched.append((key: found.key, entry: found.value))
        }

        let preEditSnapshots = matched.map { item in
            (
                key: item.key,
                entry: item.entry,
                wasSuppressed: item.entry.isSuppressed,
                lastSeenAt: item.entry.lastSeenAt,
                syncSourceDeviceID: item.entry.syncSourceDeviceID,
                wasDirty: dirtyWordIDs.contains(item.entry.id)
            )
        }
        for item in matched {
            item.entry.isSuppressed = true
            item.entry.lastSeenAt = Date()
            item.entry.syncSourceDeviceID = nil
            markDirty(item.entry)
        }
        let snapshots = preEditSnapshots.map { snap in
            (
                key: snap.key,
                entry: snap.entry,
                expectedRevision: wordMutationRevisions[snap.entry.id],
                wasSuppressed: snap.wasSuppressed,
                lastSeenAt: snap.lastSeenAt,
                syncSourceDeviceID: snap.syncSourceDeviceID,
                wasDirty: snap.wasDirty
            )
        }
        if dataStore != nil {
            let saved = await saveChanges()
            let anyChangedConcurrently = snapshots.contains { snap in
                words[snap.key]?.id != snap.entry.id
                    || wordMutationRevisions[snap.entry.id] != snap.expectedRevision
            }
            if !saved
                || snapshots.contains(where: { dirtyWordIDs.contains($0.entry.id) })
                || anyChangedConcurrently {
                var rolledBackAny = false
                for snap in snapshots {
                    guard (!saved || dirtyWordIDs.contains(snap.entry.id)),
                          words[snap.key]?.id == snap.entry.id,
                          wordMutationRevisions[snap.entry.id] == snap.expectedRevision else {
                        continue
                    }
                    snap.entry.isSuppressed = snap.wasSuppressed
                    snap.entry.lastSeenAt = snap.lastSeenAt
                    snap.entry.syncSourceDeviceID = snap.syncSourceDeviceID
                    if !snap.wasDirty {
                        dirtyWordIDs.remove(snap.entry.id)
                    }
                    bumpWordMutationRevision(for: snap.entry.id)
                    rolledBackAny = true
                }
                if rolledBackAny {
                    invalidateCaches()
                }
                return false
            }
        } else {
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
        for item in matched {
            notifyWordSuppressed(item.entry)
            invalidateBoostTermIfNeeded(writtenForm: item.entry.written, reason: .dictionarySuppressed)
        }
        return true
    }
}
