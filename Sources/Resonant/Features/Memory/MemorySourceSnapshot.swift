import CryptoKit
import Foundation

/// Allowlisted, `Sendable` canonical snapshots for Unified Memory indexing and
/// citation verification. Explicitly excludes active captures (`activeJSONLPath != nil`)
/// and sensitive ambient/dictation screen-scrape fields (`selectedText`,
/// `focusedFieldContent`, `visibleTextSnippets`, `browserURL`, `windowTitle`).
enum MemorySourceSnapshot: Sendable, Equatable {
    case meeting(MeetingSnapshot)
    case dictation(DictationSnapshot)
    case memo(MemoSnapshot)

    struct MeetingSnapshot: Sendable, Equatable {
        let id: UUID
        let displayTitle: String
        let startedAt: Date
        let endedAt: Date?
        let detectedApp: String?
        let organizerName: String?
        let attendeeNames: [String]
        let attendeeEmails: [String]
        let speakerAliases: [String: String]
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [MeetingActionItem]
        let activeTranscriptKind: String
        let activeTranscriptContent: String?
        let sourceUpdatedAt: Date

        /// Canonical joined action-item text so every action item has an exact UTF-8 byte span.
        var canonicalActionItemsText: String {
            actionItems.map(\.text).joined(separator: "\n")
        }

        func canonicalText(for fieldVariant: String) -> String? {
            switch fieldVariant {
            case MemoryFieldVariant.title:
                return displayTitle.isEmpty ? nil : displayTitle
            case MemoryFieldVariant.transcript:
                return activeTranscriptContent
            case MemoryFieldVariant.userNotes:
                return userNotes
            case MemoryFieldVariant.postMeetingNotes:
                return postMeetingNotes
            case MemoryFieldVariant.actionItem:
                return actionItems.isEmpty ? nil : canonicalActionItemsText
            default:
                return nil
            }
        }
    }

    struct DictationSnapshot: Sendable, Equatable {
        let id: UUID
        let text: String
        let appName: String
        let bundleId: String
        let slackRecipient: String?
        let date: Date

        func canonicalText(for fieldVariant: String) -> String? {
            switch fieldVariant {
            case MemoryFieldVariant.dictationText:
                return text
            default:
                return nil
            }
        }
    }

    struct MemoSnapshot: Sendable, Equatable {
        let id: UUID
        let title: String
        let text: String
        let distilledText: String?
        let date: Date

        func canonicalText(for fieldVariant: String) -> String? {
            switch fieldVariant {
            case MemoryFieldVariant.title:
                return title.isEmpty ? nil : title
            case MemoryFieldVariant.memoText:
                return text
            case MemoryFieldVariant.memoDistilled:
                return distilledText
            default:
                return nil
            }
        }
    }

    var sourceType: MemorySourceType {
        switch self {
        case .meeting: return .meeting
        case .dictation: return .dictation
        case .memo: return .memo
        }
    }

    var sourceID: String {
        switch self {
        case .meeting(let m): return m.id.uuidString.lowercased()
        case .dictation(let d): return d.id.uuidString.lowercased()
        case .memo(let m): return m.id.uuidString.lowercased()
        }
    }

    func canonicalText(for fieldVariant: String) -> String? {
        switch self {
        case .meeting(let m): return m.canonicalText(for: fieldVariant)
        case .dictation(let d): return d.canonicalText(for: fieldVariant)
        case .memo(let m): return m.canonicalText(for: fieldVariant)
        }
    }

    func revisionHash() -> String {
        switch self {
        case .meeting(let m): return MemorySourceSnapshotBuilder.revisionHash(for: m)
        case .dictation(let d): return MemorySourceSnapshotBuilder.revisionHash(for: d)
        case .memo(let m): return MemorySourceSnapshotBuilder.revisionHash(for: m)
        }
    }

    func buildIndexedPayload() -> MemoryIndexedSourcePayload {
        MemorySourceSnapshotBuilder.buildPayload(from: self)
    }
}

enum MemorySourceSnapshotBuilder {

    static let maxChunkBytes = 1000
    static let ambiguousSpeakerNameKeyOrigin = "ambiguous_speaker_name"

    // MARK: - SwiftData Model Extraction (Allowlisted Only)

    /// Returns `nil` for active (unfinalized) meetings (`activeJSONLPath != nil`).
    static func snapshot(
        from meeting: MeetingEntry,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default
    ) -> MemorySourceSnapshot.MeetingSnapshot? {
        // Strictly exclude active captures.
        if let activePath = meeting.activeJSONLPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !activePath.isEmpty {
            return nil
        }

        let transcript = loadActiveTranscript(
            refinedPath: meeting.refinedTranscriptPath,
            originalPath: meeting.originalTranscriptPath,
            markdownPath: meeting.markdownPath,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        )

        let updatedAt = meeting.refinedTranscriptUpdatedAt ?? meeting.endedAt ?? meeting.startedAt
        return MemorySourceSnapshot.MeetingSnapshot(
            id: meeting.id,
            displayTitle: meeting.displayTitle,
            startedAt: meeting.startedAt,
            endedAt: meeting.endedAt,
            detectedApp: meeting.detectedApp,
            organizerName: meeting.organizerName,
            attendeeNames: meeting.attendeeNames,
            attendeeEmails: meeting.attendeeEmails,
            speakerAliases: meeting.speakerAliases,
            userNotes: meeting.userNotes,
            postMeetingNotes: meeting.postMeetingNotes,
            actionItems: meeting.actionItems,
            activeTranscriptKind: transcript.kind,
            activeTranscriptContent: transcript.content,
            sourceUpdatedAt: updatedAt
        )
    }

