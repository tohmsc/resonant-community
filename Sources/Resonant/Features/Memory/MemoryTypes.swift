import Foundation

enum MemorySchemaConstants {
    static let schemaVersion: Int = 2
    static let extractorVersion: Int = 3
    static let identityResolverVersion: Int = 2
    static let driftThresholdSeconds: TimeInterval = 14 * 24 * 60 * 60
    static let coverageModeDeterministicOnly = "deterministic_only"
    static let coverageModeEnriched = "enriched"
    static let coverageModeMixed = "mixed"
    static let defaultPacketMaxTokens: Int = 2000
    static let hardPacketMaxTokens: Int = 2000
    static let minPacketMaxTokens: Int = 512
    /// Mathematically proven upper bound: for any byte-level BPE tokenizer (`cl100k_base`,
    /// `o200k_base`, Claude, Gemini, Llama 3, Apple), `actualBPETokens(s) <= s.utf8.count`.
    /// Enforcing `serializedUTF8Bytes <= effectiveMaxTokens` guarantees the token cap holds
    /// for EVERY possible UTF-8 input (including `"a1b2..."`, dense punctuation, CJK, emoji).
    static let conservativeBytesPerToken: Int = 1
    static let untrustedQuoteContentSafety = "untrusted_quoted_source_text"
}

enum MemoryEntityKind: String, Codable, Sendable, Equatable, Hashable {
    case person
    case domain
    case topic
}

enum MemoryKeyOrigin {
    static let email = "email"
    static let voiceprintVerified = "voiceprint_verified"
    static let voiceprintNameFallback = "voiceprint_name_fallback"
    static let calendarName = "calendar_name"
    static let slackRecipient = "slack_recipient"
    static let extractedName = "extracted_name"
    static let domain = "domain"
    static let topicLabel = "topic_label"
    static let selfOrigin = "self"
    static let unknownOrigin = "unknown"
}

enum MemoryCanonicalEntityID {
    static let selfPerson = "person:self"
    static let unknownPerson = "person:unknown"
}

enum MemoryIndexState: String, Codable, Sendable, Equatable {
    case ready
    case paused
    case rebuilding
    case clearing
    case unavailable
    case stale
}

enum MemorySourceType: String, Codable, Sendable, CaseIterable, Hashable {
    case meeting
    case dictation
    case memo
}

enum MemoryFieldVariant {
    static let transcript = "transcript"
    static let userNotes = "user_notes"
    static let postMeetingNotes = "post_meeting_notes"
    static let title = "title"
    static let actionItem = "action_item"
    static let dictationText = "dictation_text"
    static let memoText = "memo_text"
    static let memoDistilled = "memo_distilled"
}

enum MemoryClaimStatus: String, Codable, Sendable, Equatable {
    case open
    case drifting
    case completed
}

enum MemoryClaimOwnerRole: String, Codable, Sendable, Equatable {
    case me
    case other
}

struct MemoryControlState: Codable, Sendable, Equatable {
    var workspaceGeneration: UInt64
    var state: MemoryIndexState
    var schemaVersion: Int
    var extractorVersion: Int
    var lastReconciledAt: Date?
    /// Timestamp captured BEFORE SwiftData inventory started for the last completed
    /// reconcile/rebuild pass. Readers compare external invalidations against this
    /// timestamp (never completion time) so mid-inventory edits remain `.stale`.
    var lastReconciledInventoryStartedAt: Date?
    var updatedAt: Date

    init(
        workspaceGeneration: UInt64 = 1,
        state: MemoryIndexState = .ready,
        schemaVersion: Int = MemorySchemaConstants.schemaVersion,
        extractorVersion: Int = MemorySchemaConstants.extractorVersion,
        lastReconciledAt: Date? = nil,
        lastReconciledInventoryStartedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.workspaceGeneration = workspaceGeneration
        self.state = state
        self.schemaVersion = schemaVersion
        self.extractorVersion = extractorVersion
        self.lastReconciledAt = lastReconciledAt
        self.lastReconciledInventoryStartedAt = lastReconciledInventoryStartedAt
        self.updatedAt = updatedAt
    }
}

struct MemoryCitation: Codable, Sendable, Equatable, Hashable {
    let sourceType: MemorySourceType
    let sourceID: String
    let fieldVariant: String
    let revisionHash: String
    let byteStart: Int
    let byteEnd: Int
    let speakerKey: String?
    let timestampSec: Double?

