import CryptoKit
import Darwin
import Foundation

/// Derives store-isolated filesystem paths for the Unified Memory subsystem and
/// enforces owner-only permissions (`0o700` dirs, `0o600` files) plus Time Machine
/// backup exclusion across every file in the memory directory family.
struct MemoryStoragePaths: Sendable, Equatable {
    let workspaceDirectory: URL
    let storeIdentityHash: String

    var databaseURL: URL {
        workspaceDirectory.appendingPathComponent("memory.sqlite", isDirectory: false)
    }

    var walURL: URL {
        URL(fileURLWithPath: databaseURL.path + "-wal")
    }

    var shmURL: URL {
        URL(fileURLWithPath: databaseURL.path + "-shm")
    }

    var databaseFamilyURLs: [URL] {
        [databaseURL, walURL, shmURL]
    }

    var overridesURL: URL {
        workspaceDirectory.appendingPathComponent("memory_overrides.json", isDirectory: false)
    }

    var extractionBudgetURL: URL {
        workspaceDirectory.appendingPathComponent("memory_extraction_budget.json", isDirectory: false)
    }

    var stateURL: URL {
        workspaceDirectory.appendingPathComponent("memory_state.json", isDirectory: false)
    }

    /// Lightweight sidecar written when a headless tool (such as `save_meeting_refinement`)
    /// mutates canonical data while the GUI writer may be closed. Readers treat the index as
    /// `.stale` until the writer reconciles or rebuilds past `invalidatedAt`.
    var invalidationURL: URL {
        workspaceDirectory.appendingPathComponent("memory_invalidation.json", isDirectory: false)
    }

    /// Dedicated advisory `flock` serializing cross-process read-modify-write and
    /// check-and-unlink operations on `memory_invalidation.json`.
    var invalidationLockURL: URL {
        workspaceDirectory.appendingPathComponent("memory_invalidation.lock", isDirectory: false)
    }

    var stagingDirectoryURL: URL {
        workspaceDirectory.appendingPathComponent("staging", isDirectory: true)
    }

    var quarantineDirectoryURL: URL {
        workspaceDirectory.appendingPathComponent("quarantine", isDirectory: true)
    }

    var writerLockURL: URL {
        workspaceDirectory.appendingPathComponent("writer.lock", isDirectory: false)
    }

    /// Derives a deterministic, isolated workspace directory for `storeURL`.
    /// Never falls back to a shared global `Resonant/Memory/` folder so dev stores
    /// (`RESONANT_DEVELOPMENT_STORE_PATH`) and unit tests never collide with production.
    static func resolve(
        forStoreURL storeURL: URL,
        baseRoot: URL? = nil,
        directoryOverride: URL? = nil
    ) -> MemoryStoragePaths {
        let canonicalStorePath = canonicalPath(for: storeURL)
        let hash = sha256HexPrefix(canonicalStorePath, length: 16)
        if let directoryOverride {
            return MemoryStoragePaths(
                workspaceDirectory: directoryOverride.standardizedFileURL,
                storeIdentityHash: hash
            )
        }
        let memoryRoot = (baseRoot ?? AppSupportPaths.resonantRoot())
            .appendingPathComponent("Memory", isDirectory: true)
        return MemoryStoragePaths(
            workspaceDirectory: memoryRoot.appendingPathComponent(hash, isDirectory: true),
            storeIdentityHash: hash
        )
    }

    static func canonicalPath(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        let resolvedParent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
        let full = resolvedParent.appendingPathComponent(standardized.lastPathComponent)
        return full.standardizedFileURL.path
    }

