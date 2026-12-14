import Foundation
import SwiftUI

// MARK: - Shared Transcript, Checklist & Action Item Helpers

enum MeetingTranscriptSupport {

    struct Header: Sendable {
        let speakerKey: String
        let speakerLabel: String
        let timestamp: String
    }

    struct UtteranceLine: Identifiable, Sendable {
        let id: Int
        let speakerKey: String
        let fallbackSpeakerLabel: String
        let timestamp: String
        let offsetSeconds: TimeInterval
        let text: String

        func speakerLabel(using aliases: MeetingSpeakerAliasMap) -> String {
            if let speaker = MeetingSpeaker(storageKey: speakerKey) {
                return speaker.resolvedDisplayLabel(using: aliases)
            }
            return aliases[speakerKey] ?? fallbackSpeakerLabel
        }

        var speakerColor: Color {
            if let speaker = MeetingSpeaker(storageKey: speakerKey) {
                return speaker.color
            }
            if let speaker = MeetingSpeaker.legacySpeaker(forTranscriptLabel: fallbackSpeakerLabel) {
                return speaker.color
            }
            return MeetingSpeaker.them.color
        }
    }

    struct ChecklistLineMetadata: Sendable, Equatable {
        let cleanedText: String
        let normalizedCleanedText: String
        let rawMetadataSegments: [String]
        let metadataSegments: [String]
        let timestampOffsets: [TimeInterval]
    }

