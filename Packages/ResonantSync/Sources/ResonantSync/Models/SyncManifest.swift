import Foundation

/// Lightweight per-meeting metadata advertised during manifest exchange.
public struct SyncManifestEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let syncUpdatedAt: Date
    public let syncDeletedAt: Date?
    public let sourceDeviceID: String
    public let audioFileName: String?
    public let audioByteCount: Int64?
    public let audioSHA256: String?
    public let needsTranscription: Bool
    /// True when the peer intentionally discarded or declined to store audio by policy
    /// (e.g., macOS "Save Audio" disabled after transcribing an iPhone recording), so
    /// peers will not endlessly re-upload audio on subsequent syncs.
    public let audioOmittedByPolicy: Bool

    public init(
        id: UUID,
        syncUpdatedAt: Date,
        syncDeletedAt: Date? = nil,
        sourceDeviceID: String,
        audioFileName: String? = nil,
        audioByteCount: Int64? = nil,
        audioSHA256: String? = nil,
        needsTranscription: Bool = false,
        audioOmittedByPolicy: Bool = false
    ) {
        self.id = id
        self.syncUpdatedAt = syncUpdatedAt
        self.syncDeletedAt = syncDeletedAt
        self.sourceDeviceID = sourceDeviceID
        self.audioFileName = audioFileName
        self.audioByteCount = audioByteCount
        self.audioSHA256 = audioSHA256
        self.needsTranscription = needsTranscription
        self.audioOmittedByPolicy = audioOmittedByPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case id, syncUpdatedAt, syncDeletedAt, sourceDeviceID
        case audioFileName, audioByteCount, audioSHA256, needsTranscription
        case audioOmittedByPolicy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.syncUpdatedAt = try c.decode(Date.self, forKey: .syncUpdatedAt)
        self.syncDeletedAt = try c.decodeIfPresent(Date.self, forKey: .syncDeletedAt)
        self.sourceDeviceID = try c.decode(String.self, forKey: .sourceDeviceID)
        self.audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName)
        self.audioByteCount = try c.decodeIfPresent(Int64.self, forKey: .audioByteCount)
        self.audioSHA256 = try c.decodeIfPresent(String.self, forKey: .audioSHA256)
        self.needsTranscription = try c.decodeIfPresent(Bool.self, forKey: .needsTranscription) ?? false
        self.audioOmittedByPolicy = try c.decodeIfPresent(Bool.self, forKey: .audioOmittedByPolicy) ?? false
    }

    public var isDeleted: Bool {
        syncDeletedAt != nil
    }
}

/// Snapshot of a device's meetings, tombstones, and custom dictionary entries for two-way diffing.
public struct SyncManifest: Codable, Sendable, Equatable {
    public static let currentProtocolVersion = 2

    public let protocolVersion: Int
    public let deviceID: String
    public let deviceName: String
    public let generatedAt: Date
    public let entries: [SyncManifestEntry]
    /// Optional for backwards compatibility with v1 peers that only advertise meetings.
    public let dictionaryEntries: [SyncDictionaryManifestEntry]?

    public init(
        protocolVersion: Int = SyncManifest.currentProtocolVersion,
        deviceID: String,
        deviceName: String,
        generatedAt: Date = Date(),
        entries: [SyncManifestEntry],
        dictionaryEntries: [SyncDictionaryManifestEntry]? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.generatedAt = generatedAt
        self.entries = entries
        self.dictionaryEntries = dictionaryEntries
    }
}

/// Deterministic two-way sync transfer plan produced by comparing local and remote manifests.
public struct SyncDiffPlan: Sendable, Equatable {
    public let recordIDsToPull: [UUID]
    public let recordIDsToPush: [UUID]
    public let audioIDsToPull: [UUID]
    public let audioIDsToPush: [UUID]

    public init(
        recordIDsToPull: [UUID],
        recordIDsToPush: [UUID],
        audioIDsToPull: [UUID],
        audioIDsToPush: [UUID]
    ) {
        self.recordIDsToPull = recordIDsToPull
        self.recordIDsToPush = recordIDsToPush
        self.audioIDsToPull = audioIDsToPull
        self.audioIDsToPush = audioIDsToPush
    }

    public var isEmpty: Bool {
        recordIDsToPull.isEmpty
            && recordIDsToPush.isEmpty
            && audioIDsToPull.isEmpty
            && audioIDsToPush.isEmpty
    }

    public var totalTransferUnits: Int {
        recordIDsToPull.count + recordIDsToPush.count + audioIDsToPull.count + audioIDsToPush.count
    }
}

/// Deterministic LWW conflict resolution engine:
/// - Newest `syncUpdatedAt` wins (millisecond precision to match wire serialization).
/// - Exact timestamp ties break deterministically by lexicographically larger `sourceDeviceID`.
/// - Tombstones (`syncDeletedAt != nil`) participate identically in LWW and suppress audio transfers.
/// - Audio is only transferred when the winning side is non-deleted and its SHA-256 differs or is missing on the other side.
public enum SyncDiffEngine {
    /// Compares `lhs` against `rhs`.
    /// Returns `.orderedDescending` when `lhs` wins (is newer / higher tie-break),
    /// `.orderedAscending` when `rhs` wins, and `.orderedSame` when equal.
    public static func compare(_ lhs: SyncManifestEntry, _ rhs: SyncManifestEntry) -> ComparisonResult {
        let lhsMs = Int64((lhs.syncUpdatedAt.timeIntervalSince1970 * 1000.0).rounded())
        let rhsMs = Int64((rhs.syncUpdatedAt.timeIntervalSince1970 * 1000.0).rounded())
        if lhsMs > rhsMs { return .orderedDescending }
        if lhsMs < rhsMs { return .orderedAscending }
        if lhs.sourceDeviceID > rhs.sourceDeviceID { return .orderedDescending }
        if lhs.sourceDeviceID < rhs.sourceDeviceID { return .orderedAscending }
        return .orderedSame
    }

