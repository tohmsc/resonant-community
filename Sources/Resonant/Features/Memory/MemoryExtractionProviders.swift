import Foundation

/// Memory-specific AI extraction engine allowlist.
/// Intentionally EXCLUDES Subscription CLI (`cli` / `claude` / `codex`) so background
/// memory extraction NEVER probes or spawns CLI subprocesses.
enum MemoryExtractionEngineKind: String, Codable, Sendable, Equatable {
    case appleIntelligence = "apple"
    case localAI = "local_ai"
    case byok = "byok"
    case deterministicOnly = "deterministic_only"
}

/// Strictly allowlisted extraction request.
/// NEVER accepts ambient/screen-scrape fields (`selectedText`, `focusedFieldContent`,
/// `visibleTextSnippets`, `browserURL`, `windowTitle`, `slackRecipient`).
struct MemoryExtractionRequest: Sendable, Equatable {
    let sourceType: MemorySourceType
    let sourceID: String
    let revisionHash: String
    let fieldVariant: String
    let title: String
    let startedAt: Date?
    let participants: [MemoryExtractionParticipant]
    let canonicalText: String
    let segments: [MemoryExtractionSegment]
    let workspaceGeneration: UInt64
    let maxInputChars: Int

    init(
        sourceType: MemorySourceType,
        sourceID: String,
        revisionHash: String,
        fieldVariant: String,
        title: String,
        startedAt: Date?,
        participants: [MemoryExtractionParticipant],
        canonicalText: String,
        segments: [MemoryExtractionSegment],
        workspaceGeneration: UInt64,
        maxInputChars: Int = 24_000
    ) {
        self.sourceType = sourceType
        self.sourceID = sourceID.lowercased()
        self.revisionHash = revisionHash
        self.fieldVariant = fieldVariant
        self.title = title
        self.startedAt = startedAt
        self.participants = participants
        self.canonicalText = canonicalText
        self.segments = segments
        self.workspaceGeneration = workspaceGeneration
        self.maxInputChars = max(500, maxInputChars)
    }

    var sourceBudgetKey: String {
        "\(sourceType.rawValue):\(sourceID):\(revisionHash)"
    }

    /// Builds a strictly allowlisted extraction request from a canonical `MemorySourceSnapshot`.
    static func from(
        snapshot: MemorySourceSnapshot,
        workspaceGeneration: UInt64,
        maxInputChars: Int = 24_000
    ) -> MemoryExtractionRequest? {
        let revHash = snapshot.revisionHash()
        switch snapshot {
        case .meeting(let meeting):
            guard let transcript = meeting.activeTranscriptContent,
                  !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let utterances = MemorySourceSnapshotBuilder.parseTranscriptUtterancesWithByteSpans(
                content: transcript,
                speakerAliases: meeting.speakerAliases
            )
            let segments = utterances.map { utt in
                let isUnlabelled = utt.speakerKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "transcript"
                return MemoryExtractionSegment(
                    speakerKey: isUnlabelled ? nil : utt.speakerKey,
                    speakerLabel: isUnlabelled ? nil : utt.speakerLabel,
                    timestampSec: utt.timestampSec,
                    byteStart: utt.byteStart,
                    byteEnd: utt.byteEnd
                )
            }
            var participants: [MemoryExtractionParticipant] = []
            var seenKeys = Set<String>()
            let paired = Self.pairParticipantsDiacriticAware(
                names: meeting.attendeeNames,
                emails: meeting.attendeeEmails
            )
            for person in paired {
                let email = person.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let key = email ?? MemoryIdentityResolver.normalizeName(person.displayName)
                guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
                participants.append(MemoryExtractionParticipant(
                    displayName: person.displayName,
                    email: email,
                    speakerKey: nil,
                    role: "attendee"
                ))
            }
            for (speakerKey, aliasLabel) in meeting.speakerAliases.sorted(by: { $0.key < $1.key }) {
                let trimmedLabel = aliasLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedLabel.isEmpty else { continue }
                let normLabel = MemoryIdentityResolver.normalizeName(trimmedLabel)
                if let idx = participants.firstIndex(where: {
                    MemoryIdentityResolver.normalizeName($0.displayName) == normLabel && $0.speakerKey == nil
                }) {
                    let existing = participants[idx]
                    participants[idx] = MemoryExtractionParticipant(
                        displayName: existing.displayName,
                        email: existing.email,
                        speakerKey: speakerKey,
                        role: existing.role
                    )
                } else {
                    participants.append(MemoryExtractionParticipant(
                        displayName: trimmedLabel,
                        email: nil,
                        speakerKey: speakerKey,
                        role: "speaker"
                    ))
                }
            }
            return MemoryExtractionRequest(
                sourceType: .meeting,
                sourceID: meeting.id.uuidString.lowercased(),
                revisionHash: revHash,
                fieldVariant: MemoryFieldVariant.transcript,
                title: meeting.displayTitle,
                startedAt: meeting.startedAt,
                participants: participants,
                canonicalText: transcript,
                segments: segments,
                workspaceGeneration: workspaceGeneration,
                maxInputChars: maxInputChars
            )

        case .dictation(let dictation):
            guard !dictation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            // Strictly exclude screen/AX-derived `slackRecipient` from outbound extraction requests
            // so names observed on screen are never transmitted to an LLM unless spoken in `text`.
            let title = dictation.appName.isEmpty ? "Dictation" : "Dictation (\(dictation.appName))"
            return MemoryExtractionRequest(
                sourceType: .dictation,
                sourceID: dictation.id.uuidString.lowercased(),
                revisionHash: revHash,
                fieldVariant: MemoryFieldVariant.dictationText,
                title: title,
                startedAt: dictation.date,
                participants: [],
                canonicalText: dictation.text,
                segments: [
                    MemoryExtractionSegment(
                        speakerKey: "you",
                        speakerLabel: "You",
                        timestampSec: nil,
                        byteStart: 0,
                        byteEnd: dictation.text.utf8.count
                    )
                ],
                workspaceGeneration: workspaceGeneration,
                maxInputChars: maxInputChars
            )

        case .memo(let memo):
            guard !memo.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let title = memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? String(memo.text.prefix(50))
                : memo.title
            return MemoryExtractionRequest(
                sourceType: .memo,
                sourceID: memo.id.uuidString.lowercased(),
                revisionHash: revHash,
                fieldVariant: MemoryFieldVariant.memoText,
                title: title,
                startedAt: memo.date,
                participants: [],
                canonicalText: memo.text,
                segments: [
                    MemoryExtractionSegment(
                        speakerKey: "you",
                        speakerLabel: "You",
                        timestampSec: nil,
                        byteStart: 0,
                        byteEnd: memo.text.utf8.count
                    )
                ],
                workspaceGeneration: workspaceGeneration,
                maxInputChars: maxInputChars
            )
        }
    }

