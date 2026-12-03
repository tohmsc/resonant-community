import Foundation
import Observation
import os
import ResonantSync
import SwiftData

enum LocalSyncPersistenceError: LocalizedError, Sendable {
    case saveFailed(String)
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let detail):
            return "Could not persist synced changes: \(detail)"
        case .deleteFailed(let detail):
            return "Could not persist synced deletion: \(detail)"
        }
    }
}

/// Persists deletion tombstones for meetings and dictionary entries removed on macOS or via
/// peer tombstones, so deletions propagate cleanly through LWW sync without leaving ghost rows.
final class LocalMeetingSyncTombstoneStore: @unchecked Sendable {
    struct Tombstone: Codable, Sendable, Equatable {
        let id: UUID
        let deletedAt: Date
        let sourceDeviceID: String
    }

    private struct StoredPayload: Codable {
        var meetings: [Tombstone]
        var dictionary: [Tombstone]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var meetingTombstones: [UUID: Tombstone] = [:]
    private var dictionaryTombstones: [UUID: Tombstone] = [:]

    init(rootDirectory: URL = AppSupportPaths.resonantRoot()) {
        self.fileURL = rootDirectory.appendingPathComponent("local-sync-tombstones.json")
        let loaded = Self.loadFromDisk(url: fileURL)
        self.meetingTombstones = loaded.meetings
        self.dictionaryTombstones = loaded.dictionary
    }

    // MARK: - Meeting Tombstones

    func all() -> [Tombstone] {
        lock.withLock { Array(meetingTombstones.values) }
    }

    func tombstone(for id: UUID) -> Tombstone? {
        lock.withLock { meetingTombstones[id] }
    }

    func hasMeetingTombstone(id: UUID) -> Bool {
        lock.withLock { meetingTombstones[id] != nil }
    }

    // MARK: - Dictionary Tombstones

    func allDictionaryTombstones() -> [Tombstone] {
        lock.withLock { Array(dictionaryTombstones.values) }
    }

    func dictionaryTombstone(for id: UUID) -> Tombstone? {
        lock.withLock { dictionaryTombstones[id] }
    }

    struct Snapshot: Sendable, Equatable {
        var meetings: [UUID: Tombstone]
        var dictionary: [UUID: Tombstone]
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(meetings: meetingTombstones, dictionary: dictionaryTombstones)
        }
    }

    /// Keep a deletion marker durable before its row disappears. Serialize rollback with
    /// other writers so a failed row save cannot revert a concurrent peer's tombstone.
    func commit(_ update: (inout Snapshot) -> Void, savingRows: () throws -> Void = {}) throws {
        try lock.withLock {
            let previous = Snapshot(meetings: meetingTombstones, dictionary: dictionaryTombstones)
            var next = previous
            update(&next)
            guard next != previous else { return try savingRows() }
            func persist(_ snapshot: Snapshot) throws {
                try Self.saveToDisk(StoredPayload(meetings: Array(snapshot.meetings.values),
                                                  dictionary: Array(snapshot.dictionary.values)), url: fileURL)
                meetingTombstones = snapshot.meetings
                dictionaryTombstones = snapshot.dictionary
            }
            try persist(next)
            do {
                try savingRows()
            } catch {
                try persist(previous)
                throw error
            }
        }
    }

    func recordBatchDeletions(
        meetingIDs: [UUID], dictionaryIDs: [UUID], deletedAt: Date = Date(), sourceDeviceID: String,
        savingRows: () throws -> Void = {}
    ) throws {
        try commit({ snapshot in
            for id in meetingIDs where snapshot.meetings[id].map({ $0.deletedAt > deletedAt }) != true {
                snapshot.meetings[id] = Tombstone(id: id, deletedAt: deletedAt, sourceDeviceID: sourceDeviceID)
            }
            for id in dictionaryIDs where snapshot.dictionary[id].map({ $0.deletedAt > deletedAt }) != true {
                snapshot.dictionary[id] = Tombstone(id: id, deletedAt: deletedAt, sourceDeviceID: sourceDeviceID)
            }
        }, savingRows: savingRows)
    }

    func clear() {
        lock.withLock {
            meetingTombstones.removeAll()
            dictionaryTombstones.removeAll()
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private static func loadFromDisk(url: URL) -> (meetings: [UUID: Tombstone], dictionary: [UUID: Tombstone]) {
        guard let data = try? Data(contentsOf: url) else { return ([:], [:]) }
        if let stored = try? SyncJSONCodec.decode(StoredPayload.self, from: data) {
            let m = Dictionary(stored.meetings.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.deletedAt >= b.deletedAt ? a : b })
            let d = Dictionary(stored.dictionary.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.deletedAt >= b.deletedAt ? a : b })
            return (m, d)
        }
        // Backwards compatibility with initial array-only tombstone file format.
        if let legacy = try? SyncJSONCodec.decode([Tombstone].self, from: data) {
            let m = Dictionary(legacy.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.deletedAt >= b.deletedAt ? a : b })
            return (m, [:])
        }
        return ([:], [:])
    }

    private static func saveToDisk(_ payload: StoredPayload, url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try SyncJSONCodec.encode(payload)
        try data.write(to: url, options: .atomic)
    }
}