    static func parseHeaderLine(
        _ line: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> Header? {
        guard line.hasPrefix("**"),
              let closeBold = line.range(
                of: "**",
                range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex
              )
        else {
            return nil
        }

        let rawSpeakerLabel = String(
            line[line.index(line.startIndex, offsetBy: 2)..<closeBold.lowerBound]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSpeakerLabel.isEmpty,
              let openParen = line.range(of: "("),
              let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex)
        else {
            return nil
        }

        let timestamp = String(line[openParen.upperBound..<closeParen.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpeakerKey = explicitSpeakerKey(in: line)
            ?? MeetingSpeakerAliasResolver.storageKey(
                forTranscriptLabel: rawSpeakerLabel,
                aliases: speakerAliases
            )
            ?? (parseTimestampSeconds(timestamp) != nil ? "named:\(rawSpeakerLabel.lowercased())" : nil)
        guard let speakerKey = resolvedSpeakerKey else { return nil }

        let speakerLabel = MeetingSpeaker(storageKey: speakerKey)?
            .resolvedDisplayLabel(using: speakerAliases)
            ?? speakerAliases[speakerKey]
            ?? rawSpeakerLabel

        return Header(
            speakerKey: speakerKey,
            speakerLabel: speakerLabel,
            timestamp: timestamp
        )
    }

    static func headerLine(
        speakerKey: String,
        timestamp: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> String {
        let speakerLabel = MeetingSpeaker(storageKey: speakerKey)?
            .resolvedDisplayLabel(using: speakerAliases)
            ?? speakerAliases[speakerKey]
            ?? "Speaker"
        return "**\(speakerLabel)** (\(timestamp)) <!-- speaker:\(speakerKey) -->"
    }

    static func parseTimestampSeconds(_ timestamp: String) -> TimeInterval? {
        let parts = timestamp
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
            .compactMap { Int($0) }
        switch parts.count {
        case 2: return TimeInterval(parts[0] * 60 + parts[1])
        case 3: return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default: return nil
        }
    }

    private static func explicitSpeakerKey(in line: String) -> String? {
        guard let commentRange = line.range(of: "<!-- speaker:") else { return nil }
        guard let endRange = line.range(of: "-->", range: commentRange.upperBound..<line.endIndex) else {
            return nil
        }
        let storageKey = String(line[commentRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return storageKey.isEmpty ? nil : storageKey
    }

    nonisolated static func resolveTargetLineID(
        for targetOffset: TimeInterval,
        in lines: [UtteranceLine]
    ) -> Int? {
        guard !lines.isEmpty else { return nil }
        if let exact = lines.first(where: { abs($0.offsetSeconds - targetOffset) < 0.001 }) {
            return exact.id
        }
        if let preceding = lines.last(where: { $0.offsetSeconds <= targetOffset }) {
            return preceding.id
        }
        return lines.min(by: {
            abs($0.offsetSeconds - targetOffset) < abs($1.offsetSeconds - targetOffset)
        })?.id
    }

    nonisolated static func parseUtteranceLines(
        from content: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> [UtteranceLine] {
        let lines = content.components(separatedBy: "\n")
        var inTranscript = false
        var results: [UtteranceLine] = []
        var currentSpeakerKey = ""
        var currentSpeakerLabel = ""
        var currentTimestamp = ""
        var currentOffset: TimeInterval = 0
        var currentText = ""
        var unattributedLines: [String] = []
        var index = 0

        func appendCurrentIfNeeded() {
            guard !currentText.isEmpty, !currentSpeakerKey.isEmpty else { return }
            results.append(
                UtteranceLine(
                    id: index,
                    speakerKey: currentSpeakerKey,
                    fallbackSpeakerLabel: currentSpeakerLabel,
                    timestamp: currentTimestamp,
                    offsetSeconds: currentOffset,
                    text: currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
            index += 1
            currentText = ""
        }

        for line in lines {
            if line.hasPrefix("## Transcript") {
                inTranscript = true
                continue
            }
            if inTranscript && line.hasPrefix("## ") {
                appendCurrentIfNeeded()
                break
            }
            if !inTranscript { continue }

            if let header = parseHeaderLine(line, speakerAliases: speakerAliases) {
                appendCurrentIfNeeded()
                currentSpeakerKey = header.speakerKey
                currentSpeakerLabel = header.speakerLabel
                currentTimestamp = header.timestamp
                currentOffset = parseTimestampSeconds(header.timestamp) ?? 0
            } else {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if currentSpeakerKey.isEmpty {
                        unattributedLines.append(trimmed)
                    } else {
                        currentText += (currentText.isEmpty ? "" : " ") + trimmed
                    }
                }
            }
        }
        appendCurrentIfNeeded()
        if results.isEmpty, !unattributedLines.isEmpty {
            results.append(
                UtteranceLine(
                    id: 0,
                    speakerKey: "transcript",
                    fallbackSpeakerLabel: "Transcript",
                    timestamp: "",
                    offsetSeconds: 0,
                    text: unattributedLines.joined(separator: "\n")
                )
            )
        }
        return results
    }

    nonisolated static func speakerRank(_ speaker: MeetingSpeaker) -> Int {
        switch speaker {
        case .you: return 0
        case .them: return 1
        case .participant(let id): return 100 + (MeetingSpeaker.participantIndex(for: id) ?? 999)
        }
    }

    static func sanitizedSingleLineTitle(_ raw: String) -> String {
        guard raw.contains(where: \.isNewline) else { return raw }
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    nonisolated static func resolveMatchingStoredActionItem(
        forLineBody body: String,
        fallbackCompleted: Bool,
        in storedItems: [MeetingActionItem]
    ) -> MeetingActionItem {
        let lineMetadata = extractChecklistLineMetadata(body)
        let rawCleaned = lineMetadata.cleanedText
        let normalizedCleaned = lineMetadata.normalizedCleanedText
        let normalizedBody = normalizedChecklistComparisonText(body)

        if !normalizedCleaned.isEmpty {
            let exactMatches = storedItems.filter { item in
                let candidate = normalizedChecklistComparisonText(
                    cleanedChecklistItemText(item.text)
                )
                return candidate == normalizedCleaned || candidate == normalizedBody
            }
            if exactMatches.count == 1, let singleMatch = exactMatches.first {
                return singleMatch
            }
            if exactMatches.count > 1,
               let bestMatch = exactMatches.max(by: { lhs, rhs in
                   let lhsScore = checklistMetadataMatchScore(item: lhs, lineMetadata: lineMetadata)
                   let rhsScore = checklistMetadataMatchScore(item: rhs, lineMetadata: lineMetadata)
                   if lhsScore != rhsScore {
                       return lhsScore < rhsScore
                   }
                   return lhs.isCompleted != fallbackCompleted && rhs.isCompleted == fallbackCompleted
               }),
               checklistMetadataMatchScore(item: bestMatch, lineMetadata: lineMetadata) >= 0 {
                return bestMatch
            }
        }

        if !normalizedCleaned.isEmpty {
            let substringMatches = storedItems.filter { item in
                let candidate = normalizedChecklistComparisonText(
                    cleanedChecklistItemText(item.text)
                )
                guard !candidate.isEmpty else { return false }
                return normalizedCleaned.contains(candidate) || candidate.contains(normalizedCleaned)
            }
            if substringMatches.count == 1, let uniqueMatch = substringMatches.first {
                return uniqueMatch
            }
        }

        return MeetingActionItem(
            text: rawCleaned,
            owner: lineMetadata.rawMetadataSegments.first,
            dueDate: lineMetadata.rawMetadataSegments.dropFirst().first,
            isCompleted: fallbackCompleted,
            sourceTimestamp: lineMetadata.timestampOffsets.first
        )
    }

    nonisolated static func normalizedChecklistComparisonText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    nonisolated static func extractChecklistLineMetadata(_ rawBody: String) -> ChecklistLineMetadata {
        let timestampOffsets = MeetingEnhancedNotes.extractTimestampOffsets(from: rawBody)
        var text = rawBody
            .replacingOccurrences(of: #"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var rawSegments: [String] = []
        // Strip trailing italicized owner/due metadata even when parenthesized text is nested.
        while true {
            let metaRange: Range<String.Index>?
            let closeOffset: Int
            if text.hasSuffix(")*") {
                metaRange = text.range(of: "*(", options: .backwards)
                closeOffset = 2
            } else if text.hasSuffix(")") {
                metaRange = text.range(of: " *(", options: .backwards)
                closeOffset = 1
            } else {
                metaRange = nil
                closeOffset = 0
            }
            guard let metaRange else { break }
            let candidate = String(text[..<metaRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { break }

            let innerStart = metaRange.upperBound
            let innerEnd = text.index(text.endIndex, offsetBy: -closeOffset)
            if innerStart < innerEnd {
                let inner = String(text[innerStart..<innerEnd])
                let parts = inner
                    .components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                rawSegments.insert(contentsOf: parts, at: 0)
            }
            text = candidate
        }

        // Strip trailing `(due ...)` / `(by ...)` / `(before ...)` / `(until ...)` / `(Owner: ...)` metadata.
        if text.hasSuffix(")"),
           let openIdx = text.lastIndex(of: "(") {
            let prefix = String(text[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(text[text.index(after: openIdx)..<text.index(before: text.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let innerLower = inner.lowercased()
            let isDueOrOwnerTag = innerLower.hasPrefix("due ")
                || innerLower.hasPrefix("due:")
                || innerLower.hasPrefix("by ")
                || innerLower.hasPrefix("before ")
                || innerLower.hasPrefix("until ")
                || innerLower.contains("owner:")
            if !prefix.isEmpty && isDueOrOwnerTag {
                for part in inner.components(separatedBy: CharacterSet(charactersIn: "·,;")) {
                    let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    let pieceLower = piece.lowercased()
                    if pieceLower.hasPrefix("owner:") {
                        let rawOwner = String(piece.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rawOwner.isEmpty { rawSegments.insert(rawOwner, at: 0) }
                    } else if let normalizedDue = MeetingActionItemExtractor.normalizeDueDate(piece) {
                        rawSegments.append(normalizedDue)
                    } else if !piece.isEmpty {
                        rawSegments.append(piece)
                    }
                }
                text = prefix
            }
        }

        // Peel leading `**Owner** — `, `Owner — `, `**Owner**: `, `Owner: ` when owner is plausible.
        let leadingOwner = MeetingActionItemExtractor.peelLeadingOwnerPrefix(from: text, knownNames: [])
        if let owner = leadingOwner.owner {
            rawSegments.insert(owner, at: 0)
            text = leadingOwner.body
        }

        let cleanedText = text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCleanedText = normalizedChecklistComparisonText(cleanedText)
        let metadataSegments = rawSegments
            .map { normalizedChecklistComparisonText($0) }
            .filter { !$0.isEmpty }
        return ChecklistLineMetadata(
            cleanedText: cleanedText,
            normalizedCleanedText: normalizedCleanedText,
            rawMetadataSegments: rawSegments,
            metadataSegments: metadataSegments,
            timestampOffsets: timestampOffsets
        )
    }

    nonisolated static func cleanedChecklistItemText(_ rawBody: String) -> String {
        extractChecklistLineMetadata(rawBody).cleanedText
    }

    private nonisolated static func metadataSegmentScore(
        expected: String?,
        segments: [String],
        exactWeight: Int
    ) -> Int {
        guard let expected else { return 0 }
        let normalized = normalizedChecklistComparisonText(expected)
        guard !normalized.isEmpty else { return 0 }
        guard !segments.isEmpty else { return -1 }
        if segments.contains(normalized) {
            return exactWeight
        }
        if segments.contains(where: { $0.contains(normalized) || normalized.contains($0) }) {
            return exactWeight / 2
        }
        return -exactWeight
    }

    nonisolated static func timestampSimilarityScore(
        _ lhs: TimeInterval,
        _ rhs: TimeInterval
    ) -> Int {
        let sameDisplayedSecond = max(0, Int(lhs)) == max(0, Int(rhs))
        let delta = abs(lhs - rhs)
        // Prioritize matching rendered `[m:ss]` citation second over sub-second proximity across second boundaries.
        if sameDisplayedSecond {
            return delta < 0.05 ? 5 : 4
        }
        if delta <= 1.0 {
            return 2
        }
        return -3
    }

    nonisolated static func checklistMetadataMatchScore(
        item: MeetingActionItem,
        lineMetadata: ChecklistLineMetadata
    ) -> Int {
        var score = metadataSegmentScore(
            expected: item.owner,
            segments: lineMetadata.metadataSegments,
            exactWeight: 4
        )
        score += metadataSegmentScore(
            expected: item.dueDate,
            segments: lineMetadata.metadataSegments,
            exactWeight: 2
        )
        if let timestamp = item.sourceTimestamp {
            if lineMetadata.timestampOffsets.isEmpty {
                score -= 1
            } else if let bestTimestampScore = lineMetadata.timestampOffsets
                .map({ timestampSimilarityScore(timestamp, $0) })
                .max() {
                score += bestTimestampScore
            }
        }
        return score
    }

    private nonisolated static func actionItemPairSimilarityScore(
        _ lhs: MeetingActionItem,
        _ rhs: MeetingActionItem
    ) -> Int {
        var score = 0
        let lhsOwner = lhs.owner.map(normalizedChecklistComparisonText) ?? ""
        let rhsOwner = rhs.owner.map(normalizedChecklistComparisonText) ?? ""
        if !lhsOwner.isEmpty && !rhsOwner.isEmpty {
            score += (lhsOwner == rhsOwner) ? 4 : -4
        } else if lhsOwner != rhsOwner {
            score -= 1
        }
        let lhsDue = lhs.dueDate.map(normalizedChecklistComparisonText) ?? ""
        let rhsDue = rhs.dueDate.map(normalizedChecklistComparisonText) ?? ""
        if !lhsDue.isEmpty && !rhsDue.isEmpty {
            score += (lhsDue == rhsDue) ? 2 : -2
        } else if lhsDue != rhsDue {
            score -= 1
        }
        if let tsA = lhs.sourceTimestamp, let tsB = rhs.sourceTimestamp {
            score += timestampSimilarityScore(tsA, tsB)
        } else if (lhs.sourceTimestamp == nil) != (rhs.sourceTimestamp == nil) {
            score -= 1
        }
        return score
    }

    private nonisolated static func parseChecklistLine(
        _ line: String
    ) -> (leadingWhitespace: String, isChecked: Bool, remainder: String, metadata: ChecklistLineMetadata)? {
        let leading = String(line.prefix { $0 == " " || $0 == "\t" })
        let rest = line.dropFirst(leading.count)
        let isChecked: Bool
        let afterMarker: Substring
        if rest.hasPrefix("- [ ] ") {
            isChecked = false
            afterMarker = rest.dropFirst(6)
        } else if rest.hasPrefix("- [x] ") || rest.hasPrefix("- [X] ") {
            isChecked = true
            afterMarker = rest.dropFirst(6)
        } else {
            return nil
        }
        let remainder = String(afterMarker)
        let metadata = extractChecklistLineMetadata(remainder)
        return (leading, isChecked, remainder, metadata)
    }

    nonisolated static func setChecklistState(
        for actionItem: MeetingActionItem,
        isCompleted targetCompleted: Bool,
        in enhancedNotes: inout String?
    ) -> Bool {
        guard let md = enhancedNotes else { return false }
        let targetNormalized = normalizedChecklistComparisonText(cleanedChecklistItemText(actionItem.text))
        guard !targetNormalized.isEmpty else { return false }

        var lines = md.components(separatedBy: "\n")
        var bestCandidate: (index: Int, score: Int, needsStateFlip: Bool)?
        for (index, line) in lines.enumerated() {
            guard let parsed = parseChecklistLine(line) else { continue }
            let matches = normalizedChecklistComparisonText(parsed.remainder) == targetNormalized
                || parsed.metadata.normalizedCleanedText == targetNormalized
            guard matches else { continue }
            let score = checklistMetadataMatchScore(item: actionItem, lineMetadata: parsed.metadata)
            let needsStateFlip = parsed.isChecked != targetCompleted
            if let currentBest = bestCandidate {
                let isBetter = score > currentBest.score
                    || (score == currentBest.score && needsStateFlip && !currentBest.needsStateFlip)
                if isBetter {
                    bestCandidate = (index, score, needsStateFlip)
                }
            } else {
                bestCandidate = (index, score, needsStateFlip)
            }
        }

        guard let targetLineIndex = bestCandidate?.index,
              let parsed = parseChecklistLine(lines[targetLineIndex]) else {
            return false
        }

        let box = targetCompleted ? "[x]" : "[ ]"
        lines[targetLineIndex] = "\(parsed.leadingWhitespace)- \(box) \(parsed.remainder)"
        enhancedNotes = lines.joined(separator: "\n")
        return true
    }

    nonisolated static func applyActionItemToggle(
        _ actionItem: MeetingActionItem,
        items: inout [MeetingActionItem],
        enhancedNotes: inout String?
    ) -> Bool {
        let targetCompleted: Bool
        let resolvedChecklistItem: MeetingActionItem
        let resolvedIndex: Int? = {
            if let idMatch = items.firstIndex(where: { $0.id == actionItem.id }) {
                return idMatch
            }
            let targetNormalized = normalizedChecklistComparisonText(cleanedChecklistItemText(actionItem.text))
            guard !targetNormalized.isEmpty else { return nil }
            let textMatches = items.indices.filter {
                normalizedChecklistComparisonText(cleanedChecklistItemText(items[$0].text)) == targetNormalized
            }
            guard !textMatches.isEmpty else { return nil }
            if textMatches.count == 1 {
                let onlyIdx = textMatches[0]
                return actionItemPairSimilarityScore(items[onlyIdx], actionItem) >= -2 ? onlyIdx : nil
            }
            let bestIdx = textMatches.max { lhs, rhs in
                let lhsScore = actionItemPairSimilarityScore(items[lhs], actionItem)
                let rhsScore = actionItemPairSimilarityScore(items[rhs], actionItem)
                if lhsScore != rhsScore {
                    return lhsScore < rhsScore
                }
                let lhsSameCompleted = items[lhs].isCompleted == actionItem.isCompleted
                let rhsSameCompleted = items[rhs].isCompleted == actionItem.isCompleted
                if lhsSameCompleted != rhsSameCompleted {
                    return !lhsSameCompleted && rhsSameCompleted
                }
                return lhs > rhs
            }
            guard let bestIdx, actionItemPairSimilarityScore(items[bestIdx], actionItem) >= 0 else {
                return nil
            }
            return bestIdx
        }()

        if let idx = resolvedIndex {
            items[idx].isCompleted.toggle()
            targetCompleted = items[idx].isCompleted
            resolvedChecklistItem = items[idx]
        } else {
            var copy = actionItem
            copy.isCompleted.toggle()
            items.append(copy)
            targetCompleted = copy.isCompleted
            resolvedChecklistItem = copy
        }

        return setChecklistState(for: resolvedChecklistItem, isCompleted: targetCompleted, in: &enhancedNotes)
    }

    nonisolated static func allowsPublicRecapShare(decision: PremiumFeatureAccessDecision) -> Bool {
        if case .unlimited = decision {
            return true
        }
        return false
    }
}

// MARK: - Participant Voiceprint Alias Enrollment

@MainActor
enum MeetingVoiceprintEnrollmentHelper {
    private static var pendingTask: Task<Void, Never>?

    /// Default post-mutation refresh hook wired by `AppState` so every speaker alias
    /// enroll/rename/clear refreshes Unified Memory resolved entities after the vault write.
    static var defaultPostMutationRefresh: (@Sendable (_ meetingID: UUID, _ didMutateVault: Bool) async -> Void)?

    @discardableResult
    static func enrollVoiceprintsFromRenamedAliases(
        meetingID: UUID,
        previousAliases: MeetingSpeakerAliasMap,
        newAliases: MeetingSpeakerAliasMap,
        attendeeNames: [String],
        attendeeEmails: [String],
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        learningEnabled: Bool? = nil,
        confirmSpeakerKeys: Set<String> = [],
        onVaultWriteFinished: (@Sendable (_ didMutateVault: Bool) async -> Void)? = nil,
        onVaultMutationFinished: (@Sendable (_ didMutateVault: Bool) async -> Void)? = nil
    ) -> Task<Void, Never>? {
        let isLearningEnabled = learningEnabled ?? SettingsManager.shared.meetingVoiceprintLearningEnabled

        let allParticipantKeys = Set(previousAliases.keys)
            .union(newAliases.keys)
            .union(confirmSpeakerKeys)
            .filter { $0.hasPrefix("participant:") }
        var changedAliases: [(storageKey: String, previousName: String?, newName: String?)] = []
        for key in allParticipantKeys.sorted() {
            let prev = previousAliases[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = newAliases[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normPrev = (prev?.isEmpty == false) ? prev : nil
            let normNext = (next?.isEmpty == false) ? next : nil
            let isExplicitConfirm = confirmSpeakerKeys.contains(key) && normNext != nil
            guard normPrev != normNext || isExplicitConfirm else { continue }
            changedAliases.append((storageKey: key, previousName: normPrev, newName: normNext))
        }
        guard !changedAliases.isEmpty else { return nil }
        // If voiceprint learning was turned off after prior enrollment, still allow clearing/revoking
        // existing contributions when `previousName != nil`; only skip brand-new enrollments.
        guard isLearningEnabled || changedAliases.contains(where: { $0.previousName != nil }) else {
            return nil
        }

        let attendeePairs = MeetingPerson.pair(names: attendeeNames, emails: attendeeEmails)
        let clearGeneration = vault.currentClearGeneration()
        let defaultRefresh = defaultPostMutationRefresh

        let previousTask = pendingTask
        let task = Task.detached(priority: .utility) {
            _ = await previousTask?.value
            func resolvedEmail(for displayName: String) -> String? {
                let matchingEmails = attendeePairs.compactMap { person -> String? in
                    guard person.name?.caseInsensitiveCompare(displayName) == .orderedSame
                            || person.email?.caseInsensitiveCompare(displayName) == .orderedSame else {
                        return nil
                    }
                    return person.email
                }
                return Set(matchingEmails).count == 1 ? matchingEmails.first : nil
            }

            let clusters = vault.loadMeetingClusterEmbeddings(meetingID: meetingID) ?? []
            let clusterByKey = Dictionary(uniqueKeysWithValues: clusters.map { ($0.storageKey, $0) })
            let orgPeopleRecords = await MainActor.run { OrganizationStore.shared.state.people }

            var didMutateVault = false
            for item in changedAliases {
                let cluster = clusterByKey[item.storageKey]
                let prevEmail = item.previousName.flatMap { resolvedEmail(for: $0) }
                let prevTarget = item.previousName.flatMap {
                    OrganizationStore.canonicalEnrollmentTarget(
                        forKey: prevEmail,
                        displayName: $0,
                        email: prevEmail,
                        records: orgPeopleRecords
                    )
                }
                let effectiveNewName = isLearningEnabled ? item.newName : nil
                let effectiveNewEmail = effectiveNewName.flatMap { resolvedEmail(for: $0) }
                let newTarget = effectiveNewName.flatMap {
                    OrganizationStore.canonicalEnrollmentTarget(
                        forKey: effectiveNewEmail,
                        displayName: $0,
                        email: effectiveNewEmail,
                        records: orgPeopleRecords
                    )
                }
                if (try? vault.replaceMeetingContribution(
                    meetingID: meetingID,
                    previousDisplayName: item.previousName,
                    previousEmail: prevEmail,
                    newDisplayName: effectiveNewName,
                    newEmail: effectiveNewEmail,
                    embedding: cluster?.embedding,
                    speechSeconds: cluster?.cleanSpeechSeconds ?? 0,
                    expectedClearGeneration: clearGeneration,
                    previousCanonicalTarget: prevTarget,
                    newCanonicalTarget: newTarget
                )) == true {
                    didMutateVault = true
                }
            }

            if let onVaultWriteFinished {
                await onVaultWriteFinished(didMutateVault)
            }
            if let onVaultMutationFinished {
                await onVaultMutationFinished(didMutateVault)
            } else if let defaultRefresh {
                await defaultRefresh(meetingID, didMutateVault)
            }
        }
        pendingTask = task
        return task
    }
}