    /// Extends `MeetingPerson.pair` with diacritic-insensitive unambiguous pairing for
    /// international names (e.g. `José García` <-> `jose.garcia@acme.com`,
    /// `Anja Müller` <-> `anja.muller@acme.com`). Still strictly refuses ambiguous or
    /// non-overlapping matches so homonyms and distinct scripts never cross-link.
    private static func pairParticipantsDiacriticAware(
        names: [String],
        emails: [String]
    ) -> [MeetingPerson] {
        let base = MeetingPerson.pair(names: names, emails: emails)
        let alreadyPaired = base.filter { $0.name != nil && $0.email != nil }
        let unpairedEmails = base.compactMap { ($0.name == nil) ? $0.email : nil }
        let unpairedNames = base.compactMap { ($0.email == nil) ? $0.name : nil }
        guard !unpairedEmails.isEmpty, !unpairedNames.isEmpty else {
            return base
        }

        func foldedTokens(_ raw: String) -> [String] {
            let folded = raw
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .lowercased()
            return folded.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 }
        }
        func localPart(_ email: String) -> String {
            String(email.lowercased().split(separator: "@").first ?? "")
        }
        func matchesDiacriticFolded(_ name: String, _ email: String) -> Bool {
            let parts = foldedTokens(name)
            let local = localPart(email)
            guard !parts.isEmpty, !local.isEmpty else { return false }
            if parts.allSatisfy({ local.contains($0) }) { return true }
            let localParts = local.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 }
            if !localParts.isEmpty, localParts.allSatisfy(parts.contains) { return true }
            return false
        }

        var result = alreadyPaired
        var usedEmailIndices = Set<Int>()
        var stillUnpairedNames: [String] = []
        for name in unpairedNames {
            let candidates = unpairedEmails.indices.filter {
                !usedEmailIndices.contains($0) && matchesDiacriticFolded(name, unpairedEmails[$0])
            }
            if candidates.count == 1,
               unpairedNames.filter({ matchesDiacriticFolded($0, unpairedEmails[candidates[0]]) }).count == 1 {
                usedEmailIndices.insert(candidates[0])
                result.append(MeetingPerson(name: name, email: unpairedEmails[candidates[0]]))
            } else {
                stillUnpairedNames.append(name)
            }
        }
        for idx in unpairedEmails.indices where !usedEmailIndices.contains(idx) {
            result.append(MeetingPerson(name: nil, email: unpairedEmails[idx]))
        }
        for name in stillUnpairedNames {
            result.append(MeetingPerson(name: name, email: nil))
        }
        return result
    }
}

// MARK: - Structured Extraction JSON Schema Models

struct MemoryExtractedCommitment: Codable, Sendable, Equatable {
    let text: String
    let quote: String
    let owner: String?
    let counterparty: String?
    let topic: String?
    let dueText: String?
    let dueAt: String?
    let negated: Bool
    let completed: Bool
    let speakerKey: String?
    let timestampSec: Double?
    let confidence: Double?

    init(
        text: String,
        quote: String,
        owner: String? = nil,
        counterparty: String? = nil,
        topic: String? = nil,
        dueText: String? = nil,
        dueAt: String? = nil,
        negated: Bool = false,
        completed: Bool = false,
        speakerKey: String? = nil,
        timestampSec: Double? = nil,
        confidence: Double? = nil
    ) {
        self.text = text
        self.quote = quote
        self.owner = owner
        self.counterparty = counterparty
        self.topic = topic
        self.dueText = dueText
        self.dueAt = dueAt
        self.negated = negated
        self.completed = completed
        self.speakerKey = speakerKey
        self.timestampSec = timestampSec
        self.confidence = confidence
    }
}

struct MemoryExtractedDecision: Codable, Sendable, Equatable {
    let text: String
    let quote: String
    let topic: String?
    let speakerKey: String?
    let timestampSec: Double?
    let confidence: Double?

    init(
        text: String,
        quote: String,
        topic: String? = nil,
        speakerKey: String? = nil,
        timestampSec: Double? = nil,
        confidence: Double? = nil
    ) {
        self.text = text
        self.quote = quote
        self.topic = topic
        self.speakerKey = speakerKey
        self.timestampSec = timestampSec
        self.confidence = confidence
    }
}

struct MemoryExtractedFact: Codable, Sendable, Equatable {
    let text: String
    let quote: String
    let topic: String?
    let speakerKey: String?
    let timestampSec: Double?
    let confidence: Double?

    init(
        text: String,
        quote: String,
        topic: String? = nil,
        speakerKey: String? = nil,
        timestampSec: Double? = nil,
        confidence: Double? = nil
    ) {
        self.text = text
        self.quote = quote
        self.topic = topic
        self.speakerKey = speakerKey
        self.timestampSec = timestampSec
        self.confidence = confidence
    }
}

struct MemoryExtractedOpenQuestion: Codable, Sendable, Equatable {
    let text: String
    let quote: String
    let topic: String?
    let speakerKey: String?
    let timestampSec: Double?
    let confidence: Double?

    init(
        text: String,
        quote: String,
        topic: String? = nil,
        speakerKey: String? = nil,
        timestampSec: Double? = nil,
        confidence: Double? = nil
    ) {
        self.text = text
        self.quote = quote
        self.topic = topic
        self.speakerKey = speakerKey
        self.timestampSec = timestampSec
        self.confidence = confidence
    }
}

struct MemoryExtractedTopic: Codable, Sendable, Equatable {
    let name: String
    let quote: String?

    init(name: String, quote: String? = nil) {
        self.name = name
        self.quote = quote
    }
}

struct MemoryExtractedPersonMention: Codable, Sendable, Equatable {
    let name: String
    let email: String?
    let role: String?
    let quote: String?

    init(name: String, email: String? = nil, role: String? = nil, quote: String? = nil) {
        self.name = name
        self.email = email
        self.role = role
        self.quote = quote
    }
}