    /// Extracts ONLY canonical text + safe metadata (`appName`, `bundleId`, `slackRecipient`, `date`).
    /// Explicitly excludes `selectedText`, `focusedFieldContent`, `visibleTextSnippets`,
    /// `browserURL`, and `windowTitle`.
    static func snapshot(from dictation: DictationEntry) -> MemorySourceSnapshot.DictationSnapshot {
        MemorySourceSnapshot.DictationSnapshot(
            id: dictation.id,
            text: dictation.text,
            appName: dictation.appName,
            bundleId: dictation.bundleId,
            slackRecipient: dictation.slackRecipient,
            date: dictation.date
        )
    }

    static func snapshot(from memo: MemoEntry) -> MemorySourceSnapshot.MemoSnapshot {
        MemorySourceSnapshot.MemoSnapshot(
            id: memo.id,
            title: memo.title,
            text: memo.text,
            distilledText: memo.distilledText,
            date: memo.date
        )
    }

    // MARK: - Active Transcript Loading

    static func resolveActiveTranscriptFile(
        refinedPath: String?,
        originalPath: String?,
        markdownPath: String?,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default
    ) -> (kind: String, url: URL)? {
        activeTranscriptCandidates(
            refinedPath: refinedPath,
            originalPath: originalPath,
            markdownPath: markdownPath,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        ).first
    }