    static func sha256HexPrefix(_ input: String, length: Int) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(max(1, min(length, hex.count))))
    }

    // MARK: - Directory & File Security

    func ensureWorkspaceDirectory(fileManager: FileManager = .default) throws {
        let parent = workspaceDirectory.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: parent.path) {
            try fileManager.createDirectory(
                at: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try ensureSecureDirectory(workspaceDirectory, fileManager: fileManager)
    }

    func ensureSecureDirectory(_ url: URL, fileManager: FileManager = .default) throws {
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        excludeFromBackup(url)
    }

    func applyFileSecurity(to url: URL, fileManager: FileManager = .default) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        excludeFromBackup(url)
    }

    func applySecurityToFamily(fileManager: FileManager = .default) {
        if fileManager.fileExists(atPath: workspaceDirectory.path) {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspaceDirectory.path)
            excludeFromBackup(workspaceDirectory)
        }
        for dir in [stagingDirectoryURL, quarantineDirectoryURL] where fileManager.fileExists(atPath: dir.path) {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            excludeFromBackup(dir)
        }
        for file in databaseFamilyURLs + [overridesURL, extractionBudgetURL, stateURL, invalidationURL, invalidationLockURL, writerLockURL] {
            applyFileSecurity(to: file, fileManager: fileManager)
        }
    }

    func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    /// Writes `data` atomically to `url` with `0o600` permissions created before any bytes hit disk,
    /// followed by `fsync`, atomic `rename`, and Time Machine backup exclusion.
    func writeSecureAtomically(
        _ data: Data,
        to url: URL,
        fileManager: FileManager = .default
    ) throws {
        try ensureSecureDirectory(url.deletingLastPathComponent(), fileManager: fileManager)
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw MemoryDatabaseError.permissionDenied(
                message: "Could not create temp file for \(url.lastPathComponent) (errno \(errno))"
            )
        }

        var moved = false
        var fdOpen = true
        defer {
            if fdOpen {
                _ = Darwin.close(fd)
            }
            if !moved {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        var remaining = data.count
        var offset = 0
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == ENOSPC {
                        throw MemoryDatabaseError.outOfSpace
                    }
                    throw MemoryDatabaseError.permissionDenied(
                        message: "Write failed for \(url.lastPathComponent) (errno \(errno))"
                    )
                }
                offset += written
                remaining -= written
            }
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0,
              Darwin.fsync(fd) == 0 else {
            throw MemoryDatabaseError.permissionDenied(
                message: "fchmod/fsync failed for \(url.lastPathComponent) (errno \(errno))"
            )
        }

        guard Darwin.close(fd) == 0 else {
            fdOpen = false
            throw MemoryDatabaseError.permissionDenied(
                message: "close failed for \(url.lastPathComponent) (errno \(errno))"
            )
        }
        fdOpen = false

        let renameResult = tempURL.withUnsafeFileSystemRepresentation { src in
            url.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return Darwin.rename(src, dst)
            }
        }
        guard renameResult == 0 else {
            throw MemoryDatabaseError.permissionDenied(
                message: "rename failed for \(url.lastPathComponent) (errno \(errno))"
            )
        }
        moved = true
        excludeFromBackup(url)
    }

    // MARK: - Sidecar Control State (`memory_state.json`)

    enum ControlStateReadResult: Sendable, Equatable {
        case missing
        case valid(MemoryControlState)
        case corrupt(String)
    }

    struct InvalidationMarker: Codable, Sendable, Equatable {
        var invalidatedAt: Date
        var dirtySources: [String]
    }

    enum InvalidationReadResult: Sendable, Equatable {
        case missing
        case valid(InvalidationMarker)
        case corrupt(String)
        case unavailable(String)
    }

    private struct InvalidationLockWorkspaceMissingError: Error {}

    private enum WorkspaceDirectoryStatResult {
        case exists
        case missing
        case error(Int32)
    }

    private static func makeSidecarEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, enc in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = enc.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    private static func makeSidecarDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: raw) {
                return date
            }
            if let date = ISO8601DateFormatter().date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date: \(raw)")
        }
        return decoder
    }

    /// Reads `memory_state.json`, strictly distinguishing explicit `ENOENT` /
    /// `NSFileReadNoSuchFileError` (`.missing`) from unreadable, permission-denied, or
    /// malformed files (`.corrupt`) so callers fail closed rather than treating a damaged
    /// or unreadable `.paused` marker as `.ready`.
    func readControlStateChecked(fileManager: FileManager = .default) -> ControlStateReadResult {
        _ = fileManager
        do {
            let data = try Data(contentsOf: stateURL)
            let decoded = try Self.makeSidecarDecoder().decode(MemoryControlState.self, from: data)
            return .valid(decoded)
        } catch let error as NSError {
            if Self.isExplicitFileNotFoundError(error) {
                return .missing
            }
            return .corrupt(error.localizedDescription)
        }
    }

    func readControlState(fileManager: FileManager = .default) -> MemoryControlState? {
        if case .valid(let state) = readControlStateChecked(fileManager: fileManager) {
            return state
        }
        return nil
    }

    func writeControlState(_ state: MemoryControlState, fileManager: FileManager = .default) throws {
        let data = try Self.makeSidecarEncoder().encode(state)
        try writeSecureAtomically(data, to: stateURL, fileManager: fileManager)
    }

    // MARK: - External Invalidation Sidecar (`memory_invalidation.json`)

    func readInvalidationMarkerChecked(fileManager: FileManager = .default) -> InvalidationReadResult {
        _ = fileManager
        do {
            let data = try Data(contentsOf: invalidationURL)
            let decoded = try Self.makeSidecarDecoder().decode(InvalidationMarker.self, from: data)
            return .valid(decoded)
        } catch let error as NSError {
            if Self.isExplicitFileNotFoundError(error) {
                return .missing
            }
            return .corrupt(error.localizedDescription)
        }
    }

    private static func isExplicitFileNotFoundError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isExplicitFileNotFoundError(underlying)
        }
        return false
    }

    /// Enumerates any orphaned atomic-write temp files (`*.tmp-*` / `.*.tmp-*`) left behind
    /// in the memory workspace directory (e.g., after a crash mid-write).
    func orphanedTempFileURLs(fileManager: FileManager = .default) throws -> [URL] {
        guard fileManager.fileExists(atPath: workspaceDirectory.path) else { return [] }
        let items = try fileManager.contentsOfDirectory(
            at: workspaceDirectory,
            includingPropertiesForKeys: nil,
            options: []
        )
        return items.filter { $0.lastPathComponent.contains(".tmp-") }
    }

    private func statWorkspaceDirectory() -> WorkspaceDirectoryStatResult {
        let rc = workspaceDirectory.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.access(pathPtr, F_OK)
        }
        if rc == 0 {
            return .exists
        }
        let code = errno
        if code == ENOENT {
            return .missing
        }
        return .error(code)
    }

    /// Acquires the dedicated inode-verified blocking advisory `flock` protecting
    /// `memory_invalidation.json` across processes (`memory_invalidation.lock`, `0o600`,
    /// backup-excluded). Uses `LOCK_SH` for readers (`shared: true`) and `LOCK_EX` for writers,
    /// verifying `fstat(fd)` matches `lstat(path)` on `(st_dev, st_ino)` and retrying if a
    /// concurrent workspace wipe unlinked or replaced the lock file.
    ///
    /// Never runs `body` unlocked: when `shared == true` and `workspaceDirectory` is confirmed
    /// absent (`ENOENT`), throws `InvalidationLockWorkspaceMissingError` without executing `body`;
    /// on any other open/lock/permission failure, throws `MemoryDatabaseError.permissionDenied`.
    func withInvalidationLock<T>(
        shared: Bool = false,
        fileManager: FileManager = .default,
        _ body: () throws -> T
    ) throws -> T {
        switch statWorkspaceDirectory() {
        case .exists:
            break
        case .missing:
            if shared {
                throw InvalidationLockWorkspaceMissingError()
            }
            try ensureWorkspaceDirectory(fileManager: fileManager)
        case .error(let code):
            throw MemoryDatabaseError.permissionDenied(
                message: "Could not access memory workspace directory \(workspaceDirectory.path) (errno \(code))"
            )
        }

        let url = invalidationLockURL
        let lockOp: Int32 = shared ? LOCK_SH : LOCK_EX

        for _ in 0..<64 {
            var openedWritable = true
            var fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
                guard let pathPtr else { return -1 }
                return Darwin.open(pathPtr, O_CREAT | O_RDWR, mode_t(0o600))
            }
            let openErr: Int32 = fd < 0 ? errno : 0
            if fd < 0 && shared {
                openedWritable = false
                if openErr == ENOENT, case .missing = statWorkspaceDirectory() {
                    throw InvalidationLockWorkspaceMissingError()
                }
                fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
                    guard let pathPtr else { return -1 }
                    return Darwin.open(pathPtr, O_RDONLY)
                }
                if fd < 0 {
                    let readErr = errno
                    if readErr == ENOENT, case .missing = statWorkspaceDirectory() {
                        throw InvalidationLockWorkspaceMissingError()
                    }
                    // Fail closed: NEVER execute `body` without holding `LOCK_SH`.
                    throw MemoryDatabaseError.permissionDenied(
                        message: "Could not open invalidation lock \(url.path) (create errno \(openErr), read errno \(readErr))"
                    )
                }
            }
            if fd < 0 && !shared && openErr == ENOENT {
                if case .missing = statWorkspaceDirectory() {
                    try ensureWorkspaceDirectory(fileManager: fileManager)
                    continue
                }
            }
            guard fd >= 0 else {
                throw MemoryDatabaseError.permissionDenied(
                    message: "Could not open invalidation lock \(url.path) (errno \(openErr))"
                )
            }
            if openedWritable {
                _ = Darwin.fchmod(fd, mode_t(0o600))
                excludeFromBackup(url)
            }

            var flockError: Int32?
            while flock(fd, lockOp) != 0 {
                let code = errno
                if code == EINTR { continue }
                flockError = code
                break
            }
            if let code = flockError {
                _ = Darwin.close(fd)
                throw MemoryDatabaseError.permissionDenied(
                    message: "flock failed on invalidation lock (errno \(code))"
                )
            }

            // Inode verification: ensure our locked fd still points to the active directory entry.
            var fdStat = Darwin.stat()
            var pathStat = Darwin.stat()
            let fstatOK = Darwin.fstat(fd, &fdStat) == 0
            let lstatOK = url.withUnsafeFileSystemRepresentation { pathPtr -> Bool in
                guard let pathPtr else { return false }
                return Darwin.lstat(pathPtr, &pathStat) == 0
            }
            if !fstatOK || !lstatOK || fdStat.st_dev != pathStat.st_dev || fdStat.st_ino != pathStat.st_ino {
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
                continue
            }

            defer {
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            return try body()
        }

        throw MemoryDatabaseError.permissionDenied(
            message: "Could not acquire stable inode-verified invalidation lock for \(url.path)"
        )
    }

    /// Reads `memory_invalidation.json` under the shared inode-verified `flock` (`LOCK_SH`)
    /// so cross-process readers never race concurrent writes, acknowledgments, or wipes.
    /// Returns `.missing` directly when `workspaceDirectory` is confirmed absent (`ENOENT`)
    /// without running any unlocked file read; fails closed as `.unavailable` on lock errors.
    func readInvalidationMarkerLocked(fileManager: FileManager = .default) -> InvalidationReadResult {
        do {
            return try withInvalidationLock(shared: true, fileManager: fileManager) {
                readInvalidationMarkerChecked(fileManager: fileManager)
            }
        } catch is InvalidationLockWorkspaceMissingError {
            return .missing
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// Writes a lightweight invalidation marker under `memory_invalidation.lock` (`LOCK_EX`)
    /// without acquiring the SQLite writer lock, so headless `--mcp` edits immediately fence
    /// readers as `.stale` until reconciled and cannot race GUI check-and-unlink operations.
    func recordExternalInvalidation(
        sourceType: MemorySourceType,
        sourceID: String,
        at date: Date = Date(),
        fileManager: FileManager = .default
    ) throws {
        try withInvalidationLock(shared: false, fileManager: fileManager) {
            let key = "\(sourceType.rawValue):\(sourceID.lowercased())"
            var dirty: [String] = []
            var effectiveDate = date
            if case .valid(let existing) = readInvalidationMarkerChecked(fileManager: fileManager) {
                dirty = existing.dirtySources
                if existing.invalidatedAt > effectiveDate {
                    effectiveDate = existing.invalidatedAt
                }
            }
            if !dirty.contains(key) {
                dirty.append(key)
            }
            let marker = InvalidationMarker(invalidatedAt: effectiveDate, dirtySources: dirty)
            let data = try Self.makeSidecarEncoder().encode(marker)
            try writeSecureAtomically(data, to: invalidationURL, fileManager: fileManager)
        }
    }

    func clearExternalInvalidation(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: invalidationURL.path)
            || fileManager.fileExists(atPath: invalidationLockURL.path) else {
            return
        }
        try withInvalidationLock(shared: false, fileManager: fileManager) {
            guard fileManager.fileExists(atPath: invalidationURL.path) else { return }
            try fileManager.removeItem(at: invalidationURL)
        }
    }

    /// Acquires `LOCK_EX` on `memory_invalidation.lock` (inode-verified) and unlinks BOTH
    /// `memory_invalidation.json` and `memory_invalidation.lock` while STILL holding `LOCK_EX`,
    /// forcing any concurrent locker to detect the inode mismatch and retry cleanly.
    func wipeExternalInvalidationAndLock(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: invalidationURL.path)
            || fileManager.fileExists(atPath: invalidationLockURL.path) else {
            return
        }
        try withInvalidationLock(shared: false, fileManager: fileManager) {
            if fileManager.fileExists(atPath: invalidationURL.path) {
                try fileManager.removeItem(at: invalidationURL)
            }
            if fileManager.fileExists(atPath: invalidationLockURL.path) {
                try fileManager.removeItem(at: invalidationLockURL)
            }
        }
    }

    /// Atomically checks `memory_invalidation.json` under `memory_invalidation.lock` (`LOCK_EX`)
    /// and clears it ONLY when `passStartedAt > marker.invalidatedAt` (or if corrupt).
    /// Returns `true` if a newer external invalidation still covers or postdates `passStartedAt`.
    func acknowledgeExternalInvalidationIfCovered(
        passStartedAt: Date,
        fileManager: FileManager = .default
    ) throws -> Bool {
        return try withInvalidationLock(shared: false, fileManager: fileManager) {
            switch readInvalidationMarkerChecked(fileManager: fileManager) {
            case .valid(let marker):
                if passStartedAt > marker.invalidatedAt {
                    if fileManager.fileExists(atPath: invalidationURL.path) {
                        try fileManager.removeItem(at: invalidationURL)
                    }
                    return false
                }
                return true
            case .corrupt, .unavailable:
                if fileManager.fileExists(atPath: invalidationURL.path) {
                    try fileManager.removeItem(at: invalidationURL)
                }
                return false
            case .missing:
                return false
            }
        }
    }

    func removeSourceFromExternalInvalidation(
        sourceType: MemorySourceType,
        sourceID: String,
        capturedAt: Date? = nil,
        fileManager: FileManager = .default
    ) {
        try? withInvalidationLock(shared: false, fileManager: fileManager) {
            guard case .valid(var existing) = readInvalidationMarkerChecked(fileManager: fileManager) else {
                return
            }
            // Only clear an external invalidation if the snapshot was captured AFTER the invalidation.
            if let capturedAt, capturedAt <= existing.invalidatedAt {
                return
            }
            let key = "\(sourceType.rawValue):\(sourceID.lowercased())"
            existing.dirtySources.removeAll { $0 == key }
            if existing.dirtySources.isEmpty {
                if fileManager.fileExists(atPath: invalidationURL.path) {
                    try? fileManager.removeItem(at: invalidationURL)
                }
            } else {
                if let data = try? Self.makeSidecarEncoder().encode(existing) {
                    try? writeSecureAtomically(data, to: invalidationURL, fileManager: fileManager)
                }
            }
        }
    }

    // MARK: - Inode inspection (for read-only generation / rotation detection)

    func databaseInode(fileManager: FileManager = .default) -> UInt64? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: databaseURL.path),
              let number = attrs[.systemFileNumber] as? NSNumber else {
            return nil
        }
        return number.uint64Value
    }
}