struct MemoryExtractionResponse: Codable, Sendable, Equatable {
    let commitments: [MemoryExtractedCommitment]
    let decisions: [MemoryExtractedDecision]
    let facts: [MemoryExtractedFact]
    let openQuestions: [MemoryExtractedOpenQuestion]
    let topics: [MemoryExtractedTopic]
    let peopleMentions: [MemoryExtractedPersonMention]

    static let empty = MemoryExtractionResponse(
        commitments: [],
        decisions: [],
        facts: [],
        openQuestions: [],
        topics: [],
        peopleMentions: []
    )

    init(
        commitments: [MemoryExtractedCommitment] = [],
        decisions: [MemoryExtractedDecision] = [],
        facts: [MemoryExtractedFact] = [],
        openQuestions: [MemoryExtractedOpenQuestion] = [],
        topics: [MemoryExtractedTopic] = [],
        peopleMentions: [MemoryExtractedPersonMention] = []
    ) {
        self.commitments = commitments
        self.decisions = decisions
        self.facts = facts
        self.openQuestions = openQuestions
        self.topics = topics
        self.peopleMentions = peopleMentions
    }
}

enum MemoryExtractionError: LocalizedError, Sendable, Equatable {
    case policyDenied(String)
    case hipaaBlocked(String)
    case invalidEndpoint(String)
    case missingAPIKey(String)
    case missingModel(String)
    case redirectRejected(statusCode: Int)
    case httpError(statusCode: Int, message: String)
    case networkError(String)
    case emptyResponse
    case oversizedResponse(bytes: Int, limit: Int)
    case malformedJSON(String)
    case budgetDenied(MemoryExtractionBudgetDenialReason)
    case deferredCaptureActive
    case fenced(MemoryExtractionFenceReason)
    case unavailable(String)
    case cancelled

    var isRetryable: Bool {
        switch self {
        case .httpError(let status, _):
            return status == 429 || (500...599).contains(status)
        case .networkError:
            return true
        case .policyDenied, .hipaaBlocked, .invalidEndpoint, .missingAPIKey, .missingModel,
             .redirectRejected, .emptyResponse, .oversizedResponse, .malformedJSON,
             .budgetDenied, .deferredCaptureActive, .fenced, .unavailable, .cancelled:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .policyDenied(let msg): return msg
        case .hipaaBlocked(let msg): return msg
        case .invalidEndpoint(let msg): return msg
        case .missingAPIKey(let provider): return "Missing API key for \(provider)."
        case .missingModel(let provider): return "Missing model name for \(provider)."
        case .redirectRejected(let status): return "Rejected HTTP redirect (\(status)) for memory extraction."
        case .httpError(let status, let msg): return "Extraction HTTP error \(status): \(msg)"
        case .networkError(let msg): return "Extraction network error: \(msg)"
        case .emptyResponse: return "Extraction provider returned an empty response."
        case .oversizedResponse(let bytes, let limit): return "Extraction response (\(bytes) bytes) exceeded limit (\(limit) bytes)."
        case .malformedJSON(let msg): return "Malformed extraction JSON: \(msg)"
        case .budgetDenied(let reason): return "Extraction budget cap reached: \(reason.rawValue)."
        case .deferredCaptureActive: return "Memory extraction deferred because audio capture became active."
        case .fenced(let reason): return "Memory extraction fenced: \(reason.rawValue)."
        case .unavailable(let msg): return msg
        case .cancelled: return "Memory extraction was cancelled."
        }
    }
}

// MARK: - Strict JSON Parser

enum MemoryExtractionJSONParser {
    static let maxResponseBytes = 512_000

    static func parse(
        _ rawContent: String,
        maxBytes: Int = maxResponseBytes
    ) throws -> MemoryExtractionResponse {
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MemoryExtractionError.emptyResponse
        }
        let stripped = stripMarkdownCodeFence(trimmed)
        let utf8Count = stripped.utf8.count
        guard utf8Count <= maxBytes else {
            throw MemoryExtractionError.oversizedResponse(bytes: utf8Count, limit: maxBytes)
        }
        guard let data = stripped.data(using: .utf8) else {
            throw MemoryExtractionError.malformedJSON("Invalid UTF-8 content.")
        }

        let parsedAny: Any
        do {
            parsedAny = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw MemoryExtractionError.malformedJSON(error.localizedDescription)
        }
        guard let root = parsedAny as? [String: Any] else {
            throw MemoryExtractionError.malformedJSON("Root JSON value must be an object.")
        }

        let commitments: [MemoryExtractedCommitment] = parseArray(root["commitments"]).compactMap { item in
            guard let text = stringField(item, keys: ["text", "claim"]),
                  let quote = stringField(item, keys: ["quote", "evidence_quote"]) else {
                return nil
            }
            return MemoryExtractedCommitment(
                text: text,
                quote: quote,
                owner: stringField(item, keys: ["owner", "assignee"]),
                counterparty: stringField(item, keys: ["counterparty"]),
                topic: stringField(item, keys: ["topic"]),
                dueText: stringField(item, keys: ["due_text", "dueText", "due"]),
                dueAt: stringField(item, keys: ["due_at", "dueAt", "due_iso", "dueISO"]),
                negated: boolField(item, keys: ["negated", "is_negated", "cancelled", "canceled"]) ?? false,
                completed: boolField(item, keys: ["completed", "explicit_completed", "is_completed"]) ?? false,
                speakerKey: stringField(item, keys: ["speaker_key", "speakerKey", "speaker"]),
                timestampSec: doubleField(item, keys: ["timestamp_sec", "timestampSec", "timestamp"]),
                confidence: doubleField(item, keys: ["confidence"])
            )
        }

        let decisions: [MemoryExtractedDecision] = parseArray(root["decisions"]).compactMap { item in
            guard let text = stringField(item, keys: ["text", "decision"]),
                  let quote = stringField(item, keys: ["quote", "evidence_quote"]) else {
                return nil
            }
            return MemoryExtractedDecision(
                text: text,
                quote: quote,
                topic: stringField(item, keys: ["topic"]),
                speakerKey: stringField(item, keys: ["speaker_key", "speakerKey", "speaker"]),
                timestampSec: doubleField(item, keys: ["timestamp_sec", "timestampSec", "timestamp"]),
                confidence: doubleField(item, keys: ["confidence"])
            )
        }

