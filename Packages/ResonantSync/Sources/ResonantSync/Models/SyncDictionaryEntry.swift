import Foundation

/// Custom dictionary replacement entry synced offline between macOS Resonant and ResonantMobile.
public struct SyncDictionaryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var spoken: String
    public var written: String
    public var isSuppressed: Bool
    public var updatedAt: Date
    public var deletedAt: Date?
    public var sourceDeviceID: String

    public init(
        id: UUID,
        spoken: String,
        written: String,
        isSuppressed: Bool = false,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        sourceDeviceID: String
    ) {
        self.id = id
        self.spoken = spoken
        self.written = written
        self.isSuppressed = isSuppressed
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.sourceDeviceID = sourceDeviceID
    }

    public var isDeleted: Bool {
        deletedAt != nil
    }

    public var manifestEntry: SyncDictionaryManifestEntry {
        SyncDictionaryManifestEntry(
            id: id,
            updatedAt: updatedAt,
            deletedAt: deletedAt,
            sourceDeviceID: sourceDeviceID
        )
    }
}

/// Lightweight dictionary entry metadata advertised inside `SyncManifest`.
public struct SyncDictionaryManifestEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let updatedAt: Date
    public let deletedAt: Date?
    public let sourceDeviceID: String

    public init(
        id: UUID,
        updatedAt: Date,
        deletedAt: Date? = nil,
        sourceDeviceID: String
    ) {
        self.id = id
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.sourceDeviceID = sourceDeviceID
    }

    public var isDeleted: Bool {
        deletedAt != nil
    }
}

/// Deterministic two-way dictionary diff plan.
public struct SyncDictionaryDiffPlan: Sendable, Equatable {
    public let idsToPull: [UUID]
    public let idsToPush: [UUID]

    public init(idsToPull: [UUID], idsToPush: [UUID]) {
        self.idsToPull = idsToPull
        self.idsToPush = idsToPush
    }

    public var isEmpty: Bool {
        idsToPull.isEmpty && idsToPush.isEmpty
    }

    public var totalTransferUnits: Int {
        idsToPull.count + idsToPush.count
    }
}

