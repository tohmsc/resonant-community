import AVFoundation
import Foundation
import Observation
import ResonantSync

/// One atomic index commits meeting metadata, transcript filenames, verified media and expected digests.
/// Reads the legacy split indexes and transcript sidecars until the next successful commit.
@MainActor
@Observable
final class MobileMeetingStore {
    struct StorageStats: Equatable, Sendable {
        let activeMeetingCount: Int
        let pendingTranscriptionCount: Int
        let totalAudioBytes: Int64
        let activeDictionaryCount: Int

        var formattedAudioSize: String {
            ByteCountFormatter.string(fromByteCount: totalAudioBytes, countStyle: .file)
        }
    }

    struct VerifiedLocalAudio: Codable, Equatable, Sendable {
        let fileName: String
        let byteCount: Int64
        let sha256: String
    }

    private struct MeetingIndex: Codable {
        let transcriptFiles: [UUID: String]?
        let records: [UUID: SyncMeetingRecord]
        let media: [UUID: VerifiedLocalAudio]
        let expectedSHA256: [UUID: String]
    }

    private(set) var recordsByID: [UUID: SyncMeetingRecord] = [:]
    private(set) var verifiedAudioByID: [UUID: VerifiedLocalAudio] = [:]
    /// Expected audio SHA-256 from the winning remote revision, tracked separately from
    /// `verifiedAudioByID` so `finalizeReceivedAudio` can verify integrity against the live revision.
    private(set) var expectedAudioSHA256ByID: [UUID: String] = [:]
    private(set) var dictionaryEntriesByID: [UUID: SyncDictionaryEntry] = [:]
    private let rootDirectory: URL
    private let indexURL: URL
    private let mediaIndexURL: URL
    private let dictionaryIndexURL: URL
    @ObservationIgnored private var needsIndexReload = false
    @ObservationIgnored private var transcriptFiles: [UUID: String] = [:]
    private let transcriptsDirectory: URL
    private let audioDirectory: URL
    private let stagingDirectory: URL

    init(rootDirectory: URL? = nil) {
        let base: URL
        if let rootDirectory {
            base = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            base = appSupport.appendingPathComponent("ResonantMobile", isDirectory: true)
        }
        self.rootDirectory = base
        self.indexURL = base.appendingPathComponent("meetings-index.json")
        self.mediaIndexURL = base.appendingPathComponent("local-media-index.json")
        self.dictionaryIndexURL = base.appendingPathComponent("dictionary-index.json")
        self.transcriptsDirectory = base.appendingPathComponent("transcripts", isDirectory: true)
        self.audioDirectory = base.appendingPathComponent("audio", isDirectory: true)
        self.stagingDirectory = base.appendingPathComponent("staging", isDirectory: true)

        try? createDirectories()
        do { try loadFromDisk() } catch { needsIndexReload = true }
        loadDictionaryFromDisk()
    }

    var activeMeetings: [SyncMeetingRecord] {
        recordsByID.values
            .filter { !$0.isDeleted }
            .sorted { $0.startedAt > $1.startedAt }
    }

    var activeDictionaryEntries: [SyncDictionaryEntry] {
        dictionaryEntriesByID.values
            .filter { !$0.isDeleted && !$0.isSuppressed }
            .sorted { $0.spoken.localizedCaseInsensitiveCompare($1.spoken) == .orderedAscending }
    }

    var stats: StorageStats {
        let active = activeMeetings
        let pending = active.filter { $0.needsTranscription }.count
        let bytes = active.reduce(Int64(0)) { total, meeting in
            total + (verifiedAudioByID[meeting.id]?.byteCount ?? 0)
        }
        return StorageStats(
            activeMeetingCount: active.count,
            pendingTranscriptionCount: pending,
            totalAudioBytes: bytes,
            activeDictionaryCount: activeDictionaryEntries.count
        )
    }

    func meeting(id: UUID) -> SyncMeetingRecord? {
        recordsByID[id]
    }

    func transcriptText(for id: UUID) -> String? {
        recordsByID[id]?.transcriptMarkdown
    }