        let facts: [MemoryExtractedFact] = parseArray(root["facts"]).compactMap { item in
            guard let text = stringField(item, keys: ["text", "fact"]),
                  let quote = stringField(item, keys: ["quote", "evidence_quote"]) else {
                return nil
            }
            return MemoryExtractedFact(
                text: text,
                quote: quote,
                topic: stringField(item, keys: ["topic"]),
                speakerKey: stringField(item, keys: ["speaker_key", "speakerKey", "speaker"]),
                timestampSec: doubleField(item, keys: ["timestamp_sec", "timestampSec", "timestamp"]),
                confidence: doubleField(item, keys: ["confidence"])
            )
        }

        let openQuestions: [MemoryExtractedOpenQuestion] = parseArray(root["open_questions"] ?? root["openQuestions"]).compactMap { item in
            guard let text = stringField(item, keys: ["text", "question"]),
                  let quote = stringField(item, keys: ["quote", "evidence_quote"]) else {
                return nil
            }
            return MemoryExtractedOpenQuestion(
                text: text,
                quote: quote,
                topic: stringField(item, keys: ["topic"]),
                speakerKey: stringField(item, keys: ["speaker_key", "speakerKey", "speaker"]),
                timestampSec: doubleField(item, keys: ["timestamp_sec", "timestampSec", "timestamp"]),
                confidence: doubleField(item, keys: ["confidence"])
            )
        }

        let topics: [MemoryExtractedTopic] = parseTopicArray(root["topics"])
        let peopleMentions: [MemoryExtractedPersonMention] = parsePeopleArray(
            root["people_mentions"] ?? root["peopleMentions"]
        )

        return MemoryExtractionResponse(
            commitments: commitments,
            decisions: decisions,
            facts: facts,
            openQuestions: openQuestions,
            topics: topics,
            peopleMentions: peopleMentions
        )
    }

    static func stripMarkdownCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        guard lines.count >= 2 else { return trimmed }
        lines.removeFirst()
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseArray(_ raw: Any?) -> [[String: Any]] {
        guard let list = raw as? [Any] else { return [] }
        return list.compactMap { $0 as? [String: Any] }
    }

    private static func parseTopicArray(_ raw: Any?) -> [MemoryExtractedTopic] {
        guard let list = raw as? [Any] else { return [] }
        return list.compactMap { entry in
            if let str = entry as? String {
                let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : MemoryExtractedTopic(name: clean, quote: nil)
            }
            if let dict = entry as? [String: Any],
               let name = stringField(dict, keys: ["name", "topic", "label"]) {
                return MemoryExtractedTopic(name: name, quote: stringField(dict, keys: ["quote"]))
            }
            return nil
        }
    }

    private static func parsePeopleArray(_ raw: Any?) -> [MemoryExtractedPersonMention] {
        guard let list = raw as? [Any] else { return [] }
        return list.compactMap { entry in
            if let str = entry as? String {
                let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : MemoryExtractedPersonMention(name: clean)
            }
            if let dict = entry as? [String: Any],
               let name = stringField(dict, keys: ["name", "display_name", "displayName"]) {
                return MemoryExtractedPersonMention(
                    name: name,
                    email: stringField(dict, keys: ["email"]),
                    role: stringField(dict, keys: ["role"]),
                    quote: stringField(dict, keys: ["quote"])
                )
            }
            return nil
        }
    }

    private static func stringField(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return clean
                }
            }
        }
        return nil
    }

    private static func boolField(_ dict: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let b = dict[key] as? Bool {
                return b
            }
            if let n = dict[key] as? NSNumber {
                return n.boolValue
            }
        }
        return nil
    }

    private static func doubleField(_ dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let d = dict[key] as? Double {
                return d
            }
            if let n = dict[key] as? NSNumber {
                return n.doubleValue
            }
        }
        return nil
    }
}

// MARK: - Chunking with Exact UTF-8 Byte Windows

struct MemoryExtractionTextChunk: Sendable, Equatable {
    let chunkIndex: Int
    let windowByteRange: Range<Int>
    let text: String
}

enum MemoryExtractionChunker {
    static let appleDefaultMaxChunkChars = 3_000