/// Serializes async sync mutations per meeting UUID so concurrent metadata, audio, and
/// transcription commits can never race or violate LWW ordering.
private actor MeetingMutationSerializer {
    private var tails: [UUID: Task<Void, Never>] = [:]

    func withLock<T: Sendable>(for id: UUID, operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tails[id]
        let typedTask = Task<Result<T, Error>, Never> {
            await previous?.value
            do {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        let voidTail = Task<Void, Never> {
            _ = await typedTask.value
        }
        tails[id] = voidTail
        let outcome = await typedTask.value
        if tails[id] == voidTail {
            tails.removeValue(forKey: id)
        }
        return try outcome.get()
    }
}

/// Off-MainActor SHA-256 audio file cache keyed by `(path, mtime, fileSize)` so repeated sync
/// manifest generations never block the Mac UI thread or re-hash unchanged recordings.
private actor SyncAudioHashCache {
    private struct CacheKey: Hashable {
        let path: String
        let byteCount: Int64
        let modifiedTimeInterval: TimeInterval
    }

    private var entries: [CacheKey: String] = [:]

    func metadata(for url: URL) -> (fileName: String, byteCount: Int64, sha256: String)? {
        guard FileManager.default.fileExists(atPath: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNumber = attrs[.size] as? NSNumber else {
            return nil
        }
        let byteCount = sizeNumber.int64Value
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = CacheKey(path: url.path, byteCount: byteCount, modifiedTimeInterval: mtime)
        if let cached = entries[key] {
            return (url.lastPathComponent, byteCount, cached)
        }
        guard let hashed = try? SyncMeetingRecord.sha256Hex(fileAt: url) else {
            return nil
        }
        entries[key] = hashed.sha256
        return (url.lastPathComponent, hashed.byteCount, hashed.sha256)
    }
}

/// Bridges `ResonantSync`'s `LocalSyncStorageAdapter` to macOS Resonant's `DataStore`,
/// `ArchiveWriter`, `DictionaryStore`, and meeting archive/audio files.
final class MacMeetingSyncStorageAdapter: LocalSyncStorageAdapter, @unchecked Sendable {
    private struct MeetingManifestRow: Sendable {
        let id: UUID
        let updatedAt: Date
        let deletedAt: Date?
        let sourceDeviceID: String
        let audioPath: String?
        let expectedAudioSHA256: String?
        let needsTranscription: Bool
        let audioOmittedByPolicy: Bool
    }

    private let dataStore: DataStore
    private let archiveWriter: ArchiveWriter
    private let feedManager: FeedManager
    private let dictionaryStore: DictionaryStore?
    private let tombstoneStore: LocalMeetingSyncTombstoneStore
    private let localDeviceID: String
    private let rootDirectory: URL
    private let audioHashCache = SyncAudioHashCache()
    private let mutationSerializer = MeetingMutationSerializer()
    private let onRemoteAudioNeedingTranscription: @MainActor (UUID) -> Void

    init(
        dataStore: DataStore,
        archiveWriter: ArchiveWriter,
        feedManager: FeedManager,
        dictionaryStore: DictionaryStore?,
        tombstoneStore: LocalMeetingSyncTombstoneStore,
        localDeviceID: String,
        rootDirectory: URL = AppSupportPaths.resonantRoot(),
        onRemoteAudioNeedingTranscription: @escaping @MainActor (UUID) -> Void
    ) {
        self.dataStore = dataStore
        self.archiveWriter = archiveWriter
        self.feedManager = feedManager
        self.dictionaryStore = dictionaryStore
        self.tombstoneStore = tombstoneStore
        self.localDeviceID = localDeviceID
        self.rootDirectory = rootDirectory
        self.onRemoteAudioNeedingTranscription = onRemoteAudioNeedingTranscription
    }

    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        // Snapshot lightweight metadata on MainActor first; compute audio hashes off MainActor.
        let rows: [MeetingManifestRow] = await MainActor.run {
            let descriptor = FetchDescriptor<MeetingEntry>(
                sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
            )
            return dataStore.fetch(descriptor).compactMap { meeting -> MeetingManifestRow? in
                guard meeting.activeJSONLPath == nil else { return nil }
                return MeetingManifestRow(
                    id: meeting.id,
                    updatedAt: meeting.syncUpdatedAt ?? meeting.endedAt ?? meeting.startedAt,
                    deletedAt: meeting.syncDeletedAt,
                    sourceDeviceID: meeting.sourceDeviceID ?? localDeviceID,
                    audioPath: meeting.audioPath,
                    expectedAudioSHA256: meeting.expectedAudioSHA256,
                    needsTranscription: meeting.needsRemoteTranscription ?? false,
                    audioOmittedByPolicy: (meeting.audioOmittedByPolicy ?? false) && meeting.audioPath == nil
                )
            }
        }

        var entries: [SyncManifestEntry] = []
        entries.reserveCapacity(rows.count)
        var seenIDs = Set<UUID>()

        for row in rows {
            seenIDs.insert(row.id)
            var audioMeta: (fileName: String, byteCount: Int64, sha256: String)?
            if let path = row.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                let url = resolveURL(forRelativeOrAbsolutePath: path)
                audioMeta = await audioHashCache.metadata(for: url)
                if let expected = row.expectedAudioSHA256, expected.lowercased() != audioMeta?.sha256 {
                    audioMeta = nil
                }
            }
            entries.append(SyncManifestEntry(
                id: row.id,
                syncUpdatedAt: row.updatedAt,
                syncDeletedAt: row.deletedAt,
                sourceDeviceID: row.sourceDeviceID,
                audioFileName: audioMeta?.fileName,
                audioByteCount: audioMeta?.byteCount,
                audioSHA256: audioMeta?.sha256,
                needsTranscription: row.needsTranscription,
                audioOmittedByPolicy: row.audioOmittedByPolicy
            ))
        }

        for tombstone in tombstoneStore.all() where !seenIDs.contains(tombstone.id) {
            entries.append(SyncManifestEntry(
                id: tombstone.id,
                syncUpdatedAt: tombstone.deletedAt,
                syncDeletedAt: tombstone.deletedAt,
                sourceDeviceID: tombstone.sourceDeviceID,
                audioFileName: nil,
                audioByteCount: nil,
                audioSHA256: nil,
                needsTranscription: false
            ))
        }

        return SyncManifest(
            deviceID: deviceID,
            deviceName: deviceName,
            entries: entries
        )
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] {
        struct PendingRecord {
            var record: SyncMeetingRecord
            let audioPath: String?
            let markdownPath: String?
        }

        let snapshots: [PendingRecord] = await MainActor.run {
            var results: [PendingRecord] = []
            for id in ids {
                if let meeting = dataStore.meetingEntry(id: id) {
                    let updatedAt = meeting.syncUpdatedAt ?? meeting.endedAt ?? meeting.startedAt
                    let record = SyncMeetingRecord(
                        id: meeting.id,
                        title: meeting.customTitle ?? meeting.displayTitle,
                        startedAt: meeting.startedAt,
                        endedAt: meeting.endedAt,
                        durationSeconds: meeting.durationSeconds,
                        wordCount: meeting.wordCount,
                        detectedApp: meeting.detectedApp,
                        recordingOrigin: meeting.recordingOriginRaw,
                        userNotes: meeting.userNotes,
                        postMeetingNotes: meeting.postMeetingNotes,
                        summary: meeting.summary,
                        enhancedNotes: meeting.enhancedNotes,
                        distilledSummary: meeting.distilledSummary,
                        transcriptMarkdown: nil,
                        calendarEventID: meeting.calendarEventID,
                        scheduledStartAt: meeting.scheduledStartAt,
                        scheduledEndAt: meeting.scheduledEndAt,
                        organizerName: meeting.organizerName,
                        attendeeNames: meeting.attendeeNames,
                        attendeeEmails: meeting.attendeeEmails,
                        speakerAliases: meeting.speakerAliases,
                        actionItemsJSON: meeting.actionItemsJSON,
                        bookmarksJSON: meeting.bookmarksJSON,
                        folderID: meeting.folderID,
                        templateID: meeting.templateID,
                        isPinned: meeting.pinned,
                        audioFileName: nil,
                        audioByteCount: nil,
                        audioSHA256: meeting.expectedAudioSHA256,
                        needsTranscription: meeting.needsRemoteTranscription ?? false,
                        audioOmittedByPolicy: (meeting.audioOmittedByPolicy ?? false) && meeting.audioPath == nil,
                        syncUpdatedAt: updatedAt,
                        syncDeletedAt: meeting.syncDeletedAt,
                        sourceDeviceID: meeting.sourceDeviceID ?? localDeviceID
                    )
                    results.append(PendingRecord(
                        record: record,
                        audioPath: meeting.audioPath,
                        markdownPath: meeting.refinedTranscriptPath ?? meeting.markdownPath
                    ))
                } else if let tombstone = tombstoneStore.tombstone(for: id) {
                    results.append(PendingRecord(
                        record: SyncMeetingRecord(
                            id: tombstone.id,
                            title: nil,
                            startedAt: tombstone.deletedAt,
                            syncUpdatedAt: tombstone.deletedAt,
                            syncDeletedAt: tombstone.deletedAt,
                            sourceDeviceID: tombstone.sourceDeviceID
                        ),
                        audioPath: nil,
                        markdownPath: nil
                    ))
                }
            }
            return results
        }

        // Enrich with markdown & cached audio SHA off MainActor.
        var enriched: [SyncMeetingRecord] = []
        enriched.reserveCapacity(snapshots.count)
        for var item in snapshots {
            if let mdPath = item.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines), !mdPath.isEmpty {
                let url = resolveURL(forRelativeOrAbsolutePath: mdPath)
                item.record.transcriptMarkdown = try? String(contentsOf: url, encoding: .utf8)
            }
            if let audioPath = item.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines), !audioPath.isEmpty {
                let url = resolveURL(forRelativeOrAbsolutePath: audioPath)
                if let meta = await audioHashCache.metadata(for: url),
                   item.record.audioSHA256 == nil || item.record.audioSHA256?.lowercased() == meta.sha256 {
                    item.record.audioFileName = meta.fileName
                    item.record.audioByteCount = meta.byteCount
                    item.record.audioSHA256 = meta.sha256
                }
            }
            enriched.append(item.record)
        }
        return enriched
    }

    func upsertSyncRecords(_ records: [SyncMeetingRecord]) async throws {
        var idsNeedingTranscription: [UUID] = []

        for record in records {
            let needsTranscription = try await mutationSerializer.withLock(for: record.id) { [self] in
                try await self.applySingleMeetingRecord(record)
            }
            if needsTranscription {
                idsNeedingTranscription.append(record.id)
            }
        }

        for id in idsNeedingTranscription {
            await MainActor.run {
                onRemoteAudioNeedingTranscription(id)
            }
        }
    }

    private func applySingleMeetingRecord(_ record: SyncMeetingRecord) async throws -> Bool {
        if let deletedAt = record.syncDeletedAt {
            try await MainActor.run {
                guard let context = dataStore.context else {
                    throw LocalSyncPersistenceError.deleteFailed("Meeting store is unavailable.")
                }
                let id = record.id
                var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                let current = try context.fetch(descriptor).first
                if let current {
                    let live = SyncManifestEntry(id: id, syncUpdatedAt: current.syncUpdatedAt ?? current.endedAt ?? current.startedAt,
                                                 sourceDeviceID: current.sourceDeviceID ?? localDeviceID)
                    guard SyncDiffEngine.compare(record.manifestEntry, live) == .orderedDescending else { return }
                }
                if let tombstone = tombstoneStore.tombstone(for: id) {
                    let live = SyncManifestEntry(id: id, syncUpdatedAt: tombstone.deletedAt, sourceDeviceID: tombstone.sourceDeviceID)
                    guard SyncDiffEngine.compare(record.manifestEntry, live) == .orderedDescending else { return }
                }
                try DataStore.saveContext(context, operation: "before_sync_meeting_delete")
                let media = current.map { ($0.markdownPath, $0.originalTranscriptPath, $0.refinedTranscriptPath, $0.audioPath, $0.activeJSONLPath) }
                do {
                    try tombstoneStore.recordBatchDeletions(meetingIDs: [id], dictionaryIDs: [],
                                                            deletedAt: deletedAt, sourceDeviceID: record.sourceDeviceID) {
                        if let current {
                            context.delete(current)
                            try DataStore.saveContext(context, operation: "sync_meeting_delete")
                        }
                    }
                } catch {
                    context.rollback()
                    throw error
                }
                feedManager.remove(id: id)
                if let media {
                    try? DataStore.removeMeetingFiles(markdownPath: media.0, originalTranscriptPath: media.1,
                                                      refinedTranscriptPath: media.2, audioPath: media.3, activeJSONLPath: media.4)
                }
            }
            return false
        }

        let staged: ArchiveWriter.StagedSyncMarkdown?
        if let markdown = record.transcriptMarkdown, markdown.contains(where: { !$0.isWhitespace }) {
            staged = try await archiveWriter.stageSyncMarkdown(
                meetingID: record.id, startedAt: record.startedAt, markdown: markdown
            )
        } else {
            staged = nil
        }
        defer {
            if let staged { try? FileManager.default.removeItem(at: staged.temporaryURL) }
        }

        return try await MainActor.run {
            guard let context = dataStore.context else {
                throw LocalSyncPersistenceError.saveFailed("Meeting store is unavailable.")
            }
            let id = record.id
            var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            let existing = try context.fetch(descriptor).first
            if let current = existing {
                let currentEntry = SyncManifestEntry(
                    id: current.id,
                    syncUpdatedAt: current.syncUpdatedAt ?? current.endedAt ?? current.startedAt,
                    syncDeletedAt: current.syncDeletedAt,
                    sourceDeviceID: current.sourceDeviceID ?? localDeviceID
                )
                let comparison = SyncDiffEngine.compare(record.manifestEntry, currentEntry)
                guard comparison == .orderedDescending else {
                    return false
                }
            } else if let tombstone = tombstoneStore.tombstone(for: record.id) {
                let currentTombstoneEntry = SyncManifestEntry(
                    id: tombstone.id,
                    syncUpdatedAt: tombstone.deletedAt,
                    syncDeletedAt: tombstone.deletedAt,
                    sourceDeviceID: tombstone.sourceDeviceID
                )
                guard SyncDiffEngine.compare(record.manifestEntry, currentTombstoneEntry) == .orderedDescending else {
                    return false
                }
            }

            // Preserve pending local edits before starting a transaction that may roll back.
            @MainActor func saveRow() throws {
                guard dataStore.saveChanges() else {
                    throw LocalSyncPersistenceError.saveFailed("Failed to save meeting \(id).")
                }
            }
            if context.hasChanges { try saveRow() }
            let entry = existing ?? MeetingEntry(id: id, startedAt: record.startedAt)

            entry.startedAt = record.startedAt
            entry.endedAt = record.endedAt
            entry.customTitle = record.title
            entry.durationSeconds = record.durationSeconds
            entry.wordCount = record.wordCount
            entry.detectedApp = record.detectedApp
            if let originRaw = record.recordingOrigin {
                entry.recordingOriginRaw = originRaw
            }
            entry.userNotes = record.userNotes
            entry.postMeetingNotes = record.postMeetingNotes
            entry.summary = record.summary
            entry.enhancedNotes = record.enhancedNotes
            entry.distilledSummary = record.distilledSummary
            if let staged {
                entry.markdownPath = staged.relativePath
                if entry.originalTranscriptPath == nil {
                    entry.originalTranscriptPath = ArchiveWriter.originalTranscriptRelativePath(for: staged.relativePath)
                }
            }
            entry.calendarEventID = record.calendarEventID
            entry.scheduledStartAt = record.scheduledStartAt
            entry.scheduledEndAt = record.scheduledEndAt
            entry.organizerName = record.organizerName
            entry.attendeeNamesJSON = encodeJSONStringArray(record.attendeeNames)
            entry.attendeeEmailsJSON = encodeJSONStringArray(record.attendeeEmails)
            entry.speakerAliases = record.speakerAliases
            entry.actionItemsJSON = record.actionItemsJSON
            entry.bookmarksJSON = record.bookmarksJSON
            entry.folderID = record.folderID
            entry.templateID = record.templateID
            entry.isPinned = record.isPinned ? true : nil
            entry.syncUpdatedAt = record.syncUpdatedAt
            entry.syncDeletedAt = nil
            entry.sourceDeviceID = record.sourceDeviceID
            entry.needsRemoteTranscription = record.needsTranscription
            if record.sourceDeviceID != localDeviceID {
                entry.offlineSyncOnly = true
            }
            entry.expectedAudioSHA256 = record.audioSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if record.audioOmittedByPolicy {
                entry.audioOmittedByPolicy = true
            } else if record.needsTranscription {
                entry.audioOmittedByPolicy = nil
            }

            if existing == nil {
                context.insert(entry)
            }
            do {
                try tombstoneStore.commit({ $0.meetings.removeValue(forKey: id) }) {
                    if let staged {
                        try archiveWriter.commitSyncMarkdown(staged, saveRow: saveRow)
                    } else {
                        try saveRow()
                    }
                }
            } catch {
                context.rollback()
                throw error
            }
            feedManager.record(entry)

            let hasAudioOnDisk = entry.audioPath.map {
                FileManager.default.fileExists(atPath: resolveURL(forRelativeOrAbsolutePath: $0).path)
            } ?? false
            return record.needsTranscription && hasAudioOnDisk
        }
    }

    func audioFileURL(forMeetingID id: UUID) async throws -> URL? {
        await MainActor.run {
            guard let meeting = dataStore.meetingEntry(id: id),
                  let path = meeting.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else {
                return nil
            }
            let url = resolveURL(forRelativeOrAbsolutePath: path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        let stagingDir = rootDirectory.appendingPathComponent("local-sync-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: fileName).pathExtension
        let safeExt = ext.isEmpty ? "m4a" : ext
        return stagingDir.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).\(safeExt)")
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String, byteCount: Int64
    ) async throws {
        try await installReceivedAudio(id: id, tempURL: tempURL, fileName: fileName,
                                       sha256: expectedSHA256.lowercased(), revision: nil)
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String,
        byteCount: Int64, revision: SyncAudioTransferRevision
    ) async throws {
        try await installReceivedAudio(id: id, tempURL: tempURL, fileName: fileName,
                                       sha256: expectedSHA256.lowercased(), revision: revision)
    }

    @MainActor private func installReceivedAudio(
        id: UUID, tempURL: URL, fileName: String, sha256: String, revision: SyncAudioTransferRevision?
    ) throws {
        guard !tombstoneStore.hasMeetingTombstone(id: id), let entry = dataStore.meetingEntry(id: id),
              entry.syncDeletedAt == nil,
              entry.audioOmittedByPolicy != true || entry.needsRemoteTranscription == true else {
            throw LocalSyncPersistenceError.saveFailed("Meeting no longer accepts audio.")
        }
        let live = SyncManifestEntry(id: id, syncUpdatedAt: entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt,
                                     sourceDeviceID: entry.sourceDeviceID ?? localDeviceID)
        let expected = entry.expectedAudioSHA256?.lowercased()
        let matches = revision?.matches(live: live, expectedSHA256: expected, receivedSHA256: sha256)
            ?? (expected == sha256)
        guard matches else {
            throw LocalSyncPersistenceError.saveFailed("Meeting audio changed during transfer.")
        }

        let dir = rootDirectory.appendingPathComponent("local-sync-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: fileName).pathExtension
        let destination = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext.isEmpty ? "m4a" : ext)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        let previousPath = entry.audioPath
        let previousDigest = entry.expectedAudioSHA256
        let previousPolicy = entry.audioOmittedByPolicy
        entry.audioPath = "local-sync-audio/" + destination.lastPathComponent
        entry.expectedAudioSHA256 = sha256
        entry.audioOmittedByPolicy = nil
        guard dataStore.saveChanges() else {
            entry.audioPath = previousPath
            entry.expectedAudioSHA256 = previousDigest
            entry.audioOmittedByPolicy = previousPolicy
            try? FileManager.default.removeItem(at: destination)
            throw LocalSyncPersistenceError.saveFailed("Could not save received audio.")
        }
        if let previousPath, previousPath.hasPrefix("local-sync-audio/") {
            try? FileManager.default.removeItem(at: resolveURL(forRelativeOrAbsolutePath: previousPath))
        }
        feedManager.record(entry)
        if entry.needsRemoteTranscription == true { onRemoteAudioNeedingTranscription(id) }
    }

    // MARK: - Custom Dictionary Sync (`DictionaryWord` <-> `SyncDictionaryEntry`)

    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry] {
        await MainActor.run {
            let words = dataStore.fetch(FetchDescriptor<DictionaryWord>())
            var result: [SyncDictionaryManifestEntry] = []
            var seenIDs = Set<UUID>()
            for word in words {
                let spoken = word.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                let written = word.written.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty, !written.isEmpty else { continue }
                seenIDs.insert(word.id)
                // Advertise suppressed entries too so suppressions propagate instead of reappearing.
                result.append(SyncDictionaryManifestEntry(
                    id: word.id,
                    updatedAt: max(word.lastSeenAt, word.createdAt),
                    deletedAt: nil,
                    sourceDeviceID: word.syncSourceDeviceID ?? localDeviceID
                ))
            }
            for tombstone in tombstoneStore.allDictionaryTombstones() where !seenIDs.contains(tombstone.id) {
                result.append(SyncDictionaryManifestEntry(
                    id: tombstone.id,
                    updatedAt: tombstone.deletedAt,
                    deletedAt: tombstone.deletedAt,
                    sourceDeviceID: tombstone.sourceDeviceID
                ))
            }
            return result
        }
    }

    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry] {
        let idSet = Set(ids)
        return await MainActor.run {
            let words = dataStore.fetch(FetchDescriptor<DictionaryWord>())
            var results: [SyncDictionaryEntry] = []
            var foundIDs = Set<UUID>()
            for word in words where idSet.contains(word.id) {
                foundIDs.insert(word.id)
                results.append(SyncDictionaryEntry(
                    id: word.id,
                    spoken: word.spoken,
                    written: word.written,
                    isSuppressed: word.isSuppressed,
                    updatedAt: max(word.lastSeenAt, word.createdAt),
                    deletedAt: nil,
                    sourceDeviceID: word.syncSourceDeviceID ?? localDeviceID
                ))
            }
            for id in idSet where !foundIDs.contains(id) {
                if let tombstone = tombstoneStore.dictionaryTombstone(for: id) {
                    results.append(SyncDictionaryEntry(
                        id: tombstone.id,
                        spoken: "",
                        written: "",
                        isSuppressed: false,
                        updatedAt: tombstone.deletedAt,
                        deletedAt: tombstone.deletedAt,
                        sourceDeviceID: tombstone.sourceDeviceID
                    ))
                }
            }
            return results
        }
    }

    @MainActor func upsertSyncDictionaryEntries(_ entries: [SyncDictionaryEntry]) async throws {
        if let dictionaryStore {
            while !dictionaryStore.canApplySyncedWords { try await dictionaryStore.flushForSync() }
        }
        guard let ctx = dataStore.context else {
            throw LocalSyncPersistenceError.saveFailed("DataStore context unavailable.")
        }
        try DataStore.saveContext(ctx, operation: "before_sync_dictionary_update")
        let existing = try ctx.fetch(FetchDescriptor<DictionaryWord>())
        var byID: [UUID: DictionaryWord] = [:]
        var bySpokenKey: [String: DictionaryWord] = [:]
        for word in existing {
            byID[word.id] = word
            bySpokenKey[word.spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = word
        }

        var didMutate = false
        func revision(of word: DictionaryWord) -> SyncDictionaryManifestEntry {
            SyncDictionaryManifestEntry(id: word.id, updatedAt: max(word.lastSeenAt, word.createdAt),
                                        deletedAt: nil, sourceDeviceID: word.syncSourceDeviceID ?? localDeviceID)
        }
        @MainActor func removeWord(_ word: DictionaryWord) {
            let key = word.spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if bySpokenKey[key]?.id == word.id { bySpokenKey.removeValue(forKey: key) }
            byID.removeValue(forKey: word.id)
            ctx.delete(word)
            didMutate = true
        }

        do {
            try tombstoneStore.commit({ snapshot in
                for incoming in entries {
                    let current = byID[incoming.id]
                    if let current, SyncDictionaryDiffEngine.compare(incoming.manifestEntry, revision(of: current)) != .orderedDescending {
                        continue
                    }
                    if let tombstone = snapshot.dictionary[incoming.id] {
                        let deleted = SyncDictionaryManifestEntry(id: incoming.id, updatedAt: tombstone.deletedAt,
                                                                  deletedAt: tombstone.deletedAt, sourceDeviceID: tombstone.sourceDeviceID)
                        guard SyncDictionaryDiffEngine.compare(incoming.manifestEntry, deleted) == .orderedDescending else { continue }
                    }

                    if let deletedAt = incoming.deletedAt {
                        if let current { removeWord(current) }
                        snapshot.dictionary[incoming.id] = .init(id: incoming.id, deletedAt: deletedAt, sourceDeviceID: incoming.sourceDeviceID)
                        continue
                    }

                    let spoken = incoming.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                    let written = incoming.written.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !spoken.isEmpty, !written.isEmpty else { continue }
                    let key = spoken.lowercased()

                    if let collider = bySpokenKey[key], collider.id != incoming.id {
                        let other = revision(of: collider)
                        let order = SyncDictionaryDiffEngine.compare(incoming.manifestEntry, other)
                        let incomingWins = order == .orderedDescending || (order == .orderedSame && incoming.id.uuidString > collider.id.uuidString)
                        let retiredID = incomingWins ? collider.id : incoming.id
                        // Outrank the losing revision even when clocks are skewed or revisions tie.
                        let deletedAt = max(incoming.updatedAt, other.updatedAt).addingTimeInterval(0.001)
                        snapshot.dictionary[retiredID] = .init(id: retiredID, deletedAt: deletedAt, sourceDeviceID: localDeviceID)
                        if incomingWins {
                            removeWord(collider)
                        } else {
                            if let current { removeWord(current) }
                            continue
                        }
                    }

                    let word: DictionaryWord
                    if let current {
                        let oldKey = current.spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if bySpokenKey[oldKey]?.id == current.id { bySpokenKey.removeValue(forKey: oldKey) }
                        word = current
                    } else {
                        word = DictionaryWord(id: incoming.id, spoken: spoken, written: written, createdAt: incoming.updatedAt)
                        ctx.insert(word)
                    }
                    word.spoken = spoken
                    word.written = written
                    word.isSuppressed = incoming.isSuppressed
                    word.lastSeenAt = incoming.updatedAt
                    word.syncSourceDeviceID = incoming.sourceDeviceID
                    byID[word.id] = word
                    bySpokenKey[key] = word
                    snapshot.dictionary.removeValue(forKey: incoming.id)
                    didMutate = true
                }
            }) {
                if didMutate { try DataStore.saveContext(ctx, operation: "sync_dictionary_update") }
            }
        } catch {
            ctx.rollback()
            throw error
        }
        if didMutate {
            dictionaryStore?.setup(store: dataStore)
        }
    }

    // MARK: - Helpers

    private func resolveURL(forRelativeOrAbsolutePath path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return rootDirectory.appendingPathComponent(path)
    }
}