    func audioURL(for id: UUID) -> URL? {
        guard let media = verifiedAudioByID[id] else {
            return nil
        }
        let safeName = URL(fileURLWithPath: media.fileName).lastPathComponent
        let url = audioDirectory.appendingPathComponent(safeName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    fileprivate func transferableAudio(for id: UUID) -> VerifiedLocalAudio? {
        guard let media = verifiedAudioByID[id], audioURL(for: id) != nil else { return nil }
        if let expected = expectedAudioSHA256ByID[id], expected != media.sha256.lowercased() { return nil }
        return media
    }

    /// Saves a newly recorded Room Mode meeting with `needsTranscription = true`.
    /// Propagates disk/indexing failures so recordings are never silently lost.
    @discardableResult
    func saveRecordedMeeting(
        id: UUID = UUID(),
        title: String?,
        startedAt: Date,
        endedAt: Date,
        durationSeconds: Double,
        liveNotes: String,
        recordingURL: URL,
        calendarEventID: String? = nil,
        organizerName: String? = nil,
        attendeeNames: [String] = [],
        attendeeEmails: [String] = [],
        sourceDeviceID: String
    ) throws -> SyncMeetingRecord {
        try ensureIndexLoaded()
        try createDirectories()
        let ext = recordingURL.pathExtension.isEmpty ? "m4a" : recordingURL.pathExtension.lowercased()
        let fileName = "\(id.uuidString).\(ext)"
        let destination = audioDirectory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: recordingURL, to: destination)
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: destination) }
        }

        let (sha256, byteCount) = try SyncMeetingRecord.sha256Hex(fileAt: destination)
        let cleanedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedNotes = liveNotes.trimmingCharacters(in: .whitespacesAndNewlines)

        let record = SyncMeetingRecord(
            id: id,
            title: (cleanedTitle?.isEmpty == false) ? cleanedTitle : "In-Person Meeting",
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: durationSeconds,
            wordCount: 0,
            detectedApp: nil,
            recordingOrigin: "manual",
            userNotes: cleanedNotes.isEmpty ? nil : liveNotes,
            postMeetingNotes: nil,
            summary: nil,
            enhancedNotes: nil,
            distilledSummary: nil,
            transcriptMarkdown: nil,
            calendarEventID: calendarEventID,
            scheduledStartAt: calendarEventID != nil ? startedAt : nil,
            scheduledEndAt: calendarEventID != nil ? endedAt : nil,
            organizerName: organizerName,
            attendeeNames: attendeeNames,
            attendeeEmails: attendeeEmails,
            speakerAliases: [:],
            isPinned: false,
            audioFileName: fileName,
            audioByteCount: byteCount,
            audioSHA256: sha256,
            needsTranscription: true,
            syncUpdatedAt: Date(),
            syncDeletedAt: nil,
            sourceDeviceID: sourceDeviceID
        )

        var nextRecords = recordsByID
        var nextMedia = verifiedAudioByID
        nextRecords[id] = record
        nextMedia[id] = VerifiedLocalAudio(fileName: fileName, byteCount: byteCount, sha256: sha256)
        var expected = expectedAudioSHA256ByID
        expected[id] = sha256.lowercased()
        try commit(records: nextRecords, media: nextMedia, expected: expected)
        committed = true
        try? FileManager.default.removeItem(at: recordingURL)
        return record
    }

    /// Imports an external audio file (`.m4a`, `.wav`, `.mp3`, `.caf`) into local storage
    /// and flags it for Mac-offloaded transcription on next sync.
    @discardableResult
    func importAudioFile(from sourceURL: URL, sourceDeviceID: String) async throws -> SyncMeetingRecord {
        try ensureIndexLoaded()
        try createDirectories()
        let id = UUID()
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension.lowercased()
        let fileName = "\(id.uuidString).\(ext)"
        let destination = audioDirectory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: destination) }
        }

        let asset = AVURLAsset(url: destination)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        let (sha256, byteCount) = try SyncMeetingRecord.sha256Hex(fileAt: destination)

        let title = sourceURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()

        let record = SyncMeetingRecord(
            id: id,
            title: title.isEmpty ? "Imported Audio" : title,
            startedAt: now,
            endedAt: now.addingTimeInterval(safeDuration),
            durationSeconds: safeDuration,
            wordCount: 0,
            detectedApp: nil,
            recordingOrigin: "importedAudio",
            userNotes: nil,
            postMeetingNotes: nil,
            summary: nil,
            enhancedNotes: nil,
            distilledSummary: nil,
            transcriptMarkdown: nil,
            audioFileName: fileName,
            audioByteCount: byteCount,
            audioSHA256: sha256,
            needsTranscription: true,
            syncUpdatedAt: now,
            syncDeletedAt: nil,
            sourceDeviceID: sourceDeviceID
        )
        var nextRecords = recordsByID
        var nextMedia = verifiedAudioByID
        nextRecords[id] = record
        nextMedia[id] = VerifiedLocalAudio(fileName: fileName, byteCount: byteCount, sha256: sha256)
        var expected = expectedAudioSHA256ByID
        expected[id] = sha256.lowercased()
        try commit(records: nextRecords, media: nextMedia, expected: expected)
        committed = true
        return record
    }

    /// Updates editable fields on a meeting and bumps `syncUpdatedAt` for two-way sync.
    /// Persists the index to disk BEFORE updating in-memory state so UI never reports "Saved" on failure.
    func updateMeeting(
        id: UUID,
        title: String?,
        userNotes: String?,
        postMeetingNotes: String?,
        sourceDeviceID: String
    ) throws {
        try ensureIndexLoaded()
        guard var updated = recordsByID[id] else { return }
        let cleanedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.title = (cleanedTitle?.isEmpty == false) ? cleanedTitle : updated.title
        let cleanedUser = userNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.userNotes = (cleanedUser?.isEmpty == false) ? userNotes : nil
        let cleanedPost = postMeetingNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.postMeetingNotes = (cleanedPost?.isEmpty == false) ? postMeetingNotes : nil
        updated.syncUpdatedAt = Date()
        updated.sourceDeviceID = sourceDeviceID

        var nextRecords = recordsByID
        nextRecords[id] = updated
        try commit(records: nextRecords, media: verifiedAudioByID, expected: expectedAudioSHA256ByID)
    }

    /// Soft-deletes a meeting by recording a tombstone (`syncDeletedAt`) so deletion syncs to Mac.
    /// Persists the tombstone and media index BEFORE committing in-memory state or removing local files.
    func deleteMeeting(id: UUID, sourceDeviceID: String) throws {
        try ensureIndexLoaded()
        guard var updated = recordsByID[id] else { return }
        let now = Date()
        updated.syncDeletedAt = now
        updated.syncUpdatedAt = now
        updated.sourceDeviceID = sourceDeviceID
        updated.transcriptMarkdown = nil
        updated.needsTranscription = false
        updated.audioFileName = nil
        updated.audioByteCount = nil
        updated.audioSHA256 = nil

        var nextRecords = recordsByID
        var nextMedia = verifiedAudioByID
        let removedMedia = nextMedia.removeValue(forKey: id)
        nextRecords[id] = updated

        var expected = expectedAudioSHA256ByID
        expected.removeValue(forKey: id)
        try commit(records: nextRecords, media: nextMedia, expected: expected)
        deleteAudioFile(removedMedia)
    }

    /// Returns a `Sendable` adapter bridging this store to `ResonantSync`.
    func makeSyncAdapter() -> MobileMeetingSyncAdapter {
        MobileMeetingSyncAdapter(
            store: self,
            stagingDirectory: stagingDirectory
        )
    }

    // MARK: - Internal Sync Mutations (Commit-Time LWW & Durable Persistence Before Publish)

    fileprivate func applySyncedRecords(_ incoming: [SyncMeetingRecord]) throws {
        try ensureIndexLoaded()
        try createDirectories()
        var nextRecords = recordsByID
        var nextMedia = verifiedAudioByID
        var nextExpectedSHA = expectedAudioSHA256ByID
        var mediaFilesToDeleteAfterPersist: [VerifiedLocalAudio] = []

        for var record in incoming {
            // Commit-time LWW check: never overwrite a newer local edit or recording.
            if let existing = nextRecords[record.id],
               SyncDiffEngine.compare(record.manifestEntry, existing.manifestEntry) != .orderedDescending {
                continue
            }

            if record.isDeleted {
                record.transcriptMarkdown = nil
                record.audioFileName = nil
                record.audioByteCount = nil
                record.audioSHA256 = nil
                nextRecords[record.id] = record
                if let removed = nextMedia.removeValue(forKey: record.id) {
                    mediaFilesToDeleteAfterPersist.append(removed)
                }
                nextExpectedSHA.removeValue(forKey: record.id)
                continue
            }

            nextExpectedSHA[record.id] = record.audioSHA256?.lowercased()
            if record.audioOmittedByPolicy, let verified = nextMedia[record.id] {
                nextExpectedSHA[record.id] = verified.sha256.lowercased()
                record.audioOmittedByPolicy = false
            }

            // Preserve verified local audio metadata independently of remote metadata updates
            // (e.g., if Mac disabled "Save Audio", the phone keeps access to its own recording!).
            if let verified = nextMedia[record.id] {
                record.audioFileName = verified.fileName
                record.audioByteCount = verified.byteCount
                record.audioSHA256 = verified.sha256
            } else {
                // Do not advertise an unverified remote hash until actual audio bytes are finalized.
                record.audioFileName = nil
                record.audioByteCount = nil
                record.audioSHA256 = nil
            }
            nextRecords[record.id] = record
        }

        try commit(records: nextRecords, media: nextMedia, expected: nextExpectedSHA)
        for media in mediaFilesToDeleteAfterPersist {
            deleteAudioFile(media)
        }
    }

    fileprivate func installAudio(
        id: UUID, tempURL: URL, fileName: String, sha256: String, byteCount: Int64,
        revision: SyncAudioTransferRevision?
    ) throws {
        try ensureIndexLoaded()
        guard var record = recordsByID[id], !record.isDeleted else {
            throw SyncTransferError.protocolViolation("Meeting was removed during audio transfer.")
        }
        let expected = expectedAudioSHA256ByID[id]
        let matches = revision?.matches(live: record.manifestEntry, expectedSHA256: expected, receivedSHA256: sha256)
            ?? (expected == sha256)
        guard matches else {
            throw SyncTransferError.protocolViolation("Meeting audio changed during transfer.")
        }
        let ext = URL(fileURLWithPath: fileName).pathExtension
        let destination = audioDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext.isEmpty ? "m4a" : ext)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        let previous = audioURL(for: id)
        let name = destination.lastPathComponent
        record.audioFileName = name
        record.audioSHA256 = sha256
        record.audioByteCount = byteCount
        record.audioOmittedByPolicy = false
        var records = recordsByID
        var media = verifiedAudioByID
        var hashes = expectedAudioSHA256ByID
        records[id] = record
        media[id] = VerifiedLocalAudio(fileName: name, byteCount: byteCount, sha256: sha256)
        hashes[id] = sha256
        do {
            try commit(records: records, media: media, expected: hashes)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }

    fileprivate func applySyncedDictionaryEntries(_ incoming: [SyncDictionaryEntry]) throws {
        var nextDict = dictionaryEntriesByID
        for entry in incoming {
            if let existing = nextDict[entry.id],
               SyncDictionaryDiffEngine.compare(entry.manifestEntry, existing.manifestEntry) != .orderedDescending {
                continue
            }
            nextDict[entry.id] = entry
        }
        try persistDictionaryIndex(entries: nextDict)
        dictionaryEntriesByID = nextDict
    }

    // MARK: - Persistence Helpers

    private func createDirectories() throws {
        let fm = FileManager.default
        for dir in [rootDirectory, transcriptsDirectory, audioDirectory, stagingDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func deleteAudioFile(_ media: VerifiedLocalAudio?) {
        guard let media else { return }
        let name = URL(fileURLWithPath: media.fileName).lastPathComponent
        try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(name))
    }

    fileprivate func ensureIndexLoaded() throws {
        if needsIndexReload {
            try loadFromDisk()
            needsIndexReload = false
        }
    }

    private func loadFromDisk() throws {
        let data: Data
        do {
            data = try Data(contentsOf: indexURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile && !needsIndexReload {
            return
        }
        if let index = try? SyncJSONCodec.decode(MeetingIndex.self, from: data) {
            let names = (index.transcriptFiles ?? [:]).mapValues { URL(fileURLWithPath: $0).lastPathComponent }
            var records = index.records
            for (id, name) in names {
                let file = transcriptsDirectory.appendingPathComponent(name)
                records[id]?.transcriptMarkdown = try String(contentsOf: file, encoding: .utf8)
            }
            transcriptFiles = names
            recordsByID = records
            verifiedAudioByID = index.media
            expectedAudioSHA256ByID = index.expectedSHA256
            return
        }
        let decoded = try SyncJSONCodec.decode([SyncMeetingRecord].self, from: data)
        var map: [UUID: SyncMeetingRecord] = [:]
        for var record in decoded {
            if record.transcriptMarkdown == nil && !record.isDeleted {
                let mdURL = transcriptsDirectory.appendingPathComponent("\(record.id.uuidString).md")
                do {
                    record.transcriptMarkdown = try String(contentsOf: mdURL, encoding: .utf8)
                    transcriptFiles[record.id] = mdURL.lastPathComponent
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    // Legacy records with no transcript had no sidecar.
                }
            }
            map[record.id] = record
        }
        recordsByID = map
        loadMediaIndexFromDisk()
        expectedAudioSHA256ByID = map.compactMapValues { $0.audioSHA256?.lowercased() }
    }

    private func loadMediaIndexFromDisk() {
        if let data = try? Data(contentsOf: mediaIndexURL),
           let decoded = try? SyncJSONCodec.decode([UUID: VerifiedLocalAudio].self, from: data) {
            verifiedAudioByID = decoded
            return
        }
        // Migrate legacy records whose audioFileName exists on disk
        for record in recordsByID.values where !record.isDeleted {
            if let fileName = record.audioFileName,
               let sha = record.audioSHA256,
               let byteCount = record.audioByteCount {
                let safe = URL(fileURLWithPath: fileName).lastPathComponent
                let url = audioDirectory.appendingPathComponent(safe)
                if FileManager.default.fileExists(atPath: url.path) {
                    verifiedAudioByID[record.id] = VerifiedLocalAudio(
                        fileName: safe,
                        byteCount: byteCount,
                        sha256: sha
                    )
                }
            }
        }
    }

    private func loadDictionaryFromDisk() {
        guard let data = try? Data(contentsOf: dictionaryIndexURL),
              let decoded = try? SyncJSONCodec.decode([SyncDictionaryEntry].self, from: data) else {
            return
        }
        dictionaryEntriesByID = Dictionary(
            decoded.map { ($0.id, $0) },
            uniquingKeysWith: { a, b in
                SyncDictionaryDiffEngine.compare(a.manifestEntry, b.manifestEntry) == .orderedDescending ? a : b
            }
        )
        SharedDictionaryCache.shared.saveEntries(Array(dictionaryEntriesByID.values))
    }

    private func commit(records: [UUID: SyncMeetingRecord], media: [UUID: VerifiedLocalAudio], expected: [UUID: String]) throws {
        try createDirectories()
        var compact = records
        var nextFiles: [UUID: String] = [:]
        var created: [URL] = []
        do {
            for (id, record) in records {
                guard let markdown = record.transcriptMarkdown, !markdown.isEmpty else { continue }
                if let existing = transcriptFiles[id], recordsByID[id]?.transcriptMarkdown == markdown {
                    nextFiles[id] = existing
                } else {
                    let file = transcriptsDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("md")
                    try Data(markdown.utf8).write(to: file, options: .atomic)
                    created.append(file)
                    nextFiles[id] = file.lastPathComponent
                }
                compact[id]?.transcriptMarkdown = nil
            }
            let index = MeetingIndex(transcriptFiles: nextFiles, records: compact, media: media, expectedSHA256: expected)
            try SyncJSONCodec.encode(index).write(to: indexURL, options: .atomic)
        } catch {
            for file in created { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        for (id, name) in transcriptFiles where nextFiles[id] != name {
            try? FileManager.default.removeItem(at: transcriptsDirectory.appendingPathComponent(name))
        }
        transcriptFiles = nextFiles
        recordsByID = records
        verifiedAudioByID = media
        expectedAudioSHA256ByID = expected
    }

    private func persistDictionaryIndex(entries: [UUID: SyncDictionaryEntry]) throws {
        try createDirectories()
        let all = Array(entries.values)
        let data = try SyncJSONCodec.encode(all)
        try data.write(to: dictionaryIndexURL, options: .atomic)
        SharedDictionaryCache.shared.saveEntries(all)
    }
}

/// `Sendable` adapter forwarding `LocalSyncStorageAdapter` calls to `MobileMeetingStore`.
final class MobileMeetingSyncAdapter: LocalSyncStorageAdapter, @unchecked Sendable {
    private let store: MobileMeetingStore
    private let stagingDirectory: URL

    init(store: MobileMeetingStore, stagingDirectory: URL) {
        self.store = store
        self.stagingDirectory = stagingDirectory
    }

    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        let entries: [SyncManifestEntry] = try await MainActor.run {
            try store.ensureIndexLoaded()
            return store.recordsByID.values.map { record in
                let verified = store.transferableAudio(for: record.id)
                return SyncManifestEntry(
                    id: record.id,
                    syncUpdatedAt: record.syncUpdatedAt,
                    syncDeletedAt: record.syncDeletedAt,
                    sourceDeviceID: record.sourceDeviceID,
                    audioFileName: verified?.fileName,
                    audioByteCount: verified?.byteCount,
                    audioSHA256: verified?.sha256,
                    needsTranscription: record.needsTranscription,
                    audioOmittedByPolicy: record.audioOmittedByPolicy && verified == nil
                )
            }
        }
        return SyncManifest(deviceID: deviceID, deviceName: deviceName, entries: entries)
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] {
        try await MainActor.run {
            try store.ensureIndexLoaded()
            return ids.compactMap { id in
                guard var record = store.meeting(id: id) else { return nil }
                let verified = store.transferableAudio(for: id)
                if verified != nil { record.audioOmittedByPolicy = false }
                record.audioFileName = verified?.fileName
                record.audioByteCount = verified?.byteCount
                record.audioSHA256 = verified?.sha256 ?? store.expectedAudioSHA256ByID[id]
                return record
            }
        }
    }

    func upsertSyncRecords(_ records: [SyncMeetingRecord]) async throws {
        try await MainActor.run {
            try store.applySyncedRecords(records)
        }
    }

    func audioFileURL(forMeetingID id: UUID) async throws -> URL? {
        await MainActor.run {
            store.audioURL(for: id)
        }
    }

    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: fileName).pathExtension
        let safeExt = ext.isEmpty ? "m4a" : ext
        return stagingDirectory.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).\(safeExt)")
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID,
        tempURL: URL,
        fileName: String,
        expectedSHA256: String,
        byteCount: Int64
    ) async throws {
        try await store.installAudio(id: id, tempURL: tempURL, fileName: fileName,
                                     sha256: expectedSHA256.lowercased(), byteCount: byteCount, revision: nil)
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String,
        byteCount: Int64, revision: SyncAudioTransferRevision
    ) async throws {
        try await store.installAudio(id: id, tempURL: tempURL, fileName: fileName,
                                     sha256: expectedSHA256.lowercased(), byteCount: byteCount, revision: revision)
    }

    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry] {
        await MainActor.run {
            store.dictionaryEntriesByID.values.map(\.manifestEntry)
        }
    }

    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry] {
        await MainActor.run {
            ids.compactMap { store.dictionaryEntriesByID[$0] }
        }
    }

    func upsertSyncDictionaryEntries(_ entries: [SyncDictionaryEntry]) async throws {
        try await MainActor.run {
            try store.applySyncedDictionaryEntries(entries)
        }
    }
}