    /// Splits `canonicalText` (clamped to `maxInputChars` on a valid UTF-8 boundary) into
    /// windows of at most `maxChunkChars` Unicode scalars, preferring segment boundaries first
    /// and sentence/newline/whitespace boundaries second, while preserving exact UTF-8 byte windows
    /// into the original `canonicalText`.
    static func chunk(
        canonicalText: String,
        segments: [MemoryExtractionSegment],
        maxChunkChars: Int,
        maxInputChars: Int
    ) -> [MemoryExtractionTextChunk] {
        let utf8 = Array(canonicalText.utf8)
        guard !utf8.isEmpty else { return [] }

        let inputLimitByte = clampedUTF8EndOffset(in: canonicalText, maxScalars: max(1, maxInputChars))
        guard inputLimitByte > 0 else { return [] }

        let effectiveMaxChars = max(200, maxChunkChars)

        // If the entire clamped document fits within `effectiveMaxChars`, return one window.
        let clampedPrefix = String(decoding: utf8[0..<inputLimitByte], as: UTF8.self)
        if clampedPrefix.unicodeScalars.count <= effectiveMaxChars {
            return [MemoryExtractionTextChunk(chunkIndex: 0, windowByteRange: 0..<inputLimitByte, text: clampedPrefix)]
        }

        // Collect segment-aligned candidate windows when segments cover the text cleanly.
        let validSegments = segments
            .filter { $0.byteStart >= 0 && $0.byteEnd > $0.byteStart && $0.byteStart < inputLimitByte }
            .sorted { $0.byteStart < $1.byteStart }

        var rawWindows: [Range<Int>] = []

        if !validSegments.isEmpty {
            var windowStart: Int?
            var windowEnd: Int = 0
            var windowScalarCount: Int = 0

            func flushWindow() {
                if let start = windowStart, start < windowEnd {
                    rawWindows.append(start..<windowEnd)
                }
                windowStart = nil
                windowEnd = 0
                windowScalarCount = 0
            }

            for seg in validSegments {
                let segStart = seg.byteStart
                let segEnd = min(seg.byteEnd, inputLimitByte)
                guard segStart < segEnd else { continue }
                let segSlice = String(decoding: utf8[segStart..<segEnd], as: UTF8.self)
                let segScalars = segSlice.unicodeScalars.count

                if segScalars > effectiveMaxChars {
                    flushWindow()
                    rawWindows.append(contentsOf: splitRangeBySentenceOrWhitespace(
                        utf8: utf8,
                        range: segStart..<segEnd,
                        maxScalars: effectiveMaxChars
                    ))
                    continue
                }

                if let currentStart = windowStart {
                    let gapSlice = segStart > windowEnd
                        ? String(decoding: utf8[windowEnd..<segStart], as: UTF8.self)
                        : ""
                    let proposedScalars = windowScalarCount + gapSlice.unicodeScalars.count + segScalars
                    if proposedScalars > effectiveMaxChars {
                        flushWindow()
                        windowStart = segStart
                        windowEnd = segEnd
                        windowScalarCount = segScalars
                    } else {
                        windowStart = currentStart
                        windowEnd = segEnd
                        windowScalarCount = proposedScalars
                    }
                } else {
                    windowStart = segStart
                    windowEnd = segEnd
                    windowScalarCount = segScalars
                }
            }
            flushWindow()
        } else {
            rawWindows = splitRangeBySentenceOrWhitespace(
                utf8: utf8,
                range: 0..<inputLimitByte,
                maxScalars: effectiveMaxChars
            )
        }

        return rawWindows.enumerated().compactMap { idx, range in
            guard range.lowerBound >= 0,
                  range.upperBound > range.lowerBound,
                  range.upperBound <= utf8.count,
                  let text = String(bytes: utf8[range.lowerBound..<range.upperBound], encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return MemoryExtractionTextChunk(chunkIndex: idx, windowByteRange: range, text: text)
        }
    }

    private static func clampedUTF8EndOffset(in string: String, maxScalars: Int) -> Int {
        var count = 0
        var utf8Offset = 0
        for scalar in string.unicodeScalars {
            if count >= maxScalars {
                break
            }
            utf8Offset += scalar.utf8.count
            count += 1
        }
        return utf8Offset
    }

    private static func splitRangeBySentenceOrWhitespace(
        utf8: [UInt8],
        range: Range<Int>,
        maxScalars: Int
    ) -> [Range<Int>] {
        guard range.lowerBound < range.upperBound,
              let slice = String(bytes: utf8[range.lowerBound..<range.upperBound], encoding: .utf8) else {
            return []
        }

        // Map each scalar index to its exact UTF-8 byte offset inside `utf8`.
        var scalarByteStarts: [Int] = []
        scalarByteStarts.reserveCapacity(slice.unicodeScalars.count + 1)
        var offset = range.lowerBound
        let scalars = Array(slice.unicodeScalars)
        for s in scalars {
            scalarByteStarts.append(offset)
            offset += s.utf8.count
        }
        scalarByteStarts.append(range.upperBound)

        var windows: [Range<Int>] = []
        var cursor = 0
        while cursor < scalars.count {
            while cursor < scalars.count && CharacterSet.whitespacesAndNewlines.contains(scalars[cursor]) {
                cursor += 1
            }
            guard cursor < scalars.count else { break }

            let idealEnd = min(cursor + maxScalars, scalars.count)
            var splitEnd = idealEnd

            if idealEnd < scalars.count {
                let halfPoint = cursor + max(1, (idealEnd - cursor) / 2)
                var sentenceBreak: Int?
                var lineBreak: Int?
                var spaceBreak: Int?

                var idx = idealEnd
                while idx > halfPoint {
                    let prev = scalars[idx - 1]
                    if sentenceBreak == nil && (prev == "." || prev == "?" || prev == "!" || prev == "。") {
                        sentenceBreak = idx
                    }
                    if lineBreak == nil && prev == "\n" {
                        lineBreak = idx
                    }
                    if spaceBreak == nil && CharacterSet.whitespacesAndNewlines.contains(prev) {
                        spaceBreak = idx
                    }
                    idx -= 1
                }
                splitEnd = sentenceBreak ?? lineBreak ?? spaceBreak ?? idealEnd
            }

            if splitEnd <= cursor {
                splitEnd = min(cursor + 1, scalars.count)
            }
            windows.append(scalarByteStarts[cursor]..<scalarByteStarts[splitEnd])
            cursor = splitEnd
        }
        return windows
    }
}

// MARK: - Strict Non-Redirecting HTTP Transport

protocol MemoryHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Default `URLSession`-backed transport for memory extraction.
/// Uses a strict redirect delegate returning `nil` from `willPerformHTTPRedirection`
/// and explicitly rejects any `3xx` redirect status so redirects are NEVER followed.
final class StrictMemoryURLSessionTransport: MemoryHTTPTransport, @unchecked Sendable {
    static let shared = StrictMemoryURLSessionTransport()

    private final class StrictNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = StrictNoRedirectDelegate()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let session: URLSession

    init(requestTimeout: TimeInterval = 45, resourceTimeout: TimeInterval = 90) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = URLSession(
            configuration: config,
            delegate: StrictNoRedirectDelegate.shared,
            delegateQueue: nil
        )
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let err as CancellationError {
            throw err
        } catch {
            throw MemoryExtractionError.networkError(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MemoryExtractionError.networkError("Non-HTTP response received.")
        }
        if (300..<400).contains(http.statusCode) {
            throw MemoryExtractionError.redirectRejected(statusCode: http.statusCode)
        }
        return (data, http)
    }
}

// MARK: - Extraction Prompt Builder

enum MemoryExtractionPromptBuilder {
    static let systemPrompt = """
    You are a precision structured memory extractor. Extract ONLY facts, commitments, decisions, open questions, topics, and people explicitly supported by verbatim quotes in the provided source text.
    Strict rules:
    1. Every commitment, decision, fact, and open_question MUST include an exact verbatim `quote` copied directly from the source text. Never paraphrase or invent quotes.
    2. Do NOT emit negated or cancelled actions as active commitments; if an action is explicitly negated/cancelled ("don't send", "decided not to", "cancel"), either omit it or set `"negated": true`.
    3. For dates: keep relative or ambiguous dates ("next week", "by end of month", "after launch") in `"due_text"` with `"due_at": null`. ONLY set `"due_at"` to `"YYYY-MM-DD"` when an unambiguous calendar date is stated.
    4. Never guess or fabricate an owner. Use `"self"` for first-person commitments by You, a participant's exact name/email if explicitly stated, or `"unknown"` when unclear.
    5. Return ONLY a valid JSON object matching this exact schema:
    {
      "commitments": [{"text": "...", "quote": "...", "owner": "self|name|email|unknown", "counterparty": null, "topic": null, "due_text": null, "due_at": null, "negated": false, "completed": false, "speaker_key": null, "timestamp_sec": null, "confidence": 0.9}],
      "decisions": [{"text": "...", "quote": "...", "topic": null, "speaker_key": null, "timestamp_sec": null, "confidence": 0.9}],
      "facts": [{"text": "...", "quote": "...", "topic": null, "speaker_key": null, "timestamp_sec": null, "confidence": 0.9}],
      "open_questions": [{"text": "...", "quote": "...", "topic": null, "speaker_key": null, "timestamp_sec": null, "confidence": 0.9}],
      "topics": [{"name": "...", "quote": "..."}],
      "people_mentions": [{"name": "...", "email": null, "role": "mention", "quote": "..."}]
    }
    """

