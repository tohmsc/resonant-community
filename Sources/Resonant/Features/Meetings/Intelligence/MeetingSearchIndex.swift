import Foundation

/// Full-text search and filtering engine across all meeting artifacts:
/// titles, participants, human notes, enhanced notes, action items, bookmarks, and transcripts.
enum MeetingSearchIndex {

    struct Document: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let durationSeconds: Double
        let detectedApp: String?
        let folderID: String?
        let templateID: String?
        let isPinned: Bool
        let attendees: [String]
        let organizerName: String?
        let humanNotes: String
        let postMeetingNotes: String
        let enhancedNotes: String
        let actionItems: [MeetingActionItem]
        let bookmarks: [MeetingBookmark]
        let transcriptText: String?

        @MainActor
        init(entry: MeetingEntry, transcriptText: String? = nil) {
            self.id = entry.id
            self.title = entry.displayTitle
            self.startedAt = entry.startedAt
            self.durationSeconds = entry.durationSeconds
            self.detectedApp = entry.detectedApp
            self.folderID = entry.folderID
            self.templateID = entry.templateID
            self.isPinned = entry.pinned
            self.attendees = entry.attendeeNames
            self.organizerName = entry.organizerName
            self.humanNotes = entry.userNotes ?? ""
            self.postMeetingNotes = entry.postMeetingNotes ?? ""
            self.enhancedNotes = entry.enhancedNotes ?? entry.summary ?? ""
            self.actionItems = entry.actionItems
            self.bookmarks = entry.bookmarks
            self.transcriptText = transcriptText
        }

        init(
            id: UUID,
            title: String,
            startedAt: Date,
            durationSeconds: Double,
            detectedApp: String? = nil,
            folderID: String? = nil,
            templateID: String? = nil,
            isPinned: Bool = false,
            attendees: [String] = [],
            organizerName: String? = nil,
            humanNotes: String = "",
            postMeetingNotes: String = "",
            enhancedNotes: String = "",
            actionItems: [MeetingActionItem] = [],
            bookmarks: [MeetingBookmark] = [],
            transcriptText: String? = nil
        ) {
            self.id = id
            self.title = title
            self.startedAt = startedAt
            self.durationSeconds = durationSeconds
            self.detectedApp = detectedApp
            self.folderID = folderID
            self.templateID = templateID
            self.isPinned = isPinned
            self.attendees = attendees
            self.organizerName = organizerName
            self.humanNotes = humanNotes
            self.postMeetingNotes = postMeetingNotes
            self.enhancedNotes = enhancedNotes
            self.actionItems = actionItems
            self.bookmarks = bookmarks
            self.transcriptText = transcriptText
        }
    }

    struct Filter: Sendable, Equatable {
        var query: String = ""
        var folderID: String? = nil
        var templateID: String? = nil
        var pinnedOnly: Bool = false
    }

    struct SearchMatch: Sendable, Equatable {
        let id: UUID
        let score: Int
        let matchedField: String
        let snippet: String?
    }

    static func search(
        documents: [Document],
        filter: Filter,
        transcriptLoader: ((UUID) -> String?)? = nil
    ) -> [SearchMatch] {
        let trimmedQuery = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = trimmedQuery
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        var matches: [SearchMatch] = []
        for doc in documents {
            if let folderID = filter.folderID, doc.folderID != folderID { continue }
            if let templateID = filter.templateID, doc.templateID != templateID { continue }
            if filter.pinnedOnly && !doc.isPinned { continue }

            guard !terms.isEmpty else {
                matches.append(SearchMatch(
                    id: doc.id,
                    score: doc.isPinned ? 2 : 1,
                    matchedField: "Recent",
                    snippet: nil
                ))
                continue
            }

            let participantText = ([doc.organizerName].compactMap { $0 } + doc.attendees).joined(separator: " ")
            let actionText = doc.actionItems.map { [$0.text, $0.owner, $0.dueDate].compactMap { $0 }.joined(separator: " ") }.joined(separator: "\n")
            let bookmarkText = doc.bookmarks.map { "\($0.label) \($0.formattedTimestamp)" }.joined(separator: "\n")

            let fieldCandidates: [(label: String, text: String, weight: Int)] = [
                ("Title", doc.title, 6),
                ("Participants", participantText, 4),
                ("Enhanced Notes", doc.enhancedNotes, 3),
                ("Notes", "\(doc.humanNotes)\n\(doc.postMeetingNotes)", 3),
                ("Action Items", actionText, 3),
                ("Bookmarks", bookmarkText, 3),
            ]

            var bestScore = 0
            var totalScore = 0
            var bestField = "Notes"
            var bestText = ""

            for candidate in fieldCandidates where !candidate.text.isEmpty {
                let hits = matchedTermCount(terms: terms, in: candidate.text)
                if hits > 0 {
                    let fieldScore = hits * candidate.weight
                    totalScore += fieldScore
                    if fieldScore > bestScore {
                        bestScore = fieldScore
                        bestField = candidate.label
                        bestText = candidate.text
                    }
                }
            }

            // Lazy-load transcript only if needed (or already provided on Document)
            if totalScore == 0 || bestScore < terms.count * 2 {
                if let transcript = doc.transcriptText ?? transcriptLoader?(doc.id), !transcript.isEmpty {
                    let hits = matchedTermCount(terms: terms, in: transcript)
                    if hits > 0 {
                        totalScore += hits
                        if hits > bestScore {
                            bestScore = hits
                            bestField = "Transcript"
                            bestText = transcript
                        }
                    }
                }
            }

            // Require every query term to match across at least one combined field when multi-word query is used
            let allCombined = ([doc.title, participantText, doc.enhancedNotes, doc.humanNotes, doc.postMeetingNotes, actionText, bookmarkText, doc.transcriptText ?? transcriptLoader?(doc.id) ?? ""])
                .joined(separator: "\n")
                .lowercased()
            let matchesAllTerms = terms.allSatisfy { allCombined.contains($0) }
            guard totalScore > 0 && matchesAllTerms else { continue }

            let snippet = extractSnippet(aroundTerms: terms, in: bestText)
            matches.append(SearchMatch(
                id: doc.id,
                score: totalScore + (doc.isPinned ? 2 : 0),
                matchedField: bestField,
                snippet: snippet
            ))
        }

        if terms.isEmpty {
            return matches
        }
        return matches.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func matchedTermCount(terms: [String], in text: String) -> Int {
        let lower = text.lowercased()
        return terms.reduce(0) { count, term in
            lower.contains(term) ? count + 1 : count
        }
    }

    static func extractSnippet(aroundTerms terms: [String], in text: String, maxLength: Int = 180) -> String? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()

        let firstRange = terms.compactMap { lower.range(of: $0) }
            .min { $0.lowerBound < $1.lowerBound }

        guard let firstRange else {
            return String(cleaned.prefix(maxLength))
        }

        let offset = lower.distance(from: lower.startIndex, to: firstRange.lowerBound)
        let windowStartOffset = max(0, offset - 45)
        let startIndex = cleaned.index(cleaned.startIndex, offsetBy: windowStartOffset, limitedBy: cleaned.endIndex) ?? cleaned.startIndex
        let endIndex = cleaned.index(startIndex, offsetBy: maxLength, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
        var snippet = String(cleaned[startIndex..<endIndex])
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if startIndex > cleaned.startIndex { snippet = "…" + snippet }
        if endIndex < cleaned.endIndex { snippet += "…" }
        return snippet
    }
}
