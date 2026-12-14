import Foundation

/// Durable user overrides stored outside `memory.sqlite` (`memory_overrides.json`).
/// Survives `Rebuild Memory Index` and `Clear & Pause Memory Index`; wiped only on
/// full workspace clear (`clearWorkspace()`).
struct MemoryOverrides: Codable, Sendable, Equatable {
    var version: Int = 1
    var dismissedCommitmentKeys: Set<String>
    var pinnedKeys: Set<String>
    var mergeOverrides: [String: String]
    var doNotMergePairs: Set<String>
    var updatedAt: Date

    init(
        version: Int = 1,
        dismissedCommitmentKeys: Set<String> = [],
        pinnedKeys: Set<String> = [],
        mergeOverrides: [String: String] = [:],
        doNotMergePairs: Set<String> = [],
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.dismissedCommitmentKeys = dismissedCommitmentKeys
        self.pinnedKeys = pinnedKeys
        self.mergeOverrides = mergeOverrides
        self.doNotMergePairs = doNotMergePairs
        self.updatedAt = updatedAt
    }

    static func canonicalPairKey(_ a: String, _ b: String) -> String {
        let lhs = a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rhs = b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lhs <= rhs ? "\(lhs)|\(rhs)" : "\(rhs)|\(lhs)"
    }
}

final class MemoryOverridesStore: @unchecked Sendable {
    private let paths: MemoryStoragePaths
    private let fileManager: FileManager
    private let lock = NSLock()
    private var revision: UInt64 = 0

    init(paths: MemoryStoragePaths, fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    var currentRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    @discardableResult
    func update<T>(now: Date = Date(), _ mutate: (inout MemoryOverrides) -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        let result = mutate(&current)
        current.updatedAt = now
        try saveUnlocked(current)
        return result
    }

    func load() -> MemoryOverrides {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    func save(_ overrides: MemoryOverrides) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveUnlocked(overrides)
    }

    func dismissCommitment(key: String, now: Date = Date()) throws {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.dismissedCommitmentKeys.insert(normalized)
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func restoreCommitment(key: String, now: Date = Date()) throws {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.dismissedCommitmentKeys.remove(normalized)
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func setPinned(key: String, pinned: Bool, now: Date = Date()) throws {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        if pinned {
            current.pinnedKeys.insert(normalized)
        } else {
            current.pinnedKeys.remove(normalized)
        }
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func setMergeOverride(aliasKey: String, canonicalKey: String, now: Date = Date()) throws {
        let alias = aliasKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canonical = canonicalKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !alias.isEmpty, !canonical.isEmpty, alias != canonical else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.mergeOverrides[alias] = canonical
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func removeMergeOverride(aliasKey: String, now: Date = Date()) throws {
        let alias = aliasKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !alias.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.mergeOverrides.removeValue(forKey: alias)
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func setDoNotMerge(keyA: String, keyB: String, now: Date = Date()) throws {
        let pair = MemoryOverrides.canonicalPairKey(keyA, keyB)
        guard !pair.hasPrefix("|"), !pair.hasSuffix("|") else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.doNotMergePairs.insert(pair)
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func removeDoNotMerge(keyA: String, keyB: String, now: Date = Date()) throws {
        let pair = MemoryOverrides.canonicalPairKey(keyA, keyB)
        guard !pair.hasPrefix("|"), !pair.hasSuffix("|") else { return }
        lock.lock()
        defer { lock.unlock() }
        var current = try loadForMutationUnlocked()
        current.doNotMergePairs.remove(pair)
        current.updatedAt = now
        try saveUnlocked(current)
    }

    func wipeAll() throws {
        lock.lock()
        defer { lock.unlock() }
        if fileManager.fileExists(atPath: paths.overridesURL.path) {
            try fileManager.removeItem(at: paths.overridesURL)
        }
        revision &+= 1
    }

    private func loadForMutationUnlocked() throws -> MemoryOverrides {
        let data: Data
        do {
            data = try Data(contentsOf: paths.overridesURL)
        } catch {
            if Self.isMissingFileError(error) {
                return MemoryOverrides()
            }
            throw error
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MemoryOverrides.self, from: data)
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFileError(underlying)
        }
        return false
    }

    private func loadUnlocked() -> MemoryOverrides {
        guard fileManager.fileExists(atPath: paths.overridesURL.path),
              let data = try? Data(contentsOf: paths.overridesURL) else {
            return MemoryOverrides()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(MemoryOverrides.self, from: data)) ?? MemoryOverrides()
    }

    private func saveUnlocked(_ overrides: MemoryOverrides) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(overrides)
        try paths.writeSecureAtomically(data, to: paths.overridesURL, fileManager: fileManager)
        revision &+= 1
    }
}