    static func buildUserPrompt(
        request: MemoryExtractionRequest,
        chunkText: String,
        chunkIndex: Int,
        totalChunks: Int
    ) -> String {
        var parts: [String] = []
        parts.append("Source type: \(request.sourceType.rawValue)")
        if !request.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Title: \(request.title)")
        }
        if totalChunks > 1 {
            parts.append("Chunk: \(chunkIndex + 1) of \(totalChunks)")
        }
        if !request.participants.isEmpty {
            let pLines = request.participants.map { p -> String in
                var desc = p.displayName
                if let email = p.email { desc += " <\(email)>" }
                if let sk = p.speakerKey { desc += " [speaker_key: \(sk)]" }
                return "- \(desc)"
            }
            parts.append("Known participants:\n" + pLines.joined(separator: "\n"))
        }
        parts.append("Source text (quote verbatim from this text only):\n\(chunkText)")
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - MemoryExtractor Protocol & Outputs

enum MemoryChunkDispatchAuthorization: Sendable, Equatable {
    case allowed(MemoryExtractionBudgetReservation)
    case denied(MemoryExtractionError)
}

struct MemoryExtractorChunkResult: Sendable, Equatable {
    let windowByteRange: Range<Int>
    let response: MemoryExtractionResponse
    let reservation: MemoryExtractionBudgetReservation
    let actualInputTokens: Int?
    let actualOutputTokens: Int?
}

struct MemoryExtractorOutput: Sendable, Equatable {
    let engineKind: MemoryExtractionEngineKind
    let engineLabel: String
    let chunks: [MemoryExtractorChunkResult]
}

protocol MemoryExtractor: Sendable {
    var engineKind: MemoryExtractionEngineKind { get }
    var destinationEndpointURL: String? { get }

    func extract(
        request: MemoryExtractionRequest,
        authorizeChunkDispatch: @escaping @Sendable (
            _ chunkIndex: Int,
            _ destinationEndpointURL: String?,
            _ estimatedInputTokens: Int,
            _ estimatedOutputTokens: Int
        ) async -> MemoryChunkDispatchAuthorization
    ) async throws -> MemoryExtractorOutput
}

// MARK: - 1. AppleIntelligenceMemoryExtractor (On-Device, Chunked ~3k Chars)

struct AppleIntelligenceMemoryExtractor: MemoryExtractor, Sendable {
    typealias AvailabilityCheck = @Sendable () -> Bool
    typealias GenerateHandler = @Sendable (_ instructions: String, _ prompt: String) async throws -> String?

    let engineKind: MemoryExtractionEngineKind = .appleIntelligence
    var destinationEndpointURL: String? { nil }
    let maxChunkChars: Int
    private let availabilityCheck: AvailabilityCheck
    private let generateHandler: GenerateHandler

    init(
        maxChunkChars: Int = MemoryExtractionChunker.appleDefaultMaxChunkChars,
        isAvailable: @escaping AvailabilityCheck = { AppleFoundationModelProvider.isAvailable },
        generate: @escaping GenerateHandler = { instructions, prompt in
            await AppleFoundationModelProvider.generateText(instructions: instructions, prompt: prompt)
        }
    ) {
        self.maxChunkChars = max(500, maxChunkChars)
        self.availabilityCheck = isAvailable
        self.generateHandler = generate
    }

    var isAvailable: Bool {
        availabilityCheck()
    }

    func extract(
        request: MemoryExtractionRequest,
        authorizeChunkDispatch: @escaping @Sendable (Int, String?, Int, Int) async -> MemoryChunkDispatchAuthorization
    ) async throws -> MemoryExtractorOutput {
        guard availabilityCheck() else {
            throw MemoryExtractionError.unavailable("Apple Intelligence is unavailable on this Mac.")
        }

        let chunks = MemoryExtractionChunker.chunk(
            canonicalText: request.canonicalText,
            segments: request.segments,
            maxChunkChars: maxChunkChars,
            maxInputChars: request.maxInputChars
        )
        guard !chunks.isEmpty else {
            return MemoryExtractorOutput(
                engineKind: .appleIntelligence,
                engineLabel: "Apple Intelligence (On-device)",
                chunks: []
            )
        }

        var results: [MemoryExtractorChunkResult] = []
        results.reserveCapacity(chunks.count)

        for chunk in chunks {
            try Task.checkCancellation()
            let userPrompt = MemoryExtractionPromptBuilder.buildUserPrompt(
                request: request,
                chunkText: chunk.text,
                chunkIndex: chunk.chunkIndex,
                totalChunks: chunks.count
            )
            let estIn = MemoryExtractionBudgetTracker.estimateTokens(
                forText: MemoryExtractionPromptBuilder.systemPrompt + "\n" + userPrompt
            )
            let estOut = 600

            let reservation: MemoryExtractionBudgetReservation
            switch await authorizeChunkDispatch(chunk.chunkIndex, nil, estIn, estOut) {
            case .allowed(let res):
                reservation = res
            case .denied(let error):
                throw error
            }

            let raw = try await generateHandler(MemoryExtractionPromptBuilder.systemPrompt, userPrompt)
            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MemoryExtractionError.emptyResponse
            }
            let parsed = try MemoryExtractionJSONParser.parse(raw)
            let actualOut = MemoryExtractionBudgetTracker.estimateTokens(forText: raw)
            results.append(MemoryExtractorChunkResult(
                windowByteRange: chunk.windowByteRange,
                response: parsed,
                reservation: reservation,
                actualInputTokens: estIn,
                actualOutputTokens: actualOut
            ))
        }