/// Manages macOS Resonant's 100% offline, login-free Wi-Fi/AWDL peer-to-peer sync server
/// for paired iPhones, timed QR pairing sessions, and strictly local Mac-offloaded transcription
/// of iPhone-recorded meetings.
@MainActor
@Observable
final class LocalMeetingSyncManager {
    struct PairingSessionViewModel: Sendable, Equatable {
        let payloadURI: String
        let qrDataURL: String?
        let expiresAt: Date
        let serviceName: String
        let directHost: String?
        let directPort: UInt16?
    }

    nonisolated private static let log = Logger(
        subsystem: "com.resonance.resonant",
        category: "LocalMeetingSyncManager"
    )

    // MARK: - Observable State

    private(set) var isRunning: Bool = false
    private(set) var listeningPort: UInt16?
    private(set) var serviceName: String?
    private(set) var pairedPeers: [PairedPeerRecord] = []
    private(set) var activePairing: PairingSessionViewModel?
    private(set) var lastSyncedAt: Date?
    private(set) var lastSyncSummary: String?
    private(set) var lastError: String?
    private(set) var pendingTranscriptionCount: Int = 0
    private(set) var isTranscribingMobileAudio: Bool = false

    // MARK: - Dependencies

    @ObservationIgnored private let settingsManager: SettingsManager
    @ObservationIgnored private let dataStore: DataStore
    @ObservationIgnored private let archiveWriter: ArchiveWriter
    @ObservationIgnored private let feedManager: FeedManager
    @ObservationIgnored private let dictionaryStore: DictionaryStore?
    @ObservationIgnored private let identityStore: SyncIdentityStore
    @ObservationIgnored private let tombstoneStore: LocalMeetingSyncTombstoneStore
    @ObservationIgnored private weak var meetingRecorderManager: MeetingRecorderManager?
    @ObservationIgnored private var server: LocalSyncServer?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var pairingExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptionQueue: [UUID] = []
    @ObservationIgnored private var activeOfflineTranscriptionIDs: Set<UUID> = []
    @ObservationIgnored private var transcriptionWorkerTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var localDeviceIDCache: String = "mac"
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var isStoppedForClear: Bool = false