    static func loadActiveTranscript(
        refinedPath: String?,
        originalPath: String?,
        markdownPath: String?,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default
    ) -> (kind: String, content: String?) {
        for (kind, url) in activeTranscriptCandidates(
            refinedPath: refinedPath,
            originalPath: originalPath,
            markdownPath: markdownPath,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        ) {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                continue
            }
            return (kind, content)
        }
        return ("none", nil)
    }

    private static func activeTranscriptCandidates(
        refinedPath: String?,
        originalPath: String?,
        markdownPath: String?,
        appSupportRoot: URL,
        fileManager: FileManager
    ) -> [(kind: String, url: URL)] {
        let candidates: [(kind: String, rawPath: String?)] = [
            ("refined", refinedPath),
            ("original", originalPath),
            ("markdown", markdownPath),
        ]
        return candidates.compactMap { kind, rawPath in
            guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            let url = resolvePath(trimmed, root: appSupportRoot)
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            return (kind, url)
        }
    }

    private static func resolvePath(_ path: String, root: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return root.appendingPathComponent(path)
    }

    // MARK: - Deterministic Canonical Revision Hashing

    static func meetingMetadataHash(for meeting: MeetingEntry, activeTranscriptKind: String) -> String {
        var hasher = SHA256()
        hashMeetingMetadata(
            into: &hasher,
            id: meeting.id,
            displayTitle: meeting.displayTitle,
            startedAt: meeting.startedAt,
            organizerName: meeting.organizerName,
            attendeeNames: meeting.attendeeNames,
            attendeeEmails: meeting.attendeeEmails,
            speakerAliases: meeting.speakerAliases,
            userNotes: meeting.userNotes,
            postMeetingNotes: meeting.postMeetingNotes,
            actionItems: meeting.actionItems,
            activeTranscriptKind: activeTranscriptKind
        )
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func revisionHash(for meeting: MemorySourceSnapshot.MeetingSnapshot) -> String {
        var hasher = SHA256()
        hashMeetingMetadata(
            into: &hasher,
            id: meeting.id,
            displayTitle: meeting.displayTitle,
            startedAt: meeting.startedAt,
            organizerName: meeting.organizerName,
            attendeeNames: meeting.attendeeNames,
            attendeeEmails: meeting.attendeeEmails,
            speakerAliases: meeting.speakerAliases,
            userNotes: meeting.userNotes,
            postMeetingNotes: meeting.postMeetingNotes,
            actionItems: meeting.actionItems,
            activeTranscriptKind: meeting.activeTranscriptKind
        )
        feedHashField(&hasher, "transcript_bytes", meeting.activeTranscriptContent ?? "")
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func feedHashField(_ hasher: inout SHA256, _ tag: String, _ value: String) {
        hasher.update(data: Data("\(tag):\(value.utf8.count):".utf8))
        hasher.update(data: Data(value.utf8))
        hasher.update(data: Data("\n".utf8))
    }

    private static func hashMeetingMetadata(
        into hasher: inout SHA256,
        id: UUID,
        displayTitle: String,
        startedAt: Date,
        organizerName: String?,
        attendeeNames: [String],
        attendeeEmails: [String],
        speakerAliases: [String: String],
        userNotes: String?,
        postMeetingNotes: String?,
        actionItems: [MeetingActionItem],
        activeTranscriptKind: String
    ) {
        feedHashField(&hasher, "type", "meeting")
        feedHashField(&hasher, "id", id.uuidString.lowercased())
        feedHashField(&hasher, "title", displayTitle)
        feedHashField(&hasher, "started_at", String(format: "%.3f", startedAt.timeIntervalSince1970))
        feedHashField(&hasher, "organizer", organizerName ?? "")
        feedHashField(&hasher, "attendee_names", attendeeNames.joined(separator: "\u{1F}"))
        feedHashField(&hasher, "attendee_emails", attendeeEmails.joined(separator: "\u{1F}"))

        let sortedAliases = speakerAliases.keys.sorted().map { "\($0)=\(speakerAliases[$0] ?? "")" }
        feedHashField(&hasher, "speaker_aliases", sortedAliases.joined(separator: "\u{1F}"))
        feedHashField(&hasher, "user_notes", userNotes ?? "")
        feedHashField(&hasher, "post_meeting_notes", postMeetingNotes ?? "")

        let actionItemsCanonical = actionItems.map { item -> String in
            let ts = item.sourceTimestamp.map { String(format: "%.3f", $0) } ?? ""
            return [
                item.id.uuidString.lowercased(),
                item.text,
                item.owner ?? "",
                item.dueDate ?? "",
                item.isCompleted ? "1" : "0",
                ts,
            ].joined(separator: "\u{1E}")
        }.joined(separator: "\u{1F}")
        feedHashField(&hasher, "action_items", actionItemsCanonical)
        feedHashField(&hasher, "transcript_kind", activeTranscriptKind)
    }

    static func revisionHash(for dictation: MemorySourceSnapshot.DictationSnapshot) -> String {
        var hasher = SHA256()
        func feed(_ tag: String, _ value: String) {
            hasher.update(data: Data("\(tag):\(value.utf8.count):".utf8))
            hasher.update(data: Data(value.utf8))
            hasher.update(data: Data("\n".utf8))
        }

        feed("type", "dictation")
        feed("id", dictation.id.uuidString.lowercased())
        feed("text", dictation.text)
        feed("app_name", dictation.appName)
        feed("bundle_id", dictation.bundleId)
        feed("slack_recipient", dictation.slackRecipient ?? "")
        feed("date", String(format: "%.3f", dictation.date.timeIntervalSince1970))

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func revisionHash(for memo: MemorySourceSnapshot.MemoSnapshot) -> String {
        var hasher = SHA256()
        func feed(_ tag: String, _ value: String) {
            hasher.update(data: Data("\(tag):\(value.utf8.count):".utf8))
            hasher.update(data: Data(value.utf8))
            hasher.update(data: Data("\n".utf8))
        }

        feed("type", "memo")
        feed("id", memo.id.uuidString.lowercased())
        feed("title", memo.title)
        feed("text", memo.text)
        feed("distilled_text", memo.distilledText ?? "")
        feed("date", String(format: "%.3f", memo.date.timeIntervalSince1970))

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Indexed Payload Projection

    static func buildPayload(from snapshot: MemorySourceSnapshot) -> MemoryIndexedSourcePayload {
        switch snapshot {
        case .meeting(let meeting):
            return buildMeetingPayload(meeting)
        case .dictation(let dictation):
            return buildDictationPayload(dictation)
        case .memo(let memo):
            return buildMemoPayload(memo)
        }
    }

    private static func buildMeetingPayload(_ meeting: MemorySourceSnapshot.MeetingSnapshot) -> MemoryIndexedSourcePayload {
        let revHash = revisionHash(for: meeting)
        var chunks: [MemoryIndexedChunk] = []
        var mentions: [MemorySourceMention] = []
        var claims: [MemoryClaimObservation] = []

        // 1. Title chunk
        let titleTrimmed = meeting.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !titleTrimmed.isEmpty {
            chunks.append(MemoryIndexedChunk(
                fieldVariant: MemoryFieldVariant.title,
                chunkIndex: 0,
                byteStart: 0,
                byteEnd: meeting.displayTitle.utf8.count,
                speakerKey: nil,
                speakerLabel: nil,
                timestampSec: nil,
                text: meeting.displayTitle
            ))
        }

        // 2. Transcript chunks with exact UTF-8 byte spans + speaker mentions
        // Detect any display label mapped from >= 2 distinct speaker keys in `speakerAliases`
        // so marker-less legacy transcripts (where reverse lookup drops duplicate aliases and
        // collapses turns to `named:<label>`) preserve homonym ambiguity explicitly.
        var speakerKeysByNormalizedAlias: [String: Set<String>] = [:]
        for (rawKey, rawLabel) in meeting.speakerAliases {
            let normKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normLabel = MemoryIdentityResolver.normalizeName(rawLabel)
            guard !normKey.isEmpty, !normLabel.isEmpty else { continue }
            speakerKeysByNormalizedAlias[normLabel, default: []].insert(normKey)
        }
        let duplicateAliasLabels = Set(
            speakerKeysByNormalizedAlias.compactMap { label, keys in
                keys.count >= 2 ? label : nil
            }
        )

        var seenSpeakerMentions = Set<String>()
        if let transcriptContent = meeting.activeTranscriptContent, !transcriptContent.isEmpty {
            let utterances = parseTranscriptUtterancesWithByteSpans(
                content: transcriptContent,
                speakerAliases: meeting.speakerAliases
            )
            var chunkIndex = 0
            for utt in utterances {
                let subSpans = splitUTF8Spans(
                    in: transcriptContent,
                    range: utt.byteStart..<utt.byteEnd,
                    maxBytes: maxChunkBytes
                )
                for span in subSpans {
                    chunks.append(MemoryIndexedChunk(
                        fieldVariant: MemoryFieldVariant.transcript,
                        chunkIndex: chunkIndex,
                        byteStart: span.byteStart,
                        byteEnd: span.byteEnd,
                        speakerKey: utt.speakerKey,
                        speakerLabel: utt.speakerLabel,
                        timestampSec: utt.timestampSec,
                        text: span.text
                    ))
                    chunkIndex += 1
                }

                if utt.speakerKey != "transcript", seenSpeakerMentions.insert(utt.speakerKey).inserted {
                    let normSpeakerLabel = MemoryIdentityResolver.normalizeName(utt.speakerLabel)
                    let keyOrigin: String
                    if utt.speakerKey == "you" {
                        keyOrigin = MemoryKeyOrigin.selfOrigin
                    } else if duplicateAliasLabels.contains(normSpeakerLabel) {
                        keyOrigin = Self.ambiguousSpeakerNameKeyOrigin
                    } else if meeting.speakerAliases[utt.speakerKey] != nil {
                        keyOrigin = MemoryKeyOrigin.extractedName
                    } else {
                        keyOrigin = "speaker_key"
                    }
                    mentions.append(MemorySourceMention(
                        entityKind: MemoryEntityKind.person.rawValue,
                        rawKey: utt.speakerKey,
                        keyOrigin: keyOrigin,
                        displayName: utt.speakerLabel,
                        email: nil,
                        domain: nil,
                        role: "speaker",
                        byteStart: utt.byteStart,
                        byteEnd: utt.byteEnd,
                        timestampSec: utt.timestampSec
                    ))
                }
            }
        }

        // 3. User notes & post-meeting notes
        if let userNotes = meeting.userNotes, !userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spans = splitUTF8Spans(in: userNotes, range: 0..<userNotes.utf8.count, maxBytes: maxChunkBytes)
            for (idx, span) in spans.enumerated() {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.userNotes,
                    chunkIndex: idx,
                    byteStart: span.byteStart,
                    byteEnd: span.byteEnd,
                    speakerKey: nil,
                    speakerLabel: nil,
                    timestampSec: nil,
                    text: span.text
                ))
            }
        }
        if let postNotes = meeting.postMeetingNotes, !postNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spans = splitUTF8Spans(in: postNotes, range: 0..<postNotes.utf8.count, maxBytes: maxChunkBytes)
            for (idx, span) in spans.enumerated() {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.postMeetingNotes,
                    chunkIndex: idx,
                    byteStart: span.byteStart,
                    byteEnd: span.byteEnd,
                    speakerKey: nil,
                    speakerLabel: nil,
                    timestampSec: nil,
                    text: span.text
                ))
            }
        }

        // 4. Deterministic attendee / organizer / domain mentions
        let pairedAttendees = MeetingPerson.pair(
            names: meeting.attendeeNames,
            emails: meeting.attendeeEmails
        )
        var seenAttendeeKeys = Set<String>()
        var seenDomains = Set<String>()
        var emailByLowerName: [String: String] = [:]

        for person in pairedAttendees {
            if let email = person.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !email.isEmpty {
                let rawKey = "email:\(email)"
                if seenAttendeeKeys.insert(rawKey).inserted {
                    mentions.append(MemorySourceMention(
                        entityKind: "person",
                        rawKey: rawKey,
                        keyOrigin: "email",
                        displayName: person.displayName,
                        email: email,
                        domain: person.domain,
                        role: "attendee",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
                if let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !name.isEmpty {
                    emailByLowerName[name] = email
                }
                if let domain = person.domain, seenDomains.insert(domain).inserted {
                    mentions.append(MemorySourceMention(
                        entityKind: "domain",
                        rawKey: "domain:\(domain)",
                        keyOrigin: "domain",
                        displayName: domain,
                        email: nil,
                        domain: domain,
                        role: "attendee",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
            } else if let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty {
                let rawKey = "name:\(name.lowercased())"
                if seenAttendeeKeys.insert(rawKey).inserted {
                    mentions.append(MemorySourceMention(
                        entityKind: "person",
                        rawKey: rawKey,
                        keyOrigin: "calendar_name",
                        displayName: name,
                        email: nil,
                        domain: nil,
                        role: "attendee",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
            }
        }

        if let organizer = meeting.organizerName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !organizer.isEmpty {
            let lowerOrg = organizer.lowercased()
            if lowerOrg.contains("@") {
                let rawKey = "email:\(lowerOrg)"
                if seenAttendeeKeys.insert(rawKey).inserted {
                    let domain = lowerOrg.split(separator: "@").last.map(String.init)
                    mentions.append(MemorySourceMention(
                        entityKind: "person",
                        rawKey: rawKey,
                        keyOrigin: "email",
                        displayName: organizer,
                        email: lowerOrg,
                        domain: domain,
                        role: "attendee",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                    if let domain, !domain.isEmpty, seenDomains.insert(domain).inserted {
                        mentions.append(MemorySourceMention(
                            entityKind: "domain",
                            rawKey: "domain:\(domain)",
                            keyOrigin: "domain",
                            displayName: domain,
                            email: nil,
                            domain: domain,
                            role: "attendee",
                            byteStart: nil,
                            byteEnd: nil,
                            timestampSec: nil
                        ))
                    }
                }
            } else if emailByLowerName[lowerOrg] == nil {
                let rawKey = "name:\(lowerOrg)"
                if seenAttendeeKeys.insert(rawKey).inserted {
                    mentions.append(MemorySourceMention(
                        entityKind: "person",
                        rawKey: rawKey,
                        keyOrigin: "calendar_name",
                        displayName: organizer,
                        email: nil,
                        domain: nil,
                        role: "attendee",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
            }
        }

        // 4b. Deterministic topic extraction from title and explicit #hashtags in notes
        let extractedTopics = extractDeterministicTopics(
            title: meeting.displayTitle,
            texts: [meeting.displayTitle, meeting.userNotes ?? "", meeting.postMeetingNotes ?? ""]
        )
        for topic in extractedTopics {
            mentions.append(MemorySourceMention(
                entityKind: MemoryEntityKind.topic.rawValue,
                rawKey: topic.rawKey,
                keyOrigin: MemoryKeyOrigin.topicLabel,
                displayName: topic.displayName,
                email: nil,
                domain: nil,
                role: "topic",
                byteStart: nil,
                byteEnd: nil,
                timestampSec: nil
            ))
        }
        let primaryTopicRawKey = extractedTopics.first?.rawKey

        // 5. Action items -> chunks + deterministic claim_observations
        let observedAt = meeting.endedAt ?? meeting.startedAt
        var actionByteOffset = 0
        for (idx, item) in meeting.actionItems.enumerated() {
            let itemByteLen = item.text.utf8.count
            let byteStart = actionByteOffset
            let byteEnd = actionByteOffset + itemByteLen
            actionByteOffset = byteEnd + 1 // "\n" separator in canonicalActionItemsText

            if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.actionItem,
                    chunkIndex: idx,
                    byteStart: byteStart,
                    byteEnd: byteEnd,
                    speakerKey: nil,
                    speakerLabel: item.owner,
                    timestampSec: item.sourceTimestamp,
                    text: item.text
                ))

                let resolvedOwner = resolveActionItemOwner(
                    rawOwner: item.owner,
                    emailByLowerName: emailByLowerName
                )
                if resolvedOwner.ownerRawKey.hasPrefix("email:") {
                    let emailAddr = String(resolvedOwner.ownerRawKey.dropFirst("email:".count))
                    if let domain = emailAddr.split(separator: "@").last.map(String.init),
                       !domain.isEmpty,
                       seenDomains.insert(domain).inserted {
                        mentions.append(MemorySourceMention(
                            entityKind: MemoryEntityKind.domain.rawValue,
                            rawKey: "domain:\(domain)",
                            keyOrigin: MemoryKeyOrigin.domain,
                            displayName: domain,
                            email: nil,
                            domain: domain,
                            role: "action_owner",
                            byteStart: nil,
                            byteEnd: nil,
                            timestampSec: nil
                        ))
                    }
                }
                let dueAt = parseDueDate(item.dueDate, referenceDate: meeting.startedAt)
                let stableID = "meeting:\(meeting.id.uuidString.lowercased()):action:\(item.id.uuidString.lowercased())"

                claims.append(MemoryClaimObservation(
                    stableItemID: stableID,
                    kind: "commitment",
                    origin: "meeting_action_item",
                    text: item.text,
                    ownerRawKey: resolvedOwner.ownerRawKey,
                    ownerRole: resolvedOwner.ownerRole.rawValue,
                    counterpartyRawKey: nil,
                    topicRawKey: primaryTopicRawKey,
                    dueText: item.dueDate?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyMemoryString,
                    dueAt: dueAt,
                    explicitCompleted: item.isCompleted,
                    fieldVariant: MemoryFieldVariant.actionItem,
                    byteStart: byteStart,
                    byteEnd: byteEnd,
                    speakerKey: nil,
                    timestampSec: item.sourceTimestamp,
                    quote: item.text,
                    confidence: 1.0,
                    observedAt: observedAt
                ))
            }
        }

        return MemoryIndexedSourcePayload(
            sourceType: .meeting,
            sourceID: meeting.id.uuidString.lowercased(),
            revisionHash: revHash,
            sourceUpdatedAt: meeting.sourceUpdatedAt,
            startedAt: meeting.startedAt,
            endedAt: meeting.endedAt,
            title: meeting.displayTitle,
            appName: meeting.detectedApp,
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: chunks,
            mentions: mentions,
            claims: claims
        )
    }

    private static func buildDictationPayload(_ dictation: MemorySourceSnapshot.DictationSnapshot) -> MemoryIndexedSourcePayload {
        let revHash = revisionHash(for: dictation)
        var chunks: [MemoryIndexedChunk] = []
        var mentions: [MemorySourceMention] = []

        if !dictation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spans = splitUTF8Spans(
                in: dictation.text,
                range: 0..<dictation.text.utf8.count,
                maxBytes: maxChunkBytes
            )
            for (idx, span) in spans.enumerated() {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.dictationText,
                    chunkIndex: idx,
                    byteStart: span.byteStart,
                    byteEnd: span.byteEnd,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: nil,
                    text: span.text
                ))
            }
        }

        var seenTopicKeys = Set<String>()
        if let slackRecipient = dictation.slackRecipient?.trimmingCharacters(in: .whitespacesAndNewlines),
           !slackRecipient.isEmpty {
            let lowerRecipient = slackRecipient.lowercased()
            if slackRecipient.hasPrefix("#") {
                let normalizedChannel = slackRecipient
                    .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                    .lowercased()
                if !normalizedChannel.isEmpty {
                    let topicKey = "topic:\(normalizedChannel)"
                    if seenTopicKeys.insert(topicKey).inserted {
                        mentions.append(MemorySourceMention(
                            entityKind: MemoryEntityKind.topic.rawValue,
                            rawKey: topicKey,
                            keyOrigin: MemoryKeyOrigin.topicLabel,
                            displayName: slackRecipient,
                            email: nil,
                            domain: nil,
                            role: "channel",
                            byteStart: nil,
                            byteEnd: nil,
                            timestampSec: nil
                        ))
                    }
                }
            } else if lowerRecipient.contains("@"),
                      !lowerRecipient.hasPrefix("@"),
                      !lowerRecipient.hasSuffix("@") {
                let domain = lowerRecipient.split(separator: "@").last.map(String.init)
                mentions.append(MemorySourceMention(
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: "email:\(lowerRecipient)",
                    keyOrigin: MemoryKeyOrigin.email,
                    displayName: slackRecipient,
                    email: lowerRecipient,
                    domain: domain,
                    role: "recipient",
                    byteStart: nil,
                    byteEnd: nil,
                    timestampSec: nil
                ))
                if let domain, !domain.isEmpty {
                    mentions.append(MemorySourceMention(
                        entityKind: MemoryEntityKind.domain.rawValue,
                        rawKey: "domain:\(domain)",
                        keyOrigin: MemoryKeyOrigin.domain,
                        displayName: domain,
                        email: nil,
                        domain: domain,
                        role: "recipient",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
            } else {
                let normalized = slackRecipient
                    .trimmingCharacters(in: CharacterSet(charactersIn: "@# "))
                    .lowercased()
                if !normalized.isEmpty {
                    mentions.append(MemorySourceMention(
                        entityKind: MemoryEntityKind.person.rawValue,
                        rawKey: "slack:\(normalized)",
                        keyOrigin: MemoryKeyOrigin.slackRecipient,
                        displayName: slackRecipient,
                        email: nil,
                        domain: nil,
                        role: "recipient",
                        byteStart: nil,
                        byteEnd: nil,
                        timestampSec: nil
                    ))
                }
            }
        }

        for topic in extractDeterministicTopics(title: nil, texts: [dictation.text]) {
            if seenTopicKeys.insert(topic.rawKey).inserted {
                mentions.append(MemorySourceMention(
                    entityKind: MemoryEntityKind.topic.rawValue,
                    rawKey: topic.rawKey,
                    keyOrigin: MemoryKeyOrigin.topicLabel,
                    displayName: topic.displayName,
                    email: nil,
                    domain: nil,
                    role: "topic",
                    byteStart: nil,
                    byteEnd: nil,
                    timestampSec: nil
                ))
            }
        }

        let previewTitle = dictation.appName.isEmpty
            ? "Dictation"
            : "Dictation (\(dictation.appName))"

        return MemoryIndexedSourcePayload(
            sourceType: .dictation,
            sourceID: dictation.id.uuidString.lowercased(),
            revisionHash: revHash,
            sourceUpdatedAt: dictation.date,
            startedAt: dictation.date,
            endedAt: dictation.date,
            title: previewTitle,
            appName: dictation.appName.nonEmptyMemoryString,
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: chunks,
            mentions: mentions,
            claims: []
        )
    }

    private static func buildMemoPayload(_ memo: MemorySourceSnapshot.MemoSnapshot) -> MemoryIndexedSourcePayload {
        let revHash = revisionHash(for: memo)
        var chunks: [MemoryIndexedChunk] = []

        let displayTitle = memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(memo.text.prefix(50))
            : memo.title

        if !memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chunks.append(MemoryIndexedChunk(
                fieldVariant: MemoryFieldVariant.title,
                chunkIndex: 0,
                byteStart: 0,
                byteEnd: memo.title.utf8.count,
                speakerKey: nil,
                speakerLabel: nil,
                timestampSec: nil,
                text: memo.title
            ))
        }

        if !memo.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spans = splitUTF8Spans(
                in: memo.text,
                range: 0..<memo.text.utf8.count,
                maxBytes: maxChunkBytes
            )
            for (idx, span) in spans.enumerated() {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.memoText,
                    chunkIndex: idx,
                    byteStart: span.byteStart,
                    byteEnd: span.byteEnd,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: nil,
                    text: span.text
                ))
            }
        }

        if let distilled = memo.distilledText,
           !distilled.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spans = splitUTF8Spans(
                in: distilled,
                range: 0..<distilled.utf8.count,
                maxBytes: maxChunkBytes
            )
            for (idx, span) in spans.enumerated() {
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.memoDistilled,
                    chunkIndex: idx,
                    byteStart: span.byteStart,
                    byteEnd: span.byteEnd,
                    speakerKey: nil,
                    speakerLabel: nil,
                    timestampSec: nil,
                    text: span.text
                ))
            }
        }

        var memoMentions: [MemorySourceMention] = []
        let memoTopics = extractDeterministicTopics(
            title: memo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : memo.title,
            texts: [memo.title, memo.text, memo.distilledText ?? ""]
        )
        for topic in memoTopics {
            memoMentions.append(MemorySourceMention(
                entityKind: MemoryEntityKind.topic.rawValue,
                rawKey: topic.rawKey,
                keyOrigin: MemoryKeyOrigin.topicLabel,
                displayName: topic.displayName,
                email: nil,
                domain: nil,
                role: "topic",
                byteStart: nil,
                byteEnd: nil,
                timestampSec: nil
            ))
        }

        return MemoryIndexedSourcePayload(
            sourceType: .memo,
            sourceID: memo.id.uuidString.lowercased(),
            revisionHash: revHash,
            sourceUpdatedAt: memo.date,
            startedAt: memo.date,
            endedAt: memo.date,
            title: displayTitle,
            appName: nil,
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: chunks,
            mentions: memoMentions,
            claims: []
        )
    }

    // MARK: - Transcript Utterance Byte-Span Parsing (reusing MeetingTranscriptSupport)

    struct TranscriptUtteranceSpan: Sendable, Equatable {
        let speakerKey: String
        let speakerLabel: String
        let timestampSec: Double?
        let byteStart: Int
        let byteEnd: Int
        let text: String
    }

    /// Parses transcript utterances reusing `MeetingTranscriptSupport.parseHeaderLine` and
    /// `MeetingTranscriptSupport.parseTimestampSeconds`, preserving exact UTF-8 byte offsets
    /// into `content`.
    static func parseTranscriptUtterancesWithByteSpans(
        content: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> [TranscriptUtteranceSpan] {
        let utf8 = Array(content.utf8)
        let lines = scanUTF8Lines(utf8)

        var inTranscript = false
        var results: [TranscriptUtteranceSpan] = []

        var currentSpeakerKey = ""
        var currentSpeakerLabel = ""
        var currentTimestampSec: Double?
        var currentSpanStart: Int?
        var currentSpanEnd: Int?

        var unattributedStart: Int?
        var unattributedEnd: Int?

        func flushCurrent() {
            guard !currentSpeakerKey.isEmpty,
                  let start = currentSpanStart,
                  let end = currentSpanEnd,
                  start < end,
                  let slice = decodeUTF8(utf8, start: start, end: end) else {
                currentSpanStart = nil
                currentSpanEnd = nil
                return
            }
            results.append(TranscriptUtteranceSpan(
                speakerKey: currentSpeakerKey,
                speakerLabel: currentSpeakerLabel,
                timestampSec: currentTimestampSec,
                byteStart: start,
                byteEnd: end,
                text: slice
            ))
            currentSpanStart = nil
            currentSpanEnd = nil
        }

        let hasExplicitTranscriptHeading = lines.contains { line in
            decodeUTF8(utf8, start: line.start, end: line.end)?.hasPrefix("## Transcript") == true
        }
        if !hasExplicitTranscriptHeading {
            // Standalone refined/original transcript body without a `## Transcript` header.
            inTranscript = true
        }

        for line in lines {
            guard let lineStr = decodeUTF8(utf8, start: line.start, end: line.end) else { continue }
            if lineStr.hasPrefix("## Transcript") {
                inTranscript = true
                continue
            }
            if inTranscript && lineStr.hasPrefix("## ") {
                flushCurrent()
                break
            }
            if !inTranscript { continue }

            if let header = MeetingTranscriptSupport.parseHeaderLine(lineStr, speakerAliases: speakerAliases) {
                flushCurrent()
                currentSpeakerKey = header.speakerKey
                currentSpeakerLabel = header.speakerLabel
                currentTimestampSec = MeetingTranscriptSupport.parseTimestampSeconds(header.timestamp)
            } else {
                guard let trimmedRange = trimmedNonWhitespaceByteRange(utf8, start: line.start, end: line.end) else {
                    continue
                }
                if currentSpeakerKey.isEmpty {
                    if unattributedStart == nil {
                        unattributedStart = trimmedRange.lowerBound
                    }
                    unattributedEnd = trimmedRange.upperBound
                } else {
                    if currentSpanStart == nil {
                        currentSpanStart = trimmedRange.lowerBound
                    }
                    currentSpanEnd = trimmedRange.upperBound
                }
            }
        }
        flushCurrent()

        if results.isEmpty,
           let start = unattributedStart,
           let end = unattributedEnd,
           start < end,
           let slice = decodeUTF8(utf8, start: start, end: end) {
            results.append(TranscriptUtteranceSpan(
                speakerKey: "transcript",
                speakerLabel: "Transcript",
                timestampSec: nil,
                byteStart: start,
                byteEnd: end,
                text: slice
            ))
        }

        return results
    }

    // MARK: - UTF-8 Safe Chunk Splitting

    struct UTF8TextSpan: Sendable, Equatable {
        let byteStart: Int
        let byteEnd: Int
        let text: String
    }

    static func splitUTF8Spans(
        in string: String,
        range: Range<Int>,
        maxBytes: Int
    ) -> [UTF8TextSpan] {
        let utf8 = Array(string.utf8)
        let clampedStart = max(0, min(range.lowerBound, utf8.count))
        let clampedEnd = max(clampedStart, min(range.upperBound, utf8.count))
        guard clampedStart < clampedEnd else { return [] }

        if clampedEnd - clampedStart <= maxBytes {
            guard let trimmed = trimmedNonWhitespaceByteRange(utf8, start: clampedStart, end: clampedEnd),
                  let text = decodeUTF8(utf8, start: trimmed.lowerBound, end: trimmed.upperBound) else {
                return []
            }
            return [UTF8TextSpan(byteStart: trimmed.lowerBound, byteEnd: trimmed.upperBound, text: text)]
        }

        var spans: [UTF8TextSpan] = []
        var cursor = clampedStart

        while cursor < clampedEnd {
            while cursor < clampedEnd && isASCIIWhitespace(utf8[cursor]) {
                cursor += 1
            }
            guard cursor < clampedEnd else { break }

            let idealEnd = min(cursor + maxBytes, clampedEnd)
            var splitEnd = idealEnd

            if idealEnd < clampedEnd {
                // Step back to a valid UTF-8 character boundary first.
                splitEnd = backtrackToUTF8CharBoundary(utf8, index: splitEnd, floor: cursor)

                // Prefer splitting at a newline or ASCII space in the second half of the window.
                let searchFloor = cursor + max(1, (splitEnd - cursor) / 2)
                var candidate = splitEnd
                while candidate > searchFloor {
                    let b = utf8[candidate - 1]
                    if b == 0x0A || b == 0x20 || b == 0x09 {
                        splitEnd = candidate
                        break
                    }
                    candidate -= 1
                }
                if splitEnd <= cursor {
                    // Single token exceeds maxBytes; advance to next full UTF-8 scalar boundary.
                    splitEnd = advancePastOneUTF8Scalar(utf8, from: cursor, limit: clampedEnd)
                }
            }

            if let trimmed = trimmedNonWhitespaceByteRange(utf8, start: cursor, end: splitEnd),
               let text = decodeUTF8(utf8, start: trimmed.lowerBound, end: trimmed.upperBound) {
                spans.append(UTF8TextSpan(byteStart: trimmed.lowerBound, byteEnd: trimmed.upperBound, text: text))
            }
            cursor = splitEnd
        }

        return spans
    }

    // MARK: - Helpers

    private static func scanUTF8Lines(_ utf8: [UInt8]) -> [(start: Int, end: Int)] {
        var lines: [(Int, Int)] = []
        var lineStart = 0
        var i = 0
        while i < utf8.count {
            if utf8[i] == 0x0A { // '\n'
                let lineEnd = (i > lineStart && utf8[i - 1] == 0x0D) ? (i - 1) : i
                lines.append((lineStart, lineEnd))
                lineStart = i + 1
            }
            i += 1
        }
        if lineStart <= utf8.count {
            let lineEnd = (utf8.count > lineStart && utf8[utf8.count - 1] == 0x0D) ? (utf8.count - 1) : utf8.count
            lines.append((lineStart, lineEnd))
        }
        return lines
    }

    private static func trimmedNonWhitespaceByteRange(_ utf8: [UInt8], start: Int, end: Int) -> Range<Int>? {
        var lo = start
        var hi = end
        while lo < hi && isASCIIWhitespace(utf8[lo]) { lo += 1 }
        while hi > lo && isASCIIWhitespace(utf8[hi - 1]) { hi -= 1 }
        return lo < hi ? (lo..<hi) : nil
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func backtrackToUTF8CharBoundary(_ utf8: [UInt8], index: Int, floor: Int) -> Int {
        var idx = index
        // UTF-8 continuation bytes have top two bits 10xxxxxx (0x80...0xBF).
        while idx > floor && idx < utf8.count && (utf8[idx] & 0xC0) == 0x80 {
            idx -= 1
        }
        return idx
    }

    private static func advancePastOneUTF8Scalar(_ utf8: [UInt8], from index: Int, limit: Int) -> Int {
        var idx = index + 1
        while idx < limit && (utf8[idx] & 0xC0) == 0x80 {
            idx += 1
        }
        return idx
    }

    private static func decodeUTF8(_ utf8: [UInt8], start: Int, end: Int) -> String? {
        guard start >= 0, end >= start, end <= utf8.count else { return nil }
        return String(bytes: utf8[start..<end], encoding: .utf8)
    }

    private static func resolveActionItemOwner(
        rawOwner: String?,
        emailByLowerName: [String: String]
    ) -> (ownerRole: MemoryClaimOwnerRole, ownerRawKey: String) {
        guard let trimmed = rawOwner?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return (.me, "self")
        }
        let lower = trimmed.lowercased()
        if lower == "you" || lower == "me" || lower == "self" || lower == "i" {
            return (.me, "self")
        }
        if lower == "unknown" || lower == "unassigned" || lower == "tbd" {
            return (.other, "unknown")
        }
        if lower.contains("@") {
            return (.other, "email:\(lower)")
        }
        if let email = emailByLowerName[lower] {
            return (.other, "email:\(email)")
        }
        return (.other, "name:\(lower)")
    }

    private static let genericTopicTitles: Set<String> = [
        "meeting", "untitled", "untitled meeting", "call", "sync",
        "1:1", "1-1", "quick sync", "standup", "check-in", "checkin",
        "dictation", "memo", "voice memo", "notes", "note", "chat"
    ]

    /// Deterministically extracts bounded `topic_label` mentions from non-generic titles
    /// and explicit `#hashtags`. Never reads ambient/screen-scrape fields.
    static func extractDeterministicTopics(
        title: String?,
        texts: [String],
        maxCount: Int = 5
    ) -> [(rawKey: String, displayName: String)] {
        var results: [(rawKey: String, displayName: String)] = []
        var seenKeys = Set<String>()

        func appendTopic(display: String) {
            guard results.count < maxCount else { return }
            let trimmed = display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = normalizeTopicLabel(trimmed)
            guard normalized.count >= 2, !genericTopicTitles.contains(normalized) else { return }
            let rawKey = "topic:\(normalized)"
            if seenKeys.insert(rawKey).inserted {
                results.append((rawKey: rawKey, displayName: trimmed))
            }
        }

        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            appendTopic(display: title)
            // Also split structured titles like "Q4 Roadmap: Billing Migration" or "Project Apollo | Launch"
            let separators = [": ", " | ", " - ", " — ", " / "]
            for sep in separators where title.contains(sep) {
                for segment in title.components(separatedBy: sep) {
                    let cleanSeg = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleanSeg.count >= 3 {
                        appendTopic(display: cleanSeg)
                    }
                }
            }
        }

        // Extract explicit #hashtags (e.g., #project-apollo, #q4_launch)
        for text in texts where text.contains("#") {
            let scalars = Array(text.unicodeScalars)
            var i = 0
            while i < scalars.count && results.count < maxCount {
                if scalars[i] == "#" {
                    let prevIsWord = i > 0 && (CharacterSet.alphanumerics.contains(scalars[i - 1]) || scalars[i - 1] == "_")
                    if !prevIsWord {
                        var j = i + 1
                        var tag = ""
                        while j < scalars.count {
                            let s = scalars[j]
                            if CharacterSet.alphanumerics.contains(s) || s == "-" || s == "_" {
                                tag.unicodeScalars.append(s)
                                j += 1
                            } else {
                                break
                            }
                        }
                        if tag.count >= 2, let first = tag.unicodeScalars.first, CharacterSet.letters.contains(first) {
                            appendTopic(display: tag)
                        }
                        i = j
                        continue
                    }
                }
                i += 1
            }
        }

        return results
    }

    static func normalizeTopicLabel(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            .lowercased()
        let components = stripped.split(whereSeparator: \.isWhitespace)
        return components.joined(separator: " ")
    }

    /// Deterministically parses structured due dates (`YYYY-MM-DD`, ISO8601) when present.
    static func parseDueDate(_ rawDue: String?, referenceDate: Date) -> Date? {
        guard let rawDue = rawDue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDue.isEmpty else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        if let exact = iso.date(from: rawDue) {
            return exact
        }
        let ymd = DateFormatter()
        ymd.locale = Locale(identifier: "en_US_POSIX")
        ymd.timeZone = TimeZone(secondsFromGMT: 0)
        ymd.dateFormat = "yyyy-MM-dd"
        if let parsed = ymd.date(from: rawDue) {
            return parsed
        }
        _ = referenceDate
        return nil
    }
}

private extension String {
    var nonEmptyMemoryString: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
