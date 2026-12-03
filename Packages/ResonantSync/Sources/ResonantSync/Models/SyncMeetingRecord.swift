import CryptoKit
import Foundation

/// Cross-platform JSON codec with deterministic millisecond-precision dates so
/// timestamps survive wire round-trips without losing sub-second LWW ordering.
public enum SyncJSONCodec {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }
}

/// Canonical meeting payload exchanged between macOS Resonant and iPhone ResonantMobile.
/// Pure Foundation model with zero AppKit/UIKit dependencies.
public struct SyncMeetingRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: Double
    public var wordCount: Int
    public var detectedApp: String?
    public var recordingOrigin: String?
    public var userNotes: String?
    public var postMeetingNotes: String?
    public var summary: String?
    public var enhancedNotes: String?
    public var distilledSummary: String?
    public var transcriptMarkdown: String?
    public var calendarEventID: String?
    public var scheduledStartAt: Date?
    public var scheduledEndAt: Date?
    public var organizerName: String?
    public var attendeeNames: [String]
    public var attendeeEmails: [String]
    public var speakerAliases: [String: String]
    public var actionItemsJSON: String?
    public var bookmarksJSON: String?
    public var folderID: String?
    public var templateID: String?
    public var isPinned: Bool
    public var audioFileName: String?
    public var audioByteCount: Int64?
    public var audioSHA256: String?
    public var needsTranscription: Bool
    public var audioOmittedByPolicy: Bool
    public var syncUpdatedAt: Date
    public var syncDeletedAt: Date?
    public var sourceDeviceID: String

    public init(
        id: UUID,
        title: String? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: Double = 0,
        wordCount: Int = 0,
        detectedApp: String? = nil,
        recordingOrigin: String? = nil,
        userNotes: String? = nil,
        postMeetingNotes: String? = nil,
        summary: String? = nil,
        enhancedNotes: String? = nil,
        distilledSummary: String? = nil,
        transcriptMarkdown: String? = nil,
        calendarEventID: String? = nil,
        scheduledStartAt: Date? = nil,
        scheduledEndAt: Date? = nil,
        organizerName: String? = nil,
        attendeeNames: [String] = [],
        attendeeEmails: [String] = [],
        speakerAliases: [String: String] = [:],
        actionItemsJSON: String? = nil,
        bookmarksJSON: String? = nil,
        folderID: String? = nil,
        templateID: String? = nil,
        isPinned: Bool = false,
        audioFileName: String? = nil,
        audioByteCount: Int64? = nil,
        audioSHA256: String? = nil,
        needsTranscription: Bool = false,
        audioOmittedByPolicy: Bool = false,
        syncUpdatedAt: Date = Date(),
        syncDeletedAt: Date? = nil,
        sourceDeviceID: String
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.wordCount = wordCount
        self.detectedApp = detectedApp
        self.recordingOrigin = recordingOrigin
        self.userNotes = userNotes
        self.postMeetingNotes = postMeetingNotes
        self.summary = summary
        self.enhancedNotes = enhancedNotes
        self.distilledSummary = distilledSummary
        self.transcriptMarkdown = transcriptMarkdown
        self.calendarEventID = calendarEventID
        self.scheduledStartAt = scheduledStartAt
        self.scheduledEndAt = scheduledEndAt
        self.organizerName = organizerName
        self.attendeeNames = attendeeNames
        self.attendeeEmails = attendeeEmails
        self.speakerAliases = speakerAliases
        self.actionItemsJSON = actionItemsJSON
        self.bookmarksJSON = bookmarksJSON
        self.folderID = folderID
        self.templateID = templateID
        self.isPinned = isPinned
        self.audioFileName = audioFileName
        self.audioByteCount = audioByteCount
        self.audioSHA256 = audioSHA256
        self.needsTranscription = needsTranscription
        self.audioOmittedByPolicy = audioOmittedByPolicy
        self.syncUpdatedAt = syncUpdatedAt
        self.syncDeletedAt = syncDeletedAt
        self.sourceDeviceID = sourceDeviceID
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, startedAt, endedAt, durationSeconds, wordCount, detectedApp, recordingOrigin
        case userNotes, postMeetingNotes, summary, enhancedNotes, distilledSummary, transcriptMarkdown
        case calendarEventID, scheduledStartAt, scheduledEndAt, organizerName, attendeeNames, attendeeEmails
        case speakerAliases, actionItemsJSON, bookmarksJSON, folderID, templateID, isPinned
        case audioFileName, audioByteCount, audioSHA256, needsTranscription, audioOmittedByPolicy
        case syncUpdatedAt, syncDeletedAt, sourceDeviceID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.startedAt = try c.decode(Date.self, forKey: .startedAt)
        self.endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        self.durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        self.wordCount = try c.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
        self.detectedApp = try c.decodeIfPresent(String.self, forKey: .detectedApp)
        self.recordingOrigin = try c.decodeIfPresent(String.self, forKey: .recordingOrigin)
        self.userNotes = try c.decodeIfPresent(String.self, forKey: .userNotes)
        self.postMeetingNotes = try c.decodeIfPresent(String.self, forKey: .postMeetingNotes)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.enhancedNotes = try c.decodeIfPresent(String.self, forKey: .enhancedNotes)
        self.distilledSummary = try c.decodeIfPresent(String.self, forKey: .distilledSummary)
        self.transcriptMarkdown = try c.decodeIfPresent(String.self, forKey: .transcriptMarkdown)
        self.calendarEventID = try c.decodeIfPresent(String.self, forKey: .calendarEventID)
        self.scheduledStartAt = try c.decodeIfPresent(Date.self, forKey: .scheduledStartAt)
        self.scheduledEndAt = try c.decodeIfPresent(Date.self, forKey: .scheduledEndAt)
        self.organizerName = try c.decodeIfPresent(String.self, forKey: .organizerName)
        self.attendeeNames = try c.decodeIfPresent([String].self, forKey: .attendeeNames) ?? []
        self.attendeeEmails = try c.decodeIfPresent([String].self, forKey: .attendeeEmails) ?? []
        self.speakerAliases = try c.decodeIfPresent([String: String].self, forKey: .speakerAliases) ?? [:]
        self.actionItemsJSON = try c.decodeIfPresent(String.self, forKey: .actionItemsJSON)
        self.bookmarksJSON = try c.decodeIfPresent(String.self, forKey: .bookmarksJSON)
        self.folderID = try c.decodeIfPresent(String.self, forKey: .folderID)
        self.templateID = try c.decodeIfPresent(String.self, forKey: .templateID)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName)
        self.audioByteCount = try c.decodeIfPresent(Int64.self, forKey: .audioByteCount)
        self.audioSHA256 = try c.decodeIfPresent(String.self, forKey: .audioSHA256)
        self.needsTranscription = try c.decodeIfPresent(Bool.self, forKey: .needsTranscription) ?? false
        self.audioOmittedByPolicy = try c.decodeIfPresent(Bool.self, forKey: .audioOmittedByPolicy) ?? false
        self.syncUpdatedAt = try c.decode(Date.self, forKey: .syncUpdatedAt)
        self.syncDeletedAt = try c.decodeIfPresent(Date.self, forKey: .syncDeletedAt)
        self.sourceDeviceID = try c.decode(String.self, forKey: .sourceDeviceID)
    }

    public var isDeleted: Bool {
        syncDeletedAt != nil
    }

    public var manifestEntry: SyncManifestEntry {
        SyncManifestEntry(
            id: id,
            syncUpdatedAt: syncUpdatedAt,
            syncDeletedAt: syncDeletedAt,
            sourceDeviceID: sourceDeviceID,
            audioFileName: audioFileName,
            audioByteCount: audioByteCount,
            audioSHA256: audioSHA256,
            needsTranscription: needsTranscription,
            audioOmittedByPolicy: audioOmittedByPolicy
        )
    }

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(fileAt url: URL, chunkSize: Int = 256 * 1024) throws -> (sha256: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
            totalBytes += Int64(chunk.count)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, totalBytes)
    }
}