    private static var isRunningUnderTests: Bool {
        if NSClassFromString("XCTestCase") != nil { return true }
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
    }

    init(
        settingsManager: SettingsManager,
        dataStore: DataStore,
        archiveWriter: ArchiveWriter,
        feedManager: FeedManager,
        dictionaryStore: DictionaryStore? = nil,
        meetingRecorderManager: MeetingRecorderManager? = nil,
        identityStore: SyncIdentityStore? = nil,
        tombstoneStore: LocalMeetingSyncTombstoneStore? = nil
    ) {
        let resolvedIdentityStore = identityStore ?? SyncIdentityStore(
            storage: Self.isRunningUnderTests
                ? InMemorySyncSecretStorage()
                : KeychainSyncSecretStorage()
        )
        let resolvedTombstoneRoot = dataStore.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot
        let resolvedTombstoneStore = tombstoneStore ?? LocalMeetingSyncTombstoneStore(rootDirectory: resolvedTombstoneRoot)
        self.settingsManager = settingsManager
        self.dataStore = dataStore
        self.archiveWriter = archiveWriter
        self.feedManager = feedManager
        self.dictionaryStore = dictionaryStore
        self.meetingRecorderManager = meetingRecorderManager
        self.identityStore = resolvedIdentityStore
        self.tombstoneStore = resolvedTombstoneStore
        self.pairedPeers = resolvedIdentityStore.pairedPeers()
        self.lastSyncedAt = pairedPeers.compactMap(\.lastSyncedAt).max()
        if let identity = try? resolvedIdentityStore.loadOrCreateIdentity(defaultDeviceName: Self.defaultMacName()) {
            self.localDeviceIDCache = identity.deviceID
        }
    }