/// Deterministic LWW conflict resolution for dictionary entries.
public enum SyncDictionaryDiffEngine {
    public static func compare(
        _ lhs: SyncDictionaryManifestEntry,
        _ rhs: SyncDictionaryManifestEntry
    ) -> ComparisonResult {
        let lhsMs = Int64((lhs.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
        let rhsMs = Int64((rhs.updatedAt.timeIntervalSince1970 * 1000.0).rounded())
        if lhsMs > rhsMs { return .orderedDescending }
        if lhsMs < rhsMs { return .orderedAscending }
        if lhs.sourceDeviceID > rhs.sourceDeviceID { return .orderedDescending }
        if lhs.sourceDeviceID < rhs.sourceDeviceID { return .orderedAscending }
        return .orderedSame
    }

    public static func computePlan(
        local: [SyncDictionaryManifestEntry],
        remote: [SyncDictionaryManifestEntry]
    ) -> SyncDictionaryDiffPlan {
        var localMap: [UUID: SyncDictionaryManifestEntry] = [:]
        for entry in local {
            if let existing = localMap[entry.id] {
                if compare(entry, existing) == .orderedDescending {
                    localMap[entry.id] = entry
                }
            } else {
                localMap[entry.id] = entry
            }
        }
        var remoteMap: [UUID: SyncDictionaryManifestEntry] = [:]
        for entry in remote {
            if let existing = remoteMap[entry.id] {
                if compare(entry, existing) == .orderedDescending {
                    remoteMap[entry.id] = entry
                }
            } else {
                remoteMap[entry.id] = entry
            }
        }
        let allIDs = Set(localMap.keys).union(remoteMap.keys).sorted { $0.uuidString < $1.uuidString }

        var toPull: [UUID] = []
        var toPush: [UUID] = []

        for id in allIDs {
            switch (localMap[id], remoteMap[id]) {
            case (.some, .none):
                toPush.append(id)
            case (.none, .some):
                toPull.append(id)
            case let (.some(l), .some(r)):
                switch compare(l, r) {
                case .orderedDescending:
                    toPush.append(id)
                case .orderedAscending:
                    toPull.append(id)
                case .orderedSame:
                    break
                }
            case (.none, .none):
                break
            }
        }

        return SyncDictionaryDiffPlan(idsToPull: toPull, idsToPush: toPush)
    }
}

/// Pure-Swift whole-word, case-insensitive `spoken -> written` replacement engine
/// applied to dictated transcripts on iPhone without needing any network call.
public enum SyncDictionaryApplier {
    private struct CompiledRule {
        let spokenChars: [Character]
        let written: String
        let startsWithWordChar: Bool
        let endsWithWordChar: Bool
    }

    /// Applies active (non-suppressed, non-deleted) dictionary entries to `text`.
    /// - Longer `spoken` phrases take precedence over shorter ones.
    /// - Matching is case-insensitive and respects Unicode word boundaries so substrings
    ///   inside larger words are never corrupted.
    /// - Single-pass scanning prevents replacement loops/cascading rewrites.
    public static func apply(to text: String, entries: [SyncDictionaryEntry]) -> String {
        guard !text.isEmpty else { return text }

        // Deduplicate by lowercased spoken form (newest wins), ignoring suppressed/deleted/empty.
        var activeBySpoken: [String: SyncDictionaryEntry] = [:]
        for entry in entries {
            guard !entry.isDeleted, !entry.isSuppressed else { continue }
            let spoken = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = entry.written.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty, !written.isEmpty else { continue }
            let key = spoken.lowercased()
            if let existing = activeBySpoken[key] {
                if entry.updatedAt > existing.updatedAt
                    || (entry.updatedAt == existing.updatedAt && entry.sourceDeviceID > existing.sourceDeviceID) {
                    activeBySpoken[key] = entry
                }
            } else {
                activeBySpoken[key] = entry
            }
        }

        guard !activeBySpoken.isEmpty else { return text }

        let rules: [CompiledRule] = activeBySpoken.values
            .sorted { lhs, rhs in
                let lSpoken = lhs.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                let rSpoken = rhs.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                if lSpoken.count != rSpoken.count {
                    return lSpoken.count > rSpoken.count
                }
                return lSpoken.lowercased() < rSpoken.lowercased()
            }
            .compactMap { entry -> CompiledRule? in
                let spokenLower = entry.spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let spokenChars = Array(spokenLower)
                guard let first = spokenChars.first, let last = spokenChars.last else { return nil }
                return CompiledRule(
                    spokenChars: spokenChars,
                    written: entry.written.trimmingCharacters(in: .whitespacesAndNewlines),
                    startsWithWordChar: isWordCharacter(first),
                    endsWithWordChar: isWordCharacter(last)
                )
            }

        let originalChars = Array(text)
        let loweredChars = originalChars.map { Character(String($0).lowercased()) }
        let count = originalChars.count

        var output = ""
        output.reserveCapacity(text.count)

        var index = 0
        while index < count {
            var matchedRule: CompiledRule?

            for rule in rules {
                let len = rule.spokenChars.count
                guard index + len <= count else { continue }

                // Check leading boundary when rule begins with a word character
                if rule.startsWithWordChar && index > 0 && isWordCharacter(originalChars[index - 1]) {
                    continue
                }
                // Check trailing boundary when rule ends with a word character
                if rule.endsWithWordChar && index + len < count && isWordCharacter(originalChars[index + len]) {
                    continue
                }

                var equal = true
                for offset in 0..<len {
                    if loweredChars[index + offset] != rule.spokenChars[offset] {
                        equal = false
                        break
                    }
                }
                if equal {
                    matchedRule = rule
                    break
                }
            }

            if let rule = matchedRule {
                output.append(rule.written)
                index += rule.spokenChars.count
            } else {
                output.append(originalChars[index])
                index += 1
            }
        }

        return output
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}
