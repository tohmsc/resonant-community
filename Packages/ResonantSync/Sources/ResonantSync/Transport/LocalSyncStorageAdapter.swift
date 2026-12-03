import Foundation

/// The sender's advertised revision and the receiver's digest at manifest exchange.
public struct SyncAudioTransferRevision: Sendable {
    public let sender: SyncManifestEntry
    public let receiver: SyncManifestEntry?

    public func matches(live: SyncManifestEntry, expectedSHA256: String?, receivedSHA256: String) -> Bool {
        guard live.id == sender.id, !live.isDeleted, !sender.isDeleted,
              SyncDiffEngine.compare(live, sender) == .orderedSame,
              sender.audioSHA256?.lowercased() == receivedSHA256.lowercased() else { return false }
        guard let expected = expectedSHA256?.lowercased(), expected != receivedSHA256.lowercased() else {
            return true
        }
        // Only an equal-version repair may replace an already expected digest.
        guard let receiver, SyncDiffEngine.compare(receiver, sender) == .orderedSame else { return false }
        return receiver.audioSHA256?.lowercased() == expected
    }
}

/// Storage bridge implemented by macOS (`DataStore` + archive dirs) and iOS (`MobileMeetingStore`).
public protocol LocalSyncStorageAdapter: Sendable {
    /// Returns a manifest of all meetings (including tombstones with `syncDeletedAt != nil`).
    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest

    /// Fetches full `SyncMeetingRecord` payloads for the requested meeting IDs.
    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord]

    /// Inserts or updates meetings (and applies tombstones) received from a peer.
    func upsertSyncRecords(_ records: [SyncMeetingRecord]) async throws

    /// Returns the local file URL for a meeting's audio file if present on disk.
    func audioFileURL(forMeetingID id: UUID) async throws -> URL?

    /// Allocates a temporary writable file URL where incoming audio chunks will be streamed.
    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL

    /// Called once all audio chunks have been written and verified against `expectedSHA256`.
    /// The adapter moves `tempURL` into its durable archive and associates it with the meeting.
    func finalizeReceivedAudio(
        forMeetingID id: UUID,
        tempURL: URL,
        fileName: String,
        expectedSHA256: String,
        byteCount: Int64
    ) async throws

    func finalizeReceivedAudio(
        forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String,
        byteCount: Int64, revision: SyncAudioTransferRevision
    ) async throws

    /// Optional custom dictionary sync hooks (default empty implementations keep existing adapters source-compatible).
    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry]
    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry]
    func upsertSyncDictionaryEntries(_ entries: [SyncDictionaryEntry]) async throws
}

public extension LocalSyncStorageAdapter {
    func finalizeReceivedAudio(
        forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String,
        byteCount: Int64, revision: SyncAudioTransferRevision
    ) async throws {
        try await finalizeReceivedAudio(forMeetingID: id, tempURL: tempURL, fileName: fileName,
                                        expectedSHA256: expectedSHA256, byteCount: byteCount)
    }

    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry] {
        []
    }

    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry] {
        []
    }

    func upsertSyncDictionaryEntries(_ entries: [SyncDictionaryEntry]) async throws {}
}