    func attachMeetingRecorderManager(_ manager: MeetingRecorderManager?) {
        self.meetingRecorderManager = manager
    }

    var localDeviceID: String {
        localDeviceIDCache
    }

    func isActiveOfflineTranscription(meetingID: UUID) -> Bool {
        activeOfflineTranscriptionIDs.contains(meetingID)
    }

    func hasMeetingTombstone(id: UUID) -> Bool {
        tombstoneStore.hasMeetingTombstone(id: id)
    }

    // MARK: - Server Lifecycle

    func syncEnabledState() {
        guard !isStoppedForClear else { return }
        if settingsManager.localPhoneSyncEnabled {
            start()
        } else {
            stop()
        }
    }

    func finishWorkspaceClear() {
        isStoppedForClear = false
    }

    func start() {
        guard settingsManager.localPhoneSyncEnabled, !isStoppedForClear else { return }
        if server?.isRunning == true || startTask != nil { return }

        lifecycleGeneration &+= 1
        let expectedGeneration = lifecycleGeneration

        let adapter = MacMeetingSyncStorageAdapter(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: feedManager,
            dictionaryStore: dictionaryStore,
            tombstoneStore: tombstoneStore,
            localDeviceID: localDeviceIDCache
        ) { [weak self] meetingID in
            guard let self, self.lifecycleGeneration == expectedGeneration else { return }
            self.enqueueRemoteTranscription(meetingID: meetingID)
        }

        let syncServer = LocalSyncServer(
            identityStore: identityStore,
            storage: adapter,
            defaultDeviceName: Self.defaultMacName(),
            port: 0,
            advertiseBonjour: true
        )

        syncServer.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == expectedGeneration, !self.isStoppedForClear else { return }
                self.handleServerStateChange(newState)
            }
        }
        syncServer.onPeerPaired = { [weak self] peer in
            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == expectedGeneration else { return }
                self.pairedPeers = self.identityStore.pairedPeers()
                self.activePairing = nil
                self.pairingExpiryTask?.cancel()
                self.pairingExpiryTask = nil
                self.lastError = nil
                self.lastSyncSummary = "Paired with \(peer.deviceName)."
                self.notifyStateChanged()
            }
        }
        syncServer.onSyncCompleted = { [weak self] summary in
            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == expectedGeneration else { return }
                self.pairedPeers = self.identityStore.pairedPeers()
                self.lastSyncedAt = summary.completedAt
                self.lastError = nil
                let totalChanges = summary.recordsPushed + summary.recordsPulled + summary.dictionaryPushed + summary.dictionaryPulled
                if totalChanges == 0 && summary.audioFilesPushed == 0 && summary.audioFilesPulled == 0 {
                    self.lastSyncSummary = "Up to date with \(summary.peerDeviceName)."
                } else {
                    self.lastSyncSummary = "Synced with \(summary.peerDeviceName) (\(summary.recordsPushed) sent, \(summary.recordsPulled) received)."
                }
                self.scanPendingMobileTranscriptions()
                self.notifyStateChanged()
            }
        }

        let previousDrain = drainTask
        self.server = syncServer
        self.startTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.lifecycleGeneration == expectedGeneration {
                    self.startTask = nil
                }
            }
            await previousDrain?.value
            guard !Task.isCancelled,
                  let self,
                  self.lifecycleGeneration == expectedGeneration,
                  !self.isStoppedForClear else {
                syncServer.stop()
                return
            }
            do {
                _ = try await syncServer.start()
                if Task.isCancelled || self.lifecycleGeneration != expectedGeneration || self.isStoppedForClear {
                    await syncServer.stopAndDrain()
                    return
                }
                self.lastError = nil
                self.scanPendingMobileTranscriptions()
            } catch {
                guard !Task.isCancelled, self.lifecycleGeneration == expectedGeneration else {
                    syncServer.stop()
                    return
                }
                self.isRunning = false
                self.lastError = error.localizedDescription
                self.notifyStateChanged()
            }
        }
    }

    func stop() {
        lifecycleGeneration &+= 1
        let pendingStart = startTask
        let worker = transcriptionWorkerTask
        let stoppedServer = server
        pendingStart?.cancel()
        worker?.cancel()
        stoppedServer?.stop()
        startTask = nil
        transcriptionWorkerTask = nil
        server = nil
        retryTask?.cancel()
        retryTask = nil
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
        transcriptionQueue.removeAll()
        pendingTranscriptionCount = 0
        isTranscribingMobileAudio = false
        activePairing = nil
        isRunning = false
        listeningPort = nil
        serviceName = nil

        if pendingStart != nil || worker != nil || stoppedServer != nil {
            let previousDrain = drainTask
            drainTask = Task {
                await previousDrain?.value
                await pendingStart?.value
                await stoppedServer?.stopAndDrain()
                await worker?.value
            }
        }
        notifyStateChanged()
    }

    /// Includes work cancelled by a preceding disable, even if its listener has already closed.
    func stopAndDrain(forWorkspaceClear: Bool = false) async {
        if forWorkspaceClear { isStoppedForClear = true }
        stop()
        let pending = drainTask
        await pending?.value
        if drainTask == pending { drainTask = nil }
    }

    // MARK: - Pairing & Peers

    @discardableResult
    func startPairingSession(ttl: TimeInterval = 300) async throws -> PairingSessionViewModel {
        if !settingsManager.localPhoneSyncEnabled {
            settingsManager.localPhoneSyncEnabled = true
        }
        if server == nil || server?.isRunning == false {
            start()
            if let startTask {
                await startTask.value
            }
        }
        guard let server, server.isRunning else {
            throw SyncTransferError.connectionFailed("Local sync server could not be started.")
        }

        let directHost = LocalMeetingSyncQRCode.preferredLocalIPv4Address()
        let payload = try server.startPairingSession(ttl: ttl, directHost: directHost)
        let uri = payload.toURIString()
        let qrDataURL = LocalMeetingSyncQRCode.pngDataURL(for: uri)
        let model = PairingSessionViewModel(
            payloadURI: uri,
            qrDataURL: qrDataURL,
            expiresAt: payload.expiresAt,
            serviceName: payload.serviceName,
            directHost: payload.directHost,
            directPort: payload.directPort
        )
        activePairing = model
        lastError = nil

        pairingExpiryTask?.cancel()
        pairingExpiryTask = Task { @MainActor [weak self] in
            let waitSeconds = max(1, payload.expiresAt.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard !Task.isCancelled, let self else { return }
            if self.activePairing?.expiresAt == payload.expiresAt {
                self.activePairing = nil
                self.server?.cancelPairingSession()
                self.notifyStateChanged()
            }
        }

        notifyStateChanged()
        return model
    }

    func cancelPairingSession() {
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
        server?.cancelPairingSession()
        activePairing = nil
        notifyStateChanged()
    }

    func unpairDevice(deviceID: String) {
        do {
            try identityStore.removePairedPeer(deviceID: deviceID)
            server?.disconnectPeer(deviceID: deviceID)
            pairedPeers = identityStore.pairedPeers()
            lastError = nil
            notifyStateChanged()
        } catch {
            lastError = error.localizedDescription
            notifyStateChanged()
        }
    }

    var commitMeetingDeletions: MeetingDeletionCommit {
        let deviceID = localDeviceIDCache
        return { [tombstoneStore] ids, save in
            try tombstoneStore.recordBatchDeletions(meetingIDs: ids, dictionaryIDs: [], sourceDeviceID: deviceID, savingRows: save)
        }
    }

    func recordDeletedDictionaryWords(_ ids: [UUID]) throws {
        do {
            try tombstoneStore.recordBatchDeletions(meetingIDs: [], dictionaryIDs: ids, sourceDeviceID: localDeviceIDCache)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    func commitWorkspaceClear(meetingIDs: [UUID], dictionaryIDs: [UUID], savingRows: () throws -> Void) throws {
        do {
            try tombstoneStore.recordBatchDeletions(meetingIDs: meetingIDs, dictionaryIDs: dictionaryIDs,
                                                    sourceDeviceID: localDeviceIDCache, savingRows: savingRows)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    func clearTombstonesForWorkspaceReset() {
        tombstoneStore.clear()
    }

    // MARK: - Strictly Local Mac-Offloaded Transcription for iPhone Recordings

    func enqueueRemoteTranscription(meetingID: UUID) {
        guard !isStoppedForClear, settingsManager.localPhoneSyncEnabled, !transcriptionQueue.contains(meetingID) else { return }
        transcriptionQueue.append(meetingID)
        pendingTranscriptionCount = transcriptionQueue.count
        notifyStateChanged()
        startTranscriptionWorkerIfNeeded()
    }

    private func scanPendingMobileTranscriptions() {
        let meetings = dataStore.fetch(FetchDescriptor<MeetingEntry>())
        for meeting in meetings where meeting.needsRemoteTranscription == true && meeting.syncDeletedAt == nil {
            guard let audioPath = meeting.audioPath, !audioPath.isEmpty else { continue }
            let url = audioPath.hasPrefix("/")
                ? URL(fileURLWithPath: audioPath)
                : AppSupportPaths.resonantRoot().appendingPathComponent(audioPath)
            if FileManager.default.fileExists(atPath: url.path) {
                enqueueRemoteTranscription(meetingID: meeting.id)
            }
        }
    }

    private func startTranscriptionWorkerIfNeeded() {
        guard transcriptionWorkerTask == nil else { return }
        transcriptionWorkerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var deferredIDs: [UUID] = []
            defer {
                self.isTranscribingMobileAudio = false
                self.transcriptionWorkerTask = nil
                self.pendingTranscriptionCount = self.transcriptionQueue.count + deferredIDs.count
                if !Task.isCancelled, !deferredIDs.isEmpty {
                    self.scheduleTranscriptionRetry(for: deferredIDs)
                }
                self.notifyStateChanged()
            }

            while !Task.isCancelled, !self.transcriptionQueue.isEmpty {
                let meetingID = self.transcriptionQueue.removeFirst()
                self.pendingTranscriptionCount = self.transcriptionQueue.count + deferredIDs.count + 1
                self.isTranscribingMobileAudio = true
                self.notifyStateChanged()

                let outcome = await self.transcribeMobileMeeting(id: meetingID)
                if outcome == .retryLater {
                    deferredIDs.append(meetingID)
                }
            }
        }
    }

    private func scheduleTranscriptionRetry(for ids: [UUID]) {
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            for id in ids {
                self.enqueueRemoteTranscription(meetingID: id)
            }
        }
    }

    private enum TranscriptionOutcome {
        case completed
        case skipped
        case retryLater
    }

    private func transcribeMobileMeeting(id: UUID) async -> TranscriptionOutcome {
        guard let manager = meetingRecorderManager else {
            lastError = "Meeting transcription engine is starting up; iPhone audio will retry shortly."
            return .retryLater
        }
        guard let entry = dataStore.meetingEntry(id: id),
              entry.needsRemoteTranscription == true,
              let audioPath = entry.audioPath,
              !audioPath.isEmpty else {
            return .skipped
        }

        let audioURL = audioPath.hasPrefix("/")
            ? URL(fileURLWithPath: audioPath)
            : AppSupportPaths.resonantRoot().appendingPathComponent(audioPath)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return .skipped
        }

        let input = MobileTranscriptionInput(updatedAt: entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt,
                                             sourceDeviceID: entry.sourceDeviceID, audioPath: audioPath,
                                             expectedSHA256: entry.expectedAudioSHA256)
        if let expected = input.expectedSHA256 {
            let hash = await Task.detached(priority: .utility) {
                try? SyncMeetingRecord.sha256Hex(fileAt: audioURL).sha256
            }.value
            guard hash == expected, input.matches(entry) else { return .retryLater }
        }
        let captureContext = MeetingCaptureContext(
            calendarEventID: entry.calendarEventID,
            scheduledStartAt: entry.scheduledStartAt ?? entry.startedAt,
            scheduledEndAt: entry.scheduledEndAt ?? entry.endedAt,
            organizerName: entry.organizerName,
            attendeeNames: entry.attendeeNames,
            attendeeEmails: entry.attendeeEmails,
            conferencingURL: entry.conferencingURL,
            calendarName: entry.calendarName,
            title: entry.customTitle,
            recordingOrigin: .importedAudio
        )

        Self.log.info("Starting strictly local Mac transcription for synced iPhone meeting \(id.uuidString)")
        activeOfflineTranscriptionIDs.insert(id)
        defer { activeOfflineTranscriptionIDs.remove(id) }

        let ok = await manager.importAudioFile(
            url: audioURL,
            captureContext: captureContext,
            meetingID: entry.id,
            initialLiveNotes: entry.userNotes ?? "",
            initialPostMeetingNotes: entry.postMeetingNotes ?? "",
            localOnly: true,
            mobileInput: input
        )

        // If the meeting was deleted or tombstoned while transcription ran, abort cleanly
        // and remove any orphaned staging audio rather than resurrecting it.
        if tombstoneStore.hasMeetingTombstone(id: id) || dataStore.meetingEntry(id: id) == nil {
            if audioPath.hasPrefix("local-sync-audio/") {
                try? FileManager.default.removeItem(at: audioURL)
            }
            return .skipped
        }

        guard let updated = dataStore.meetingEntry(id: id), updated.syncDeletedAt == nil else {
            return .skipped
        }

        if ok {
            // Completion has already committed the row for this input revision.
            guard updated.needsRemoteTranscription != true else {
                return .retryLater
            }
            feedManager.record(updated)
            if audioPath.hasPrefix("local-sync-audio/"), updated.audioPath != audioPath {
                try? FileManager.default.removeItem(at: audioURL)
            }

            lastError = nil
            lastSyncSummary = "Transcribed “\(updated.displayTitle)” from iPhone."
            Self.log.info("Completed strictly local Mac transcription for iPhone meeting \(id.uuidString)")
            return .completed
        } else {
            // If a newer sync already supplied a completed transcript, skip without touching newer files.
            if updated.needsRemoteTranscription != true {
                return .skipped
            }
            lastError = "iPhone recording transcription is waiting (Mac busy, revision superseded, or no local speech model downloaded). Will retry automatically."
            Self.log.warning("Deferred Mac-local transcription for iPhone meeting \(id.uuidString); will retry.")
            return .retryLater
        }
    }

    // MARK: - Helpers

    private func handleServerStateChange(_ newState: LocalSyncServerState) {
        switch newState {
        case .stopped:
            isRunning = false
            listeningPort = nil
            serviceName = nil
        case .starting:
            isRunning = false
        case .listening(let port, let name):
            isRunning = true
            listeningPort = port
            serviceName = name
            lastError = nil
        case .failed(let message):
            isRunning = false
            lastError = message
        }
        notifyStateChanged()
    }

    private func notifyStateChanged() {
        NotificationCenter.default.post(name: .localSyncStateChanged, object: nil)
    }

    private static func defaultMacName() -> String {
        Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Resonant Mac"
    }
}