        return MemoryExtractorOutput(
            engineKind: .appleIntelligence,
            engineLabel: "Apple Intelligence (On-device)",
            chunks: results
        )
    }
}

// MARK: - 2. LoopbackLocalAIMemoryExtractor (OpenAI-compatible /v1/chat/completions)

struct LoopbackLocalAIMemoryExtractor: MemoryExtractor, Sendable {
    let engineKind: MemoryExtractionEngineKind = .localAI
    let endpointURL: String
    let model: String
    let apiKey: String?
    let preset: LocalAIProviderPreset
    let hipaaMode: Bool
    let maxChunkChars: Int
    let transport: any MemoryHTTPTransport

    var destinationEndpointURL: String? {
        LocalAIMeetingRefiner.chatCompletionsURL(from: endpointURL)?.absoluteString ?? endpointURL
    }

    init(
        endpointURL: String,
        model: String,
        apiKey: String? = nil,
        preset: LocalAIProviderPreset = .ollama,
        hipaaMode: Bool = false,
        maxChunkChars: Int = 12_000,
        transport: any MemoryHTTPTransport = StrictMemoryURLSessionTransport.shared
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.apiKey = apiKey
        self.preset = preset
        self.hipaaMode = hipaaMode
        self.maxChunkChars = max(1_000, maxChunkChars)
        self.transport = transport
    }

    func extract(
        request: MemoryExtractionRequest,
        authorizeChunkDispatch: @escaping @Sendable (Int, String?, Int, Int) async -> MemoryChunkDispatchAuthorization
    ) async throws -> MemoryExtractorOutput {
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpointURL) else {
            throw MemoryExtractionError.invalidEndpoint("Local AI endpoint URL is not allowed: \(endpointURL)")
        }
        if hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(endpointURL) {
            throw MemoryExtractionError.hipaaBlocked("HIPAA mode blocks non-loopback Local AI endpoint: \(endpointURL)")
        }
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            throw MemoryExtractionError.missingModel(preset.displayName)
        }
        guard let url = LocalAIMeetingRefiner.chatCompletionsURL(from: endpointURL) else {
            throw MemoryExtractionError.invalidEndpoint("Could not construct chat completions URL for \(endpointURL)")
        }
        let actualDestination = url.absoluteString

        let chunks = MemoryExtractionChunker.chunk(
            canonicalText: request.canonicalText,
            segments: request.segments,
            maxChunkChars: maxChunkChars,
            maxInputChars: request.maxInputChars
        )
        guard !chunks.isEmpty else {
            return MemoryExtractorOutput(
                engineKind: .localAI,
                engineLabel: "\(preset.displayName) · \(cleanModel)",
                chunks: []
            )
        }

        var results: [MemoryExtractorChunkResult] = []
        results.reserveCapacity(chunks.count)

        for chunk in chunks {
            try Task.checkCancellation()
            let userPrompt = MemoryExtractionPromptBuilder.buildUserPrompt(
                request: request,
                chunkText: chunk.text,
                chunkIndex: chunk.chunkIndex,
                totalChunks: chunks.count
            )
            let estIn = MemoryExtractionBudgetTracker.estimateTokens(
                forText: MemoryExtractionPromptBuilder.systemPrompt + "\n" + userPrompt
            )
            let estOut = 1_200

            let reservation: MemoryExtractionBudgetReservation
            switch await authorizeChunkDispatch(chunk.chunkIndex, actualDestination, estIn, estOut) {
            case .allowed(let res):
                reservation = res
            case .denied(let error):
                throw error
            }

            let completion = try await Self.callOpenAICompatible(
                url: url,
                model: cleanModel,
                apiKey: apiKey,
                systemPrompt: MemoryExtractionPromptBuilder.systemPrompt,
                userPrompt: userPrompt,
                maxTokens: estOut,
                transport: transport
            )
            let parsed = try MemoryExtractionJSONParser.parse(completion.content)
            results.append(MemoryExtractorChunkResult(
                windowByteRange: chunk.windowByteRange,
                response: parsed,
                reservation: reservation,
                actualInputTokens: completion.inputTokens ?? estIn,
                actualOutputTokens: completion.outputTokens ?? MemoryExtractionBudgetTracker.estimateTokens(forText: completion.content)
            ))
        }

        return MemoryExtractorOutput(
            engineKind: .localAI,
            engineLabel: "\(preset.displayName) · \(cleanModel)",
            chunks: results
        )
    }

    struct OpenAICompletionReply: Sendable {
        let content: String
        let inputTokens: Int?
        let outputTokens: Int?
    }

    static func callOpenAICompatible(
        url: URL,
        model: String,
        apiKey: String?,
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int,
        transport: any MemoryHTTPTransport
    ) async throws -> OpenAICompletionReply {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cleanKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanKey.isEmpty {
            req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }

        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.0,
            "max_tokens": max(64, maxTokens),
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await transport.send(req)
        let status = response.statusCode
        if (300..<400).contains(status) {
            throw MemoryExtractionError.redirectRejected(statusCode: status)
        }
        guard (200..<300).contains(status) else {
            throw MemoryExtractionError.httpError(
                statusCode: status,
                message: AIEngineService.safeHTTPStatusMessage(status: status)
            )
        }

        struct ChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            struct Usage: Decodable {
                let prompt_tokens: Int?
                let completion_tokens: Int?
            }
            let choices: [Choice]?
            let usage: Usage?
        }

        guard let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data),
              let content = decoded.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !content.isEmpty else {
            throw MemoryExtractionError.emptyResponse
        }
        return OpenAICompletionReply(
            content: content,
            inputTokens: decoded.usage?.prompt_tokens,
            outputTokens: decoded.usage?.completion_tokens
        )
    }
}

// MARK: - 3. BYOKMemoryExtractor (Anthropic / OpenAI-compatible, Blocked under HIPAA & Offline)

struct BYOKMemoryExtractor: MemoryExtractor, Sendable {
    let engineKind: MemoryExtractionEngineKind = .byok
    let provider: AIBYOKProvider
    let apiKey: String
    let model: String
    let customBaseURL: String
    let hipaaMode: Bool
    let aiProcessingMode: AIProcessingMode
    let maxChunkChars: Int
    let transport: any MemoryHTTPTransport

    var destinationEndpointURL: String? {
        let endpointString = provider.resolvedEndpointURL(customBaseURL: customBaseURL)
        if provider == .anthropic {
            return endpointString
        }
        return LocalAIMeetingRefiner.chatCompletionsURL(from: endpointString)?.absoluteString ?? endpointString
    }

