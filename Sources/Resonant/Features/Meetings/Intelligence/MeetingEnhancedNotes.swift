import Foundation

/// Structured timestamp link extracted or cited inside enhanced notes and Q&A answers.
struct MeetingTimestampCitation: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    let timestampSeconds: TimeInterval
    let speakerLabel: String
    let excerpt: String

    init(
        id: UUID = UUID(),
        timestampSeconds: TimeInterval,
        speakerLabel: String,
        excerpt: String
    ) {
        self.id = id
        self.timestampSeconds = max(0, timestampSeconds)
        self.speakerLabel = speakerLabel
        self.excerpt = excerpt
    }

    var formattedTimestamp: String {
        let total = max(0, Int(timestampSeconds))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Conversational Ask-Meeting Q&A turn persisted per meeting entry.
struct MeetingChatMessage: Identifiable, Codable, Sendable, Equatable {
    enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    let content: String
    let citations: [MeetingTimestampCitation]
    let recipeID: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        citations: [MeetingTimestampCitation] = [],
        recipeID: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.citations = citations
        self.recipeID = recipeID
        self.createdAt = createdAt
    }
}

/// Result of enhancing a meeting's human notes + transcript via local or cloud intelligence.
struct MeetingEnhancedNotes: Codable, Sendable, Equatable {
    let markdown: String
    let actionItems: [MeetingActionItem]
    let summaryLine: String
    let engineName: String
    let templateID: String
    let templateName: String
    let generatedAt: Date

    /// Extracts `[MM:SS]` or `[H:MM:SS]` timestamp citations embedded in markdown text.
    static func extractTimestampOffsets(from markdown: String) -> [TimeInterval] {
        guard let regex = try? NSRegularExpression(pattern: #"\[(\d{1,2}:)?(\d{1,3}):(\d{2})\]"#) else {
            return []
        }
        let nsRange = NSRange(markdown.startIndex..<markdown.endIndex, in: markdown)
        return regex.matches(in: markdown, range: nsRange).compactMap { match -> TimeInterval? in
            let hasHours = match.range(at: 1).location != NSNotFound
            guard let secondRange = Range(match.range(at: 3), in: markdown),
                  let minuteRange = Range(match.range(at: 2), in: markdown),
                  let seconds = Int(markdown[secondRange]),
                  let minutes = Int(markdown[minuteRange]) else {
                return nil
            }
            if hasHours,
               let hourRange = Range(match.range(at: 1), in: markdown),
               let hours = Int(markdown[hourRange].dropLast()) {
                return TimeInterval(hours * 3600 + minutes * 60 + seconds)
            }
            return TimeInterval(minutes * 60 + seconds)
        }
    }

    /// Formats a TimeInterval into canonical `[M:SS]` citation format.
    static func formatCitation(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "[%d:%02d]", m, s)
    }
}

/// Controls how post-meeting note enhancement & Q&A route between on-device and cloud models.
enum MeetingEnhancementMode: String, CaseIterable, Codable, Sendable {
    case local = "local"
    case automatic = "automatic"
    case cloud = "cloud"

    var displayName: String {
        switch self {
        case .local:
            return "On-Device Only"
        case .automatic:
            return "Smart Auto (Local + Cloud)"
        case .cloud:
            return "Cloud AI"
        }
    }

    var shortLabel: String {
        switch self {
        case .local:
            return "On-Device"
        case .automatic:
            return "Smart Auto"
        case .cloud:
            return "Cloud"
        }
    }

    var description: String {
        switch self {
        case .local:
            return "Synthesizes notes and Q&A 100% locally on your Mac with zero network calls."
        case .automatic:
            return "Produces instant on-device enhanced notes right after stop, then refines with Cloud AI when available."
        case .cloud:
            return "Uses Cloud AI (with instant on-device preview while waiting)."
        }
    }
}