    public static func computePlan(local: SyncManifest, remote: SyncManifest) -> SyncDiffPlan {
        // Safely deduplicate malformed manifests containing duplicate IDs by keeping the winning LWW entry.
        var localMap: [UUID: SyncManifestEntry] = [:]
        for entry in local.entries {
            if let existing = localMap[entry.id] {
                if compare(entry, existing) == .orderedDescending {
                    localMap[entry.id] = entry
                }
            } else {
                localMap[entry.id] = entry
            }
        }
        var remoteMap: [UUID: SyncManifestEntry] = [:]
        for entry in remote.entries {
            if let existing = remoteMap[entry.id] {
                if compare(entry, existing) == .orderedDescending {
                    remoteMap[entry.id] = entry
                }
            } else {
                remoteMap[entry.id] = entry
            }
        }
        let allIDs = Set(localMap.keys).union(remoteMap.keys).sorted { $0.uuidString < $1.uuidString }

        var recordsToPull: [UUID] = []
        var recordsToPush: [UUID] = []
        var audioToPull: [UUID] = []
        var audioToPush: [UUID] = []

        for id in allIDs {
            switch (localMap[id], remoteMap[id]) {
            case let (.some(localEntry), .none):
                recordsToPush.append(id)
                if !localEntry.isDeleted, let sha = normalizedSHA(localEntry.audioSHA256) {
                    _ = sha
                    audioToPush.append(id)
                }

            case let (.none, .some(remoteEntry)):
                recordsToPull.append(id)
                if !remoteEntry.isDeleted, let sha = normalizedSHA(remoteEntry.audioSHA256) {
                    _ = sha
                    audioToPull.append(id)
                }

            case let (.some(localEntry), .some(remoteEntry)):
                let comparison = compare(localEntry, remoteEntry)
                let localSHA = normalizedSHA(localEntry.audioSHA256)
                let remoteSHA = normalizedSHA(remoteEntry.audioSHA256)

                switch comparison {
                case .orderedDescending:
                    // Local wins
                    recordsToPush.append(id)
                    if !localEntry.isDeleted,
                       !localEntry.audioOmittedByPolicy,
                       (!remoteEntry.audioOmittedByPolicy || localEntry.needsTranscription),
                       let localSHA,
                       localSHA != remoteSHA {
                        audioToPush.append(id)
                    }

                case .orderedAscending:
                    // Remote wins
                    recordsToPull.append(id)
                    if !remoteEntry.isDeleted,
                       !remoteEntry.audioOmittedByPolicy,
                       (!localEntry.audioOmittedByPolicy || remoteEntry.needsTranscription),
                       let remoteSHA,
                       remoteSHA != localSHA {
                        audioToPull.append(id)
                    }

                case .orderedSame:
                    // Metadata already converged; reconcile missing or mismatched audio if neither side is deleted.
                    if !localEntry.isDeleted && !remoteEntry.isDeleted {
                        if let localSHA, remoteSHA == nil {
                            // Respect intentional omission policy on the remote peer (e.g., Mac Save Audio = off).
                            if !remoteEntry.audioOmittedByPolicy {
                                _ = localSHA
                                audioToPush.append(id)
                            }
                        } else if let remoteSHA, localSHA == nil {
                            if !localEntry.audioOmittedByPolicy {
                                _ = remoteSHA
                                audioToPull.append(id)
                            }
                        } else if let localSHA, let remoteSHA, localSHA != remoteSHA {
                            // Equal metadata version but different verified audio digests: break tie
                            // deterministically toward the authoring device (or lexicographically larger hash).
                            // Transfer carries `SyncAudioTransferRevision(sender:receiver:)` so the receiver
                            // validates and converges its expected digest + local audio atomically.
                            if local.deviceID == localEntry.sourceDeviceID && remote.deviceID != remoteEntry.sourceDeviceID {
                                if !remoteEntry.audioOmittedByPolicy {
                                    audioToPush.append(id)
                                }
                            } else if remote.deviceID == remoteEntry.sourceDeviceID && local.deviceID != localEntry.sourceDeviceID {
                                if !localEntry.audioOmittedByPolicy {
                                    audioToPull.append(id)
                                }
                            } else if localSHA > remoteSHA {
                                if !remoteEntry.audioOmittedByPolicy {
                                    audioToPush.append(id)
                                }
                            } else {
                                if !localEntry.audioOmittedByPolicy {
                                    audioToPull.append(id)
                                }
                            }
                        }
                    }
                }

            case (.none, .none):
                break
            }
        }

        return SyncDiffPlan(
            recordIDsToPull: recordsToPull,
            recordIDsToPush: recordsToPush,
            audioIDsToPull: audioToPull,
            audioIDsToPush: audioToPush
        )
    }

    private static func normalizedSHA(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