    init(
        provider: AIBYOKProvider,
        apiKey: String,
        model: String,
        customBaseURL: String = "",
        hipaaMode: Bool = false,
        aiProcessingMode: AIProcessingMode = .auto,
        maxChunkChars: Int = 18_000,
        transport: any MemoryHTTPTransport = StrictMemoryURLSessionTransport.shared
    ) {
        self.provider = provider
        self.apiKey = apiKey
        self.model = model
        self.customBaseURL = customBaseURL
        self.hipaaMode = hipaaMode
        self.aiProcessingMode = aiProcessingMode
        self.maxChunkChars = max(1_000, maxChunkChars)
        self.transport = transport
    }

    func extract(
        request: MemoryExtractionRequest,
        authorizeChunkDispatch: @escaping @Sendable (Int, String?, Int, Int) async -> MemoryChunkDispatchAuthorization
    ) async throws -> MemoryExtractorOutput {
        guard !hipaaMode else {
            throw MemoryExtractionError.hipaaBlocked("HIPAA mode strictly blocks remote BYOK extraction.")
        }
        guard aiProcessingMode != .offline else {
            throw MemoryExtractionError.policyDenied("Offline mode blocks BYOK extraction.")
        }
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw MemoryExtractionError.missingAPIKey(provider.displayName)
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? provider.defaultModel : trimmedModel
        guard !effectiveModel.isEmpty else {
            throw MemoryExtractionError.missingModel(provider.displayName)
        }

        let endpointString = provider.resolvedEndpointURL(customBaseURL: customBaseURL)
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpointString) else {
            throw MemoryExtractionError.invalidEndpoint("BYOK endpoint URL is not allowed.")
        }
        let dispatchURL: URL
        if provider == .anthropic {
            guard let url = URL(string: endpointString) else {
                throw MemoryExtractionError.invalidEndpoint("Invalid Anthropic URL.")
            }
            dispatchURL = url
        } else {
            guard let url = LocalAIMeetingRefiner.chatCompletionsURL(from: endpointString) else {
                throw MemoryExtractionError.invalidEndpoint("Invalid BYOK chat completions URL.")
            }
            dispatchURL = url
        }
        let actualDestination = dispatchURL.absoluteString

        let chunks = MemoryExtractionChunker.chunk(
            canonicalText: request.canonicalText,
            segments: request.segments,
            maxChunkChars: maxChunkChars,
            maxInputChars: request.maxInputChars
        )
        guard !chunks.isEmpty else {
            return MemoryExtractorOutput(
                engineKind: .byok,
                engineLabel: "\(provider.displayName) · \(effectiveModel)",
                chunks: []
            )
        }

        var results: [MemoryExtractorChunkResult] = []
        results.reserveCapacity(chunks.count)

        for chunk in chunks {
            try Task.checkCancellation()
            let userPrompt = MemoryExtractionPromptBuilder.buildUserPrompt(
                request: request,
                chunkText: chunk.text,
                chunkIndex: chunk.chunkIndex,
                totalChunks: chunks.count
            )
            let estIn = MemoryExtractionBudgetTracker.estimateTokens(
                forText: MemoryExtractionPromptBuilder.systemPrompt + "\n" + userPrompt
            )
            let estOut = 1_400

            let reservation: MemoryExtractionBudgetReservation
            switch await authorizeChunkDispatch(chunk.chunkIndex, actualDestination, estIn, estOut) {
            case .allowed(let res):
                reservation = res
            case .denied(let error):
                throw error
            }

            let reply: LoopbackLocalAIMemoryExtractor.OpenAICompletionReply
            if provider == .anthropic {
                reply = try await callAnthropic(
                    url: dispatchURL,
                    apiKey: cleanKey,
                    model: effectiveModel,
                    systemPrompt: MemoryExtractionPromptBuilder.systemPrompt,
                    userPrompt: userPrompt,
                    maxTokens: estOut
                )
            } else {
                reply = try await LoopbackLocalAIMemoryExtractor.callOpenAICompatible(
                    url: dispatchURL,
                    model: effectiveModel,
                    apiKey: cleanKey,
                    systemPrompt: MemoryExtractionPromptBuilder.systemPrompt,
                    userPrompt: userPrompt,
                    maxTokens: estOut,
                    transport: transport
                )
            }

            let parsed = try MemoryExtractionJSONParser.parse(reply.content)
            results.append(MemoryExtractorChunkResult(
                windowByteRange: chunk.windowByteRange,
                response: parsed,
                reservation: reservation,
                actualInputTokens: reply.inputTokens ?? estIn,
                actualOutputTokens: reply.outputTokens ?? MemoryExtractionBudgetTracker.estimateTokens(forText: reply.content)
            ))
        }

        return MemoryExtractorOutput(
            engineKind: .byok,
            engineLabel: "\(provider.displayName) · \(effectiveModel)",
            chunks: results
        )
    }

    private func callAnthropic(
        url: URL,
        apiKey: String,
        model: String,
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int
    ) async throws -> LoopbackLocalAIMemoryExtractor.OpenAICompletionReply {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 45
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": max(64, maxTokens),
            "system": systemPrompt,
            "messages": [
                ["role": "user", "content": userPrompt],
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await transport.send(req)
        let status = response.statusCode
        if (300..<400).contains(status) {
            throw MemoryExtractionError.redirectRejected(statusCode: status)
        }
        guard (200..<300).contains(status) else {
            throw MemoryExtractionError.httpError(
                statusCode: status,
                message: AIEngineService.safeHTTPStatusMessage(status: status)
            )
        }

        struct AnthropicResponse: Decodable {
            struct Block: Decodable {
                let type: String?
                let text: String?
            }
            struct Usage: Decodable {
                let input_tokens: Int?
                let output_tokens: Int?
            }
            let content: [Block]?
            let usage: Usage?
        }

        guard let decoded = try? JSONDecoder().decode(AnthropicResponse.self, from: data) else {
            throw MemoryExtractionError.emptyResponse
        }
        let text = (decoded.content ?? [])
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw MemoryExtractionError.emptyResponse
        }
        return LoopbackLocalAIMemoryExtractor.OpenAICompletionReply(
            content: text,
            inputTokens: decoded.usage?.input_tokens,
            outputTokens: decoded.usage?.output_tokens
        )
    }
}