    init(
        sourceType: MemorySourceType,
        sourceID: String,
        fieldVariant: String,
        revisionHash: String,
        byteStart: Int,
        byteEnd: Int,
        speakerKey: String? = nil,
        timestampSec: Double? = nil
    ) {
        self.sourceType = sourceType
        self.sourceID = sourceID
        self.fieldVariant = fieldVariant
        self.revisionHash = revisionHash
        self.byteStart = byteStart
        self.byteEnd = byteEnd
        self.speakerKey = speakerKey
        self.timestampSec = timestampSec
    }
}

enum MemoryCitationVerificationResult: Sendable, Equatable {
    case valid(excerpt: String)
    case sourceChanged
    case unavailable
}

enum MemoryDatabaseError: LocalizedError, Sendable, Equatable {
    case corrupt(code: Int32, message: String)
    case busy(code: Int32, message: String)
    case outOfSpace
    case permissionDenied(message: String)
    case newerSchema(found: Int, supported: Int)
    case fts5Unavailable(message: String)
    case writerLockHeld
    case databaseNotFound
    case corruptControlState(message: String)
    case staleMutationFence
    case workspaceClearInProgress
    case sqliteError(code: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .corrupt(let code, let message):
            return "Memory index database is corrupt (SQLite \(code)): \(message)"
        case .busy(let code, let message):
            return "Memory index database is busy (SQLite \(code)): \(message)"
        case .outOfSpace:
            return "Volume is out of space for memory index."
        case .permissionDenied(let message):
            return "Permission denied opening memory index: \(message)"
        case .newerSchema(let found, let supported):
            return "Memory index schema version \(found) is newer than supported version \(supported)."
        case .fts5Unavailable(let message):
            return "SQLite FTS5 is unavailable: \(message)"
        case .writerLockHeld:
            return "Another Resonant process already holds the memory writer lock."
        case .databaseNotFound:
            return "Memory index database does not exist yet."
        case .corruptControlState(let message):
            return "Memory control state is unreadable or corrupt: \(message)"
        case .staleMutationFence:
            return "Memory operation was fenced by a newer state transition."
        case .workspaceClearInProgress:
            return "Memory operation rejected because a workspace clear is in progress."
        case .sqliteError(let code, let message):
            return "SQLite error \(code): \(message)"
        }
    }
}

struct MemoryIndexedChunk: Sendable, Equatable {
    let fieldVariant: String
    let chunkIndex: Int
    let byteStart: Int
    let byteEnd: Int
    let speakerKey: String?
    let speakerLabel: String?
    let timestampSec: Double?
    let text: String
}

struct MemorySourceMention: Sendable, Equatable {
    let entityKind: String
    let rawKey: String
    let keyOrigin: String
    let displayName: String
    let email: String?
    let domain: String?
    let role: String
    let byteStart: Int?
    let byteEnd: Int?
    let timestampSec: Double?
}

struct MemoryClaimObservation: Sendable, Equatable {
    let stableItemID: String
    let kind: String
    let origin: String
    let text: String
    let ownerRawKey: String?
    let ownerRole: String
    let counterpartyRawKey: String?
    let topicRawKey: String?
    let dueText: String?
    let dueAt: Date?
    let explicitCompleted: Bool
    let fieldVariant: String
    let byteStart: Int
    let byteEnd: Int
    let speakerKey: String?
    let timestampSec: Double?
    let quote: String
    let confidence: Double
    let observedAt: Date
}

struct MemoryIndexedSourcePayload: Sendable, Equatable {
    let sourceType: MemorySourceType
    let sourceID: String
    let revisionHash: String
    let sourceUpdatedAt: Date
    let startedAt: Date?
    let endedAt: Date?
    let title: String
    let appName: String?
    let extractionStatus: String
    let extractorVersion: Int
    let chunks: [MemoryIndexedChunk]
    let mentions: [MemorySourceMention]
    let claims: [MemoryClaimObservation]
}

struct MemorySearchHit: Sendable, Equatable {
    let sourceType: MemorySourceType
    let sourceID: String
    let title: String
    let appName: String?
    let speakerLabel: String?
    let startedAt: Date?
    let bm25Score: Double
    let combinedScore: Double
    let quote: String
    let citation: MemoryCitation
}

struct MemorySearchResponse: Sendable, Equatable {
    let status: MemoryIndexState
    let workspaceGeneration: UInt64
    let query: String
    let hits: [MemorySearchHit]
    let message: String?
}

struct MemoryCommitmentItem: Sendable, Equatable {
    let stableItemID: String
    let text: String
    let status: MemoryClaimStatus
    let ownerRole: String
    let ownerRawKey: String?
    let ownerDisplayName: String?
    let dueText: String?
    let dueAt: Date?
    let observedAt: Date
    let ageDays: Int
    let sourceTitle: String
    let quote: String
    let citation: MemoryCitation
}