/// Process-level single-writer advisory file lock (`flock`) protecting `memory.sqlite`
/// so two GUI processes targeting the same store family cannot corrupt writes.
final class MemoryWriterFileLock: @unchecked Sendable {
    private let lockURL: URL
    private let fd: Int32
    private let stateLock = NSLock()
    private var isUnlocked = false

    private init(lockURL: URL, fd: Int32) {
        self.lockURL = lockURL
        self.fd = fd
    }

    static func acquire(paths: MemoryStoragePaths, fileManager: FileManager = .default) throws -> MemoryWriterFileLock {
        try paths.ensureWorkspaceDirectory(fileManager: fileManager)
        let url = paths.writerLockURL
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_CREAT | O_RDWR, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw MemoryDatabaseError.permissionDenied(
                message: "Could not open writer lock \(url.path) (errno \(errno))"
            )
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        paths.excludeFromBackup(url)

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            _ = Darwin.close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw MemoryDatabaseError.writerLockHeld
            }
            throw MemoryDatabaseError.permissionDenied(
                message: "flock failed on writer lock (errno \(code))"
            )
        }

        return MemoryWriterFileLock(lockURL: url, fd: fd)
    }

    func unlock() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isUnlocked else { return }
        isUnlocked = true
        _ = flock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }

    deinit {
        unlock()
    }
}
