import Foundation
import os

/// Disk-backed index mapping each Resonant meeting UUID to its Apple Notes ID and
/// last-synced content fingerprint so incremental syncs stay fast and duplicate-free.
actor AppleNotesSyncStore {

    nonisolated private static let logger = Logger(
        subsystem: "com.resonance.resonant",
        category: "AppleNotesSyncStore"
    )

    struct Record: Codable, Sendable, Equatable {
        let meetingID: UUID
        let appleNoteID: String
        let folderName: String
        let accountName: String
        let contentHash: String
        let syncedAt: Date
    }

    struct Snapshot: Sendable, Equatable {
        let records: [UUID: Record]
        let lastFullSyncAt: Date?
    }

    private struct StateFile: Codable, Sendable {
        var version: Int = 1
        var lastFullSyncAt: Date?
        var records: [String: Record] = [:]
    }

    private let fileURL: URL
    private var records: [UUID: Record]
    private var lastFullSyncAt: Date?

    init(fileURL: URL = AppleNotesSyncStore.defaultFileURL()) {
        self.fileURL = fileURL
        let loaded = Self.load(from: fileURL)
        self.records = loaded.records
        self.lastFullSyncAt = loaded.lastFullSyncAt
    }

    func snapshot() -> Snapshot {
        Snapshot(records: records, lastFullSyncAt: lastFullSyncAt)
    }

    func record(for meetingID: UUID) -> Record? {
        records[meetingID]
    }

    func upsert(_ record: Record) {
        records[record.meetingID] = record
        persist()
    }

    func remove(meetingID: UUID) {
        guard records.removeValue(forKey: meetingID) != nil else { return }
        persist()
    }

    func setLastFullSyncAt(_ date: Date) {
        lastFullSyncAt = date
        persist()
    }

    func reset() {
        records.removeAll()
        lastFullSyncAt = nil
        persist()
    }

    // MARK: - Persistence

    private func persist() {
        let state = StateFile(
            version: 1,
            lastFullSyncAt: lastFullSyncAt,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.key.uuidString, $0.value) })
        )
        let url = fileURL
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let tempURL = url.appendingPathExtension("tmp")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try data.write(to: tempURL, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: url)
            }
        } catch {
            Self.logger.error("Apple Notes sync store persist failed: \(error.localizedDescription)")
        }
    }

    nonisolated private static func load(from url: URL) -> Snapshot {
        guard let data = try? Data(contentsOf: url) else {
            return Snapshot(records: [:], lastFullSyncAt: nil)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let decoded = try decoder.decode(StateFile.self, from: data)
            var mapped: [UUID: Record] = [:]
            mapped.reserveCapacity(decoded.records.count)
            for (key, value) in decoded.records {
                if let uuid = UUID(uuidString: key) {
                    mapped[uuid] = value
                } else {
                    mapped[value.meetingID] = value
                }
            }
            return Snapshot(records: mapped, lastFullSyncAt: decoded.lastFullSyncAt)
        } catch {
            logger.warning("Apple Notes sync store load failed: \(error.localizedDescription)")
            return Snapshot(records: [:], lastFullSyncAt: nil)
        }
    }

    nonisolated static func defaultFileURL() -> URL {
        AppSupportPaths.resonantRoot()
            .appendingPathComponent("apple_notes_sync_state.json")
    }
}