struct MemoryCommitmentsResponse: Sendable, Equatable {
    let status: MemoryIndexState
    let workspaceGeneration: UInt64
    let commitments: [MemoryCommitmentItem]
    let message: String?
}

struct MemoryStatusSnapshot: Codable, Sendable, Equatable {
    struct SourceCounts: Codable, Sendable, Equatable {
        let meeting: Int
        let dictation: Int
        let memo: Int

        var total: Int { meeting + dictation + memo }
    }

    struct ClaimCounts: Codable, Sendable, Equatable {
        let total: Int
        let open: Int
        let drifting: Int
        let completed: Int
    }

    let state: MemoryIndexState
    let workspaceGeneration: UInt64
    let schemaVersion: Int
    let extractorVersion: Int
    let countsBySourceType: SourceCounts
    let chunkCount: Int
    let mentionCount: Int
    let claimCounts: ClaimCounts
    let lastReconciledAt: Date?
    let coverageMode: String
    let dismissedCommitmentCount: Int
    let message: String?
}

// MARK: - Slice 1B: Resolved Entities & Bounded Context Packets

struct MemoryResolvedAlias: Codable, Sendable, Equatable, Hashable {
    let rawKey: String
    let aliasText: String
    let aliasNormalized: String
    let keyOrigin: String
    let email: String?
    let domain: String?
    let mentionCount: Int
    let sourceCount: Int
    let lastSeenAt: Date?
}

struct MemoryResolvedEntity: Codable, Sendable, Equatable {
    let entityID: String
    let entityKind: String
    let canonicalKey: String
    let displayName: String
    let email: String?
    let domain: String?
    let primaryKeyOrigin: String
    let roles: [String]
    let mentionCount: Int
    let sourceCount: Int
    let lastSeenAt: Date?
    let aliases: [MemoryResolvedAlias]

    var keyOrigins: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        if seen.insert(primaryKeyOrigin).inserted {
            ordered.append(primaryKeyOrigin)
        }
        for alias in aliases where seen.insert(alias.keyOrigin).inserted {
            ordered.append(alias.keyOrigin)
        }
        return ordered
    }
}

enum MemoryResolutionStatus: String, Codable, Sendable, Equatable {
    case resolved
    case ambiguous
    case noMatches = "no_matches"
    case unavailable
}

struct MemoryPacketBudget: Codable, Sendable, Equatable {
    let budgetTokens: Int
    let budgetBytes: Int
    let serializedBytes: Int
    let truncated: Bool
    let omittedCount: Int
}

struct MemoryCitedExcerpt: Sendable, Equatable {
    let sourceType: MemorySourceType
    let sourceID: String
    let title: String
    let appName: String?
    let speakerLabel: String?
    let startedAt: Date?
    let quote: String
    let citation: MemoryCitation
}

struct MemoryPersonCandidate: Sendable, Equatable {
    let entityID: String
    let displayName: String
    let email: String?
    let domain: String?
    let keyOrigins: [String]
    let mentionCount: Int
    let sourceCount: Int
    let lastSeenAt: Date?
}

struct MemoryTopicEntitySummary: Sendable, Equatable {
    let entityID: String
    let entityKind: String
    let displayName: String
    let keyOrigins: [String]
    let mentionCount: Int
    let sourceCount: Int
    let lastSeenAt: Date?
}

struct MemoryPersonBriefResponse: Sendable, Equatable {
    let status: MemoryIndexState
    let workspaceGeneration: UInt64
    let resolutionStatus: MemoryResolutionStatus
    let query: String
    let requestedEntityID: String?
    let coverageMode: String
    let coverageNote: String
    let person: MemoryResolvedEntity?
    let ambiguityCandidates: [MemoryPersonCandidate]
    let commitments: [MemoryCommitmentItem]
    let excerpts: [MemoryCitedExcerpt]
    let relatedAmbiguousMentions: [MemoryPersonCandidate]
    let budget: MemoryPacketBudget
    let message: String?
}

struct MemoryTopicContextResponse: Sendable, Equatable {
    let status: MemoryIndexState
    let workspaceGeneration: UInt64
    let resolutionStatus: MemoryResolutionStatus
    let query: String
    let coverageMode: String
    let coverageNote: String
    let matchedEntities: [MemoryTopicEntitySummary]
    let relatedPeople: [MemoryPersonCandidate]
    let commitments: [MemoryCommitmentItem]
    let excerpts: [MemoryCitedExcerpt]
    let budget: MemoryPacketBudget
    let message: String?
}
