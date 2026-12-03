import CryptoKit
import Darwin
import Foundation

enum MeetingArtifactLockError: LocalizedError, Sendable {
    case lockUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .lockUnavailable(let message):
            return message
        }
    }
}

/// Cross-process advisory `flock(LOCK_EX)` coordinator (with inode verification) scoped to
/// the resolved workspace/app-support root (`meeting_artifacts.lock`).
///
/// Serializes meeting transcript refinement (`save_meeting_refinement`, GUI local refinement,
/// revert to original) against meeting deletion, retention purge, empty-meeting purge, and
/// workspace clear across both the GUI process and headless MCP / LocalAPI processes.
enum MeetingArtifactCoordinator {
    static let lockFileName = "meeting_artifacts.lock"
    static let pendingCleanupJournalFileName = "pending_refined_overlay_cleanup.json"

    private static let lockQueue = DispatchQueue(
        label: "com.resonant.meeting-artifact-lock",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func lockURL(appSupportRoot: URL) -> URL {
        appSupportRoot.appendingPathComponent(lockFileName)
    }

    static func pendingCleanupJournalURL(appSupportRoot: URL) -> URL {
        appSupportRoot.appendingPathComponent(pendingCleanupJournalFileName)
    }

    final class LockHandle: @unchecked Sendable {
        private let stateLock = NSLock()
        private var fd: Int32

        fileprivate init(fd: Int32) {
            self.fd = fd
        }

        func release() {
            stateLock.lock()
            let currentFD = fd
            fd = -1
            stateLock.unlock()

            guard currentFD >= 0 else { return }
            _ = flock(currentFD, LOCK_UN)
            _ = Darwin.close(currentFD)
        }

        deinit {
            release()
        }
    }

    /// Acquires `LOCK_EX` on `meeting_artifacts.lock` with inode verification synchronously.
    /// Never runs caller work unlocked; throws `MeetingArtifactLockError.lockUnavailable` on failure.
    static func acquireExclusiveLockSync(
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws -> LockHandle {
        try ensureRootDirectory(appSupportRoot, fileManager: fileManager)
        let url = lockURL(appSupportRoot: appSupportRoot)

        for _ in 0..<64 {
            let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
                guard let pathPtr else { return -1 }
                return Darwin.open(pathPtr, O_CREAT | O_RDWR, mode_t(0o600))
            }
            if fd < 0 {
                let openErr = errno
                if openErr == ENOENT {
                    try ensureRootDirectory(appSupportRoot, fileManager: fileManager)
                    continue
                }
                throw MeetingArtifactLockError.lockUnavailable(
                    "Could not open meeting artifact lock \(url.path) (errno \(openErr))"
                )
            }

            _ = Darwin.fchmod(fd, mode_t(0o600))
            excludeFromBackup(url)

            var flockError: Int32?
            while flock(fd, LOCK_EX) != 0 {
                let code = errno
                if code == EINTR { continue }
                flockError = code
                break
            }
            if let code = flockError {
                _ = Darwin.close(fd)
                throw MeetingArtifactLockError.lockUnavailable(
                    "flock(LOCK_EX) failed on meeting artifact lock \(url.path) (errno \(code))"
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

            return LockHandle(fd: fd)
        }

        throw MeetingArtifactLockError.lockUnavailable(
            "Could not acquire stable inode-verified meeting artifact lock for \(url.path)"
        )
    }

    /// Acquires `LOCK_EX` on a dedicated non-cooperative GCD queue so Swift Concurrency
    /// threads (including `@MainActor`) are never blocked while waiting for a peer holder.
    static func acquireExclusiveLock(appSupportRoot: URL) async throws -> LockHandle {
        try await withCheckedThrowingContinuation { continuation in
            lockQueue.async {
                do {
                    let handle = try acquireExclusiveLockSync(appSupportRoot: appSupportRoot)
                    continuation.resume(returning: handle)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Executes an async critical section while holding the cross-process `LOCK_EX`
    /// meeting-artifact lock.
    static func withExclusiveLock<T>(
        appSupportRoot: URL,
        operation: () async throws -> T
    ) async throws -> T {
        let handle = try await acquireExclusiveLock(appSupportRoot: appSupportRoot)
        defer { handle.release() }
        return try await operation()
    }

    /// Reconciles any crash-interrupted `.staged-delete-*` directories (both pre-commit
    /// `"staging"` rollbacks, post-commit-before-`markCommitted` promotions, and post-commit
    /// `"committed"` deferred unlinks) as well as leftover `PendingRefinedOverlayCleanupJournal`
    /// entries under the exclusive lock.
    ///
    /// Requires a checked SwiftData ownership snapshot (`ownershipState`) so recovery can
    /// accurately distinguish committed vs uncommitted `.staging` manifests and never unlink
    /// files owned by live meetings.
    @discardableResult
    static func reconcileStagedRemovals(
        appSupportRoot: URL,
        ownershipState: MeetingArtifactOwnershipState,
        excludedMeetingIDs: Set<UUID> = [],
        fileManager: FileManager = .default
    ) async throws -> ReconcileStagedRemovalsReport {
        try await withExclusiveLock(appSupportRoot: appSupportRoot) {
            await Task.detached(priority: .utility) {
                reconcileStagedRemovalsLocked(
                    appSupportRoot: appSupportRoot,
                    ownershipState: ownershipState,
                    excludedMeetingIDs: excludedMeetingIDs,
                    fileManager: fileManager
                )
            }.value
        }
    }

    /// Synchronous reconciliation routine that MUST only be called while the caller
    /// already holds `MeetingArtifactCoordinator`'s exclusive `LOCK_EX` lock and has
    /// obtained a checked SwiftData `ownershipState`.
    @discardableResult
    static func reconcileStagedRemovalsLocked(
        appSupportRoot: URL,
        ownershipState: MeetingArtifactOwnershipState,
        excludedMeetingIDs: Set<UUID> = [],
        fileManager: FileManager = .default
    ) -> ReconcileStagedRemovalsReport {
        var report = ReconcileStagedRemovalsReport()
        var preservedReplacedPaths = Set<String>()

        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: appSupportRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
        } catch {
            if ArchiveWriter.isFileNotFoundError(error) {
                return report
            }
            report.failureReason = "Could not list app-support directory during reconciliation: \(error.localizedDescription)"
            return report
        }

        let stagingDirs = entries
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
            .sorted { $0.path < $1.path }

        for dirURL in stagingDirs {
            let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }

            let manifestURL = dirURL.appendingPathComponent(StagedFileRemoval.manifestFileName)
            guard fileManager.fileExists(atPath: manifestURL.path) else {
                // Directory created right before a crash prior to first manifest write:
                // only remove if empty so unknown contents are never discarded blindly.
                if let contents = try? fileManager.contentsOfDirectory(atPath: dirURL.path),
                   contents.isEmpty {
                    if !StagedFileRemoval.removeStagingDirectoryCompletely(dirURL, fileManager: fileManager) {
                        report.unresolvedStagingManifestCount += 1
                        report.unresolvedPaths.insert(dirURL.standardizedFileURL.path)
                    }
                } else {
                    report.unresolvedStagingManifestCount += 1
                    report.unresolvedPaths.insert(dirURL.standardizedFileURL.path)
                }
                continue
            }

            guard let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(StagedRemovalManifest.self, from: manifestData) else {
                report.unresolvedStagingManifestCount += 1
                report.unresolvedPaths.insert(manifestURL.standardizedFileURL.path)
                continue
            }

            let effectiveManifest: StagedRemovalManifest
            switch manifest.state {
            case .staging:
                if didDatabaseCommit(manifest: manifest, ownershipState: ownershipState) {
                    // DB transaction ALREADY committed before process exit (or before
                    // markCommitted() persisted). Promote to .committed and finalize;
                    // NEVER restore deleted/reverted files.
                    let promoted = StagedRemovalManifest(
                        version: manifest.version,
                        state: .committed,
                        operationKind: manifest.operationKind,
                        targetMeetingIDs: manifest.targetMeetingIDs,
                        targetReverts: manifest.targetReverts,
                        items: manifest.items
                    )
                    try? StagedFileRemoval.writeManifestAtomically(
                        promoted,
                        to: manifestURL,
                        fileManager: fileManager
                    )
                    effectiveManifest = promoted
                } else {
                    // DB transaction did NOT commit — roll back staged files.
                    var workingItems = manifest.items
                    var unrecoveredReversed: [StagedRemovalManifest.Item] = []
                    var restoredInDir = 0
                    for index in workingItems.indices.reversed() {
                        let item = workingItems[index]
                        let restored = StagedFileRemoval.restoreStagingItem(
                            item,
                            fileManager: fileManager,
                            persistItemIdentity: { device, inode, fallbackPOSIXMode in
                                let updatedItem = workingItems[index].withOriginalIdentity(
                                    device: device,
                                    inode: inode,
                                    posixMode: fallbackPOSIXMode
                                )
                                var itemsToPersist = Array(workingItems[0..<index])
                                itemsToPersist.append(updatedItem)
                                itemsToPersist.append(contentsOf: unrecoveredReversed.reversed())
                                let updated = StagedRemovalManifest(
                                    version: manifest.version,
                                    state: .staging,
                                    operationKind: manifest.operationKind,
                                    targetMeetingIDs: manifest.targetMeetingIDs,
                                    targetReverts: manifest.targetReverts,
                                    items: itemsToPersist
                                )
                                try StagedFileRemoval.writeManifestAtomically(
                                    updated,
                                    to: manifestURL,
                                    fileManager: fileManager
                                )
                                workingItems[index] = updatedItem
                            }
                        )
                        if restored {
                            restoredInDir += 1
                        } else {
                            unrecoveredReversed.append(workingItems[index])
                        }
                    }
                    report.restoredItems += restoredInDir

                    if unrecoveredReversed.isEmpty {
                        if StagedFileRemoval.removeStagingDirectoryCompletely(dirURL, fileManager: fileManager) {
                            report.restoredStagingDirectories += 1
                        } else {
                            report.unresolvedStagingManifestCount += 1
                            report.unresolvedPaths.insert(dirURL.standardizedFileURL.path)
                        }
                    } else {
                        let remaining = Array(unrecoveredReversed.reversed())
                        let updated = StagedRemovalManifest(
                            version: manifest.version,
                            state: .staging,
                            operationKind: manifest.operationKind,
                            targetMeetingIDs: manifest.targetMeetingIDs,
                            targetReverts: manifest.targetReverts,
                            items: remaining
                        )
                        try? StagedFileRemoval.writeManifestAtomically(
                            updated,
                            to: manifestURL,
                            fileManager: fileManager
                        )
                        report.pendingItems += remaining.count
                        report.unresolvedStagingManifestCount += 1
                        recordUnresolvedItemPaths(remaining, into: &report.unresolvedPaths)
                    }
                    continue
                }

            case .committed:
                effectiveManifest = manifest
            }

            // Finalize committed manifest (including newly promoted `.staging` manifests).
            var workingItems = effectiveManifest.items
            var remaining: [StagedRemovalManifest.Item] = []
            var processedForJournalPrune: [(item: StagedRemovalManifest.Item, standardizedPath: String, wasReplaced: Bool)] = []
            var finalizedInDir = 0
            var retiredInDir = 0
            for index in workingItems.indices {
                let item = workingItems[index]
                let standardizedOriginal = URL(fileURLWithPath: item.originalPath).standardizedFileURL.path
                if item.isCrossDeviceDeferred {
                    switch StagedFileRemoval.verifyAndUnlinkDeferredItem(
                        item,
                        protectedFiles: ownershipState.protectedFiles,
                        persistClaimedPath: { newClaimedPath in
                            workingItems[index] = workingItems[index].withClaimedPath(newClaimedPath)
                            let updated = StagedRemovalManifest(
                                version: effectiveManifest.version,
                                state: .committed,
                                operationKind: effectiveManifest.operationKind,
                                targetMeetingIDs: effectiveManifest.targetMeetingIDs,
                                targetReverts: effectiveManifest.targetReverts,
                                items: workingItems
                            )
                            try StagedFileRemoval.writeManifestAtomically(
                                updated,
                                to: manifestURL,
                                fileManager: fileManager
                            )
                        },
                        fileManager: fileManager
                    ) {
                    case .unlinkedOrMissing:
                        finalizedInDir += 1
                        processedForJournalPrune.append((workingItems[index], standardizedOriginal, false))
                    case .retiredPreserved(let wasReplaced):
                        retiredInDir += 1
                        if wasReplaced {
                            preservedReplacedPaths.insert(standardizedOriginal)
                            processedForJournalPrune.append((workingItems[index], standardizedOriginal, true))
                        }
                    case .failed:
                        remaining.append(workingItems[index])
                    }
                } else if !item.stagedPath.isEmpty {
                    let targetURL = URL(fileURLWithPath: item.stagedPath)
                    if StagedFileRemoval.unlinkForFinalization(at: targetURL, fileManager: fileManager) {
                        finalizedInDir += 1
                        processedForJournalPrune.append((item, standardizedOriginal, false))
                    } else {
                        remaining.append(item)
                    }
                } else {
                    finalizedInDir += 1
                    processedForJournalPrune.append((item, standardizedOriginal, false))
                }
            }

            // STRICT ORDERING (P1-2): Prune matching `PendingRefinedOverlayCleanupJournal`
            // entries BEFORE removing or rewriting the committed manifest. If journal reading
            // or pruning fails, preserve the committed manifest intact so a subsequent launch
            // retains the manifest's identity evidence and never unlinks a replacement file.
            if !processedForJournalPrune.isEmpty {
                let manifestTargetMeetingIDs: Set<UUID> = {
                    switch effectiveManifest.operationKind {
                    case .delete:
                        return Set(effectiveManifest.targetMeetingIDs)
                    case .revert:
                        return Set(effectiveManifest.targetReverts.map(\.meetingID))
                    }
                }()
                do {
                    let currentJournalEntries = try PendingRefinedOverlayCleanupJournal.readEntries(
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                    var matchingEntries = Set<PendingRefinedOverlayCleanupEntry>()
                    for processed in processedForJournalPrune {
                        let processedURL = URL(fileURLWithPath: processed.standardizedPath)
                        guard !ownershipState.protectedFiles.contains(processedURL) else {
                            continue
                        }
                        let itemIdentity = processed.item.deferredFileIdentity
                        for entry in currentJournalEntries {
                            let entryURL = ArchiveWriter.resolveAppSupportPath(
                                entry.path,
                                appSupportRoot: appSupportRoot
                            )
                            let entryStandardized = entryURL.standardizedFileURL.path
                            let pathMatches = entryStandardized == processed.standardizedPath
                                || (entry.fileIdentity != nil && entry.fileIdentity == itemIdentity)
                            guard pathMatches else { continue }
                            if let entryIdentity = entry.fileIdentity,
                               let itemIdentity,
                               entryIdentity != itemIdentity {
                                continue
                            }
                            if processed.wasReplaced {
                                matchingEntries.insert(entry)
                            } else {
                                let meetingMatches = manifestTargetMeetingIDs.isEmpty
                                    ? !excludedMeetingIDs.contains(entry.meetingID)
                                    : manifestTargetMeetingIDs.contains(entry.meetingID)
                                if meetingMatches {
                                    matchingEntries.insert(entry)
                                }
                            }
                        }
                    }

                    if !matchingEntries.isEmpty {
                        try PendingRefinedOverlayCleanupJournal.prune(
                            entriesToRemove: matchingEntries,
                            appSupportRoot: appSupportRoot,
                            fileManager: fileManager
                        )
                        report.prunedJournalEntries += matchingEntries.count
                    }
                } catch {
                    for processed in processedForJournalPrune {
                        remaining.append(processed.item)
                        if processed.wasReplaced {
                            retiredInDir = max(0, retiredInDir - 1)
                        } else {
                            finalizedInDir = max(0, finalizedInDir - 1)
                        }
                    }
                    if report.failureReason == nil {
                        report.failureReason = "Could not prune pending overlay cleanup journal before retiring committed manifest: \(error.localizedDescription)"
                    }
                }
            }

            report.finalizedItems += finalizedInDir
            report.retiredPreservedItems += retiredInDir

            if remaining.isEmpty {
                if StagedFileRemoval.removeStagingDirectoryCompletely(dirURL, fileManager: fileManager) {
                    report.finalizedStagingDirectories += 1
                } else {
                    report.unresolvedCommittedManifestCount += 1
                    report.unresolvedPaths.insert(dirURL.standardizedFileURL.path)
                }
            } else {
                if remaining != workingItems {
                    let updated = StagedRemovalManifest(
                        version: effectiveManifest.version,
                        state: .committed,
                        operationKind: effectiveManifest.operationKind,
                        targetMeetingIDs: effectiveManifest.targetMeetingIDs,
                        targetReverts: effectiveManifest.targetReverts,
                        items: remaining
                    )
                    try? StagedFileRemoval.writeManifestAtomically(
                        updated,
                        to: manifestURL,
                        fileManager: fileManager
                    )
                }
                report.pendingItems += remaining.count
                report.unresolvedCommittedManifestCount += 1
                recordUnresolvedItemPaths(remaining, into: &report.unresolvedPaths)
            }
        }

        // Reconcile leftover PendingRefinedOverlayCleanupJournal entries using the checked
        // live SwiftData ownership snapshot.
        let journalEntries: [PendingRefinedOverlayCleanupEntry]
        do {
            journalEntries = try PendingRefinedOverlayCleanupJournal.readEntries(
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
        } catch {
            report.failureReason = report.failureReason
                ?? "Could not read pending overlay cleanup journal: \(error.localizedDescription)"
            return report
        }

        if !journalEntries.isEmpty {
            var prunable = Set<PendingRefinedOverlayCleanupEntry>()

            for entry in journalEntries where !excludedMeetingIDs.contains(entry.meetingID) {
                let trimmed = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    prunable.insert(entry)
                    continue
                }
                let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
                let standardized = url.standardizedFileURL.path
                // Never remove a file still referenced by any live meeting row (case-, symlink-,
                // and inode-aware).
                guard !ownershipState.protectedFiles.contains(url) else { continue }
                // Never unlink a replacement file that deferred verification just preserved;
                // retire its stale journal entry instead.
                if preservedReplacedPaths.contains(standardized) {
                    if !report.unresolvedPaths.contains(standardized) {
                        prunable.insert(entry)
                    }
                    continue
                }
                // Do not touch paths still referenced by an unresolved manifest entry.
                guard !report.unresolvedPaths.contains(standardized) else { continue }

                if let expectedIdentity = entry.fileIdentity {
                    switch StagedFileRemoval.verifyAndUnlinkFile(
                        at: url,
                        expectedIdentity: expectedIdentity,
                        existingClaimedPath: entry.claimedPath,
                        protectedFiles: ownershipState.protectedFiles,
                        persistClaimedPath: { newClaimedPath in
                            try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                                newClaimedPath,
                                for: entry,
                                appSupportRoot: appSupportRoot,
                                fileManager: fileManager
                            )
                        },
                        fileManager: fileManager
                    ) {
                    case .unlinkedOrMissing:
                        prunable.insert(entry)
                    case .retiredPreserved(let wasReplaced):
                        if wasReplaced {
                            report.retiredPreservedItems += 1
                            prunable.insert(entry)
                        }
                    case .failed:
                        report.pendingItems += 1
                        report.unresolvedPaths.insert(standardized)
                    }
                } else {
                    // Legacy / unverified entry with `fileIdentity == nil`: NEVER authorize
                    // path-only deletion of an occupant on disk. Retire cleanly if already absent
                    // (`ENOENT`) or preserve the unverified occupant untouched and retire the
                    // legacy entry.
                    var st = Darwin.stat()
                    let statRC = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.lstat(ptr, &st)
                    }
                    if statRC == 0 {
                        report.retiredPreservedItems += 1
                        prunable.insert(entry)
                    } else if errno == ENOENT {
                        prunable.insert(entry)
                    } else {
                        report.pendingItems += 1
                        report.unresolvedPaths.insert(standardized)
                    }
                }
            }

            if !prunable.isEmpty {
                do {
                    try PendingRefinedOverlayCleanupJournal.prune(
                        entriesToRemove: prunable,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                    report.prunedJournalEntries += prunable.count
                } catch {
                    // Retain journal entries for future retry if journal write fails and surface
                    // unresolved state so callers know cleanup did not complete.
                    if report.failureReason == nil {
                        report.failureReason = "Could not prune pending overlay cleanup journal: \(error.localizedDescription)"
                    }
                }
            }
        }

        return report
    }

    private static func didDatabaseCommit(
        manifest: StagedRemovalManifest,
        ownershipState: MeetingArtifactOwnershipState
    ) -> Bool {
        switch manifest.operationKind {
        case .delete:
            return !manifest.targetMeetingIDs.isEmpty
                && manifest.targetMeetingIDs.allSatisfy { !ownershipState.liveMeetingIDs.contains($0) }
        case .revert:
            return !manifest.targetReverts.isEmpty
                && manifest.targetReverts.allSatisfy { expectation in
                    !ownershipState.liveMeetingIDs.contains(expectation.meetingID)
                        || ownershipState.liveRefinedPathByMeetingID[expectation.meetingID] != expectation.previousRefinedPath
                }
        }
    }

    private static func recordUnresolvedItemPaths(
        _ items: [StagedRemovalManifest.Item],
        into unresolvedPaths: inout Set<String>
    ) {
        for item in items {
            if !item.originalPath.isEmpty {
                unresolvedPaths.insert(URL(fileURLWithPath: item.originalPath).standardizedFileURL.path)
            }
            if !item.stagedPath.isEmpty {
                unresolvedPaths.insert(URL(fileURLWithPath: item.stagedPath).standardizedFileURL.path)
            }
            if let claimedPath = item.claimedPath, !claimedPath.isEmpty {
                unresolvedPaths.insert(URL(fileURLWithPath: claimedPath).standardizedFileURL.path)
            }
        }
    }

    static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    fileprivate static func ensureRootDirectory(
        _ directory: URL,
        fileManager: FileManager = .default
    ) throws {
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    fileprivate static func writeSecureAtomically(
        _ data: Data,
        to url: URL,
        fileManager: FileManager = .default
    ) throws {
        let parentDir = url.deletingLastPathComponent()
        try ensureRootDirectory(parentDir, fileManager: fileManager)

        let tempURL = parentDir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [
                    NSFilePathErrorKey: tempURL.path,
                    NSLocalizedDescriptionKey: "Could not create temp file for \(url.lastPathComponent) (errno \(errno))"
                ]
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
                    let writeErr = errno
                    if writeErr == EINTR { continue }
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(writeErr),
                        userInfo: [
                            NSFilePathErrorKey: tempURL.path,
                            NSLocalizedDescriptionKey: "Write failed for \(url.lastPathComponent) (errno \(writeErr))"
                        ]
                    )
                }
                offset += written
                remaining -= written
            }
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0,
              Darwin.fsync(fd) == 0 else {
            let syncErr = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(syncErr),
                userInfo: [
                    NSFilePathErrorKey: tempURL.path,
                    NSLocalizedDescriptionKey: "fchmod/fsync failed for \(url.lastPathComponent) (errno \(syncErr))"
                ]
            )
        }

        guard Darwin.close(fd) == 0 else {
            let closeErr = errno
            fdOpen = false
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(closeErr),
                userInfo: [
                    NSFilePathErrorKey: tempURL.path,
                    NSLocalizedDescriptionKey: "close failed for \(url.lastPathComponent) (errno \(closeErr))"
                ]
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
            let renameErr = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(renameErr),
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "rename failed for \(url.lastPathComponent) (errno \(renameErr))"
                ]
            )
        }
        moved = true
        excludeFromBackup(url)
    }
}

/// Immutable regular-file identity fingerprint (`st_dev`, `st_ino`, `st_size`, `st_mtimespec`,
/// and `SHA256`) captured prior to commit/journaling so deferred or journal-driven cleanup can
/// verify exact identity after an atomic sibling claim and never unlink a replacement file.
struct DeferredFileIdentity: Codable, Hashable, Sendable {
    let fileDevice: UInt64
    let fileInode: UInt64
    let fileSize: Int64
    let fileModTimeSec: Int64
    let fileModTimeNsec: Int64
    let fileSHA256: String
}

/// Durable pending-cleanup journal (`pending_refined_overlay_cleanup.json`, `0o600`,
/// Time Machine excluded) recording `(meetingID, oldPath)`, optional `fileIdentity`, and optional
/// durably persisted `claimedPath` whenever a refinement or revert replaces or clears
/// `refinedTranscriptPath`. Must be accessed while holding `MeetingArtifactCoordinator`'s exclusive lock.
struct PendingRefinedOverlayCleanupEntry: Codable, Hashable, Sendable {
    let meetingID: UUID
    let path: String
    let fileIdentity: DeferredFileIdentity?
    let claimedPath: String?

    init(
        meetingID: UUID,
        path: String,
        fileIdentity: DeferredFileIdentity? = nil,
        claimedPath: String? = nil
    ) {
        self.meetingID = meetingID
        self.path = path
        self.fileIdentity = fileIdentity
        self.claimedPath = claimedPath
    }

    func withClaimedPath(_ claimedPath: String?) -> PendingRefinedOverlayCleanupEntry {
        PendingRefinedOverlayCleanupEntry(
            meetingID: meetingID,
            path: path,
            fileIdentity: fileIdentity,
            claimedPath: claimedPath
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.meetingID == rhs.meetingID && lhs.path == rhs.path
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(meetingID)
        hasher.combine(path)
    }
}

enum PendingRefinedOverlayCleanupJournal {
    typealias Entry = PendingRefinedOverlayCleanupEntry

    private struct Document: Codable, Sendable {
        var version: Int = 1
        var entries: [PendingRefinedOverlayCleanupEntry]
    }

    private static let testHooksLock = NSLock()
    private static var _beforePruneForTesting: (@Sendable (_ entries: Set<PendingRefinedOverlayCleanupEntry>) throws -> Void)?

    static var beforePruneForTesting: (@Sendable (_ entries: Set<PendingRefinedOverlayCleanupEntry>) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _beforePruneForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _beforePruneForTesting = newValue
        }
    }

    static func readEntries(
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws -> [PendingRefinedOverlayCleanupEntry] {
        _ = fileManager
        let url = MeetingArtifactCoordinator.pendingCleanupJournalURL(appSupportRoot: appSupportRoot)
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(Document.self, from: data)
            return decoded.entries
        } catch {
            if ArchiveWriter.isFileNotFoundError(error) {
                return []
            }
            throw error
        }
    }

    /// Durably appends `(meetingID, path)` with exact regular-file `fileIdentity` if not already
    /// recorded.
    ///
    /// - When `fileIdentity` is `nil` and `captureIdentityIfAvailable` is `true` (all production
    ///   callers):
    ///   - If `lstat` returns `ENOENT` (or `open` races to `ENOENT`), the file is already gone —
    ///     returns `false` cleanly WITHOUT writing any journal entry.
    ///   - If capturing `fileIdentity` fails with any non-`ENOENT` error (e.g. `EACCES`, symlink,
    ///     unreadable file), throws that error instead of writing a `fileIdentity == nil` entry.
    /// - Returns `true` if a new entry was inserted, `false` if already present, empty, or absent.
    @discardableResult
    static func record(
        meetingID: UUID,
        path: String,
        fileIdentity: DeferredFileIdentity? = nil,
        captureIdentityIfAvailable: Bool = true,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let resolvedIdentity: DeferredFileIdentity?
        if let fileIdentity {
            resolvedIdentity = fileIdentity
        } else if captureIdentityIfAvailable {
            let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
            var st = Darwin.stat()
            let lstatRC = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &st)
            }
            if lstatRC != 0 {
                let code = errno
                if code == ENOENT {
                    return false
                }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [
                        NSFilePathErrorKey: url.path,
                        NSLocalizedDescriptionKey: "Could not stat pending cleanup file (errno \(code))"
                    ]
                )
            }
            switch try StagedFileRemoval.captureDeferredFileIdentity(at: url) {
            case .missing:
                return false
            case .identity(let captured):
                resolvedIdentity = captured
            }
        } else {
            resolvedIdentity = nil
        }

        var entries = try readEntries(appSupportRoot: appSupportRoot, fileManager: fileManager)
        let entry = PendingRefinedOverlayCleanupEntry(
            meetingID: meetingID,
            path: trimmed,
            fileIdentity: resolvedIdentity
        )
        if let existingIndex = entries.firstIndex(of: entry) {
            if entries[existingIndex].fileIdentity == nil, let resolvedIdentity {
                entries[existingIndex] = PendingRefinedOverlayCleanupEntry(
                    meetingID: meetingID,
                    path: trimmed,
                    fileIdentity: resolvedIdentity,
                    claimedPath: entries[existingIndex].claimedPath
                )
                try writeEntries(entries, appSupportRoot: appSupportRoot, fileManager: fileManager)
            }
            return false
        }
        entries.append(entry)
        try writeEntries(entries, appSupportRoot: appSupportRoot, fileManager: fileManager)
        return true
    }

    /// Durably updates `claimedPath` on an existing journal entry before/after an atomic sibling claim.
    static func updateClaimedPath(
        _ claimedPath: String?,
        for entry: PendingRefinedOverlayCleanupEntry,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        var entries = try readEntries(appSupportRoot: appSupportRoot, fileManager: fileManager)
        guard let existingIndex = entries.firstIndex(of: entry) else {
            if claimedPath != nil {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ENOENT),
                    userInfo: [
                        NSFilePathErrorKey: entry.path,
                        NSLocalizedDescriptionKey: "Cannot persist claimedPath for absent journal entry \(entry.path)"
                    ]
                )
            }
            return
        }
        if entries[existingIndex].claimedPath == claimedPath {
            return
        }
        entries[existingIndex] = entries[existingIndex].withClaimedPath(claimedPath)
        try writeEntries(entries, appSupportRoot: appSupportRoot, fileManager: fileManager)
    }

    /// Removes a specific `(meetingID, path)` entry from the journal.
    static func remove(
        meetingID: UUID,
        path: String,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target = PendingRefinedOverlayCleanupEntry(meetingID: meetingID, path: trimmed)
        try prune(entriesToRemove: [target], appSupportRoot: appSupportRoot, fileManager: fileManager)
    }

    static func entries(
        forMeetingIDs meetingIDs: Set<UUID>,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws -> [PendingRefinedOverlayCleanupEntry] {
        guard !meetingIDs.isEmpty else { return [] }
        let all = try readEntries(appSupportRoot: appSupportRoot, fileManager: fileManager)
        return all.filter { meetingIDs.contains($0.meetingID) }
    }

    static func prune(
        entriesToRemove: Set<PendingRefinedOverlayCleanupEntry>,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        guard !entriesToRemove.isEmpty else { return }
        let existing = try readEntries(appSupportRoot: appSupportRoot, fileManager: fileManager)
        let remaining = existing.filter { !entriesToRemove.contains($0) }
        guard remaining.count != existing.count else { return }
        try Self.beforePruneForTesting?(entriesToRemove)
        try writeEntries(remaining, appSupportRoot: appSupportRoot, fileManager: fileManager)
    }

    private static func writeEntries(
        _ entries: [PendingRefinedOverlayCleanupEntry],
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        let url = MeetingArtifactCoordinator.pendingCleanupJournalURL(appSupportRoot: appSupportRoot)
        if entries.isEmpty {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                if !ArchiveWriter.isFileNotFoundError(error) {
                    throw error
                }
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(entries: entries))
        try MeetingArtifactCoordinator.writeSecureAtomically(data, to: url, fileManager: fileManager)
    }
}

/// Filesystem-aware set of protected file paths and POSIX `(st_dev, st_ino)` pairs.
/// Protects surviving meetings' artifacts across macOS case-insensitive APFS/HFS+ path
/// variants (e.g. `Shared.m4a` vs `shared.m4a`), symlinks, and hardlinks.
struct ProtectedFileSet: Sendable, Equatable {
    struct FileInodeKey: Hashable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    static let empty = ProtectedFileSet()

    private(set) var standardizedPaths: Set<String> = []
    private(set) var resolvedPaths: Set<String> = []
    private(set) var canonicalPaths: Set<String> = []
    private(set) var inodes: Set<FileInodeKey> = []

    var isEmpty: Bool {
        standardizedPaths.isEmpty && resolvedPaths.isEmpty && canonicalPaths.isEmpty && inodes.isEmpty
    }

    init() {}

    init(urls: some Sequence<URL>) {
        for url in urls {
            insert(url)
        }
    }

    init(paths: some Sequence<String>, appSupportRoot: URL) {
        for raw in paths {
            insert(path: raw, appSupportRoot: appSupportRoot)
        }
    }

    mutating func insert(path rawPath: String, appSupportRoot: URL) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
        insert(url)
    }

    mutating func insert(_ url: URL) {
        let standardized = url.standardizedFileURL.path
        standardizedPaths.insert(standardized)

        let resolvedURL = url.resolvingSymlinksInPath()
        let resolved = resolvedURL.standardizedFileURL.path
        resolvedPaths.insert(resolved)

        if let canonical = Self.canonicalPath(for: url) {
            canonicalPaths.insert(canonical)
        }

        var lstatBuf = Darwin.stat()
        let lstatOK = url.withUnsafeFileSystemRepresentation { ptr -> Bool in
            guard let ptr else { return false }
            return Darwin.lstat(ptr, &lstatBuf) == 0
        }
        if lstatOK {
            inodes.insert(Self.inodeKey(from: lstatBuf))
            if (lstatBuf.st_mode & S_IFMT) == S_IFLNK {
                var targetStatBuf = Darwin.stat()
                let targetStatOK = resolvedURL.withUnsafeFileSystemRepresentation { ptr -> Bool in
                    guard let ptr else { return false }
                    return Darwin.lstat(ptr, &targetStatBuf) == 0
                }
                if targetStatOK {
                    inodes.insert(Self.inodeKey(from: targetStatBuf))
                }
            }
        }
    }

    mutating func formUnion(_ other: ProtectedFileSet) {
        standardizedPaths.formUnion(other.standardizedPaths)
        resolvedPaths.formUnion(other.resolvedPaths)
        canonicalPaths.formUnion(other.canonicalPaths)
        inodes.formUnion(other.inodes)
    }

    func union(_ other: ProtectedFileSet) -> ProtectedFileSet {
        var copy = self
        copy.formUnion(other)
        return copy
    }

    func contains(_ url: URL) -> Bool {
        guard !isEmpty else { return false }

        let standardized = url.standardizedFileURL.path
        if standardizedPaths.contains(standardized) {
            return true
        }

        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedPaths.contains(resolved) {
            return true
        }

        if let canonical = Self.canonicalPath(for: url),
           canonicalPaths.contains(canonical) {
            return true
        }

        if !inodes.isEmpty {
            var st = Darwin.stat()
            let statOK = url.withUnsafeFileSystemRepresentation { ptr -> Bool in
                guard let ptr else { return false }
                return Darwin.lstat(ptr, &st) == 0
            }
            if statOK && inodes.contains(Self.inodeKey(from: st)) {
                return true
            }
        }

        return false
    }

    func contains(path rawPath: String, appSupportRoot: URL) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
        return contains(url)
    }

    func intersects(_ other: ProtectedFileSet) -> Bool {
        guard !isEmpty && !other.isEmpty else { return false }
        if !standardizedPaths.isDisjoint(with: other.standardizedPaths) { return true }
        if !resolvedPaths.isDisjoint(with: other.resolvedPaths) { return true }
        if !canonicalPaths.isDisjoint(with: other.canonicalPaths) { return true }
        if !inodes.isDisjoint(with: other.inodes) { return true }
        return false
    }

    private static func canonicalPath(for url: URL) -> String? {
        if let canonical = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
           !canonical.isEmpty {
            return canonical
        }
        return nil
    }

    private static func inodeKey(from statBuf: Darwin.stat) -> FileInodeKey {
        FileInodeKey(
            device: UInt64(UInt32(bitPattern: statBuf.st_dev)),
            inode: UInt64(statBuf.st_ino)
        )
    }
}

/// Filesystem-aware set of directory entries (NEVER matching by target file inode).
/// Used to deduplicate paths already staged within a single `StagedFileRemoval` transaction so
/// case-variant spellings of the same directory entry (`Foo.m4a` vs `foo.m4a`) and symlinked
/// parent directories deduplicate cleanly even after `rename(2)` moves the entry out, while two
/// distinct hard links to the same inode (`linkA` and `linkB`) remain distinct and are both staged.
struct DirectoryEntrySet: Sendable, Equatable {
    struct EntryKey: Hashable, Sendable {
        let parentDevice: UInt64
        let parentInode: UInt64
        let normalizedName: String
    }

    static let empty = DirectoryEntrySet()

    private(set) var standardizedPaths: Set<String> = []
    private(set) var canonicalPaths: Set<String> = []
    private(set) var directoryEntries: Set<EntryKey> = []

    var isEmpty: Bool {
        standardizedPaths.isEmpty && canonicalPaths.isEmpty && directoryEntries.isEmpty
    }

    init() {}

    init(urls: some Sequence<URL>) {
        for url in urls {
            insert(url)
        }
    }

    mutating func insert(path rawPath: String, appSupportRoot: URL) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
        insert(url)
    }

    mutating func insert(_ url: URL) {
        let standardizedURL = url.standardizedFileURL
        standardizedPaths.insert(standardizedURL.path)

        if let canonical = Self.canonicalPath(for: standardizedURL) {
            canonicalPaths.insert(canonical)
        }
        if let entryKey = Self.entryKey(for: standardizedURL) {
            directoryEntries.insert(entryKey)
        }
    }

    mutating func formUnion(_ other: DirectoryEntrySet) {
        standardizedPaths.formUnion(other.standardizedPaths)
        canonicalPaths.formUnion(other.canonicalPaths)
        directoryEntries.formUnion(other.directoryEntries)
    }

    func contains(_ url: URL) -> Bool {
        guard !isEmpty else { return false }

        let standardizedURL = url.standardizedFileURL
        if standardizedPaths.contains(standardizedURL.path) {
            return true
        }
        if !canonicalPaths.isEmpty,
           let canonical = Self.canonicalPath(for: standardizedURL),
           canonicalPaths.contains(canonical) {
            return true
        }
        if !directoryEntries.isEmpty,
           let entryKey = Self.entryKey(for: standardizedURL),
           directoryEntries.contains(entryKey) {
            return true
        }
        return false
    }

    private static func canonicalPath(for url: URL) -> String? {
        if let canonical = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
           !canonical.isEmpty {
            return canonical
        }
        return nil
    }

    private static func entryKey(for standardizedURL: URL) -> EntryKey? {
        let name = standardizedURL.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else {
            return nil
        }
        let parentURL = standardizedURL.deletingLastPathComponent()
        var parentStat = Darwin.stat()
        let statOK = parentURL.withUnsafeFileSystemRepresentation { ptr -> Bool in
            guard let ptr else { return false }
            return Darwin.fstatat(AT_FDCWD, ptr, &parentStat, 0) == 0
        }
        guard statOK else { return nil }

        let caseSensitive = (try? parentURL
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames) ?? true
        let canonicalName = name.precomposedStringWithCanonicalMapping
        let normalizedName = caseSensitive ? canonicalName : canonicalName.lowercased()
        return EntryKey(
            parentDevice: UInt64(UInt32(bitPattern: parentStat.st_dev)),
            parentInode: UInt64(parentStat.st_ino),
            normalizedName: normalizedName
        )
    }
}

/// Lightweight snapshot of a surviving meeting's owned file paths used by
/// `MeetingArtifactCoordinator.reconcileStagedRemovals` to verify commit state and
/// avoid deleting any path still referenced by an active meeting row.
struct MeetingArtifactOwnershipSnapshot: Sendable, Equatable {
    let id: UUID
    let markdownPath: String?
    let originalTranscriptPath: String?
    let refinedTranscriptPath: String?
    let audioPath: String?
    let activeJSONLPath: String?
}

/// Checked SwiftData ownership snapshot passed to `MeetingArtifactCoordinator.reconcileStagedRemovals`.
/// Captures all live meeting IDs, normalized live refined overlay paths, and filesystem-aware
/// protected file sets (canonical paths + POSIX `(st_dev, st_ino)` pairs).
struct MeetingArtifactOwnershipState: Sendable, Equatable {
    static let empty = MeetingArtifactOwnershipState(
        snapshots: [],
        appSupportRoot: URL(fileURLWithPath: "/")
    )

    let snapshots: [MeetingArtifactOwnershipSnapshot]
    let liveMeetingIDs: Set<UUID>
    /// Normalized standardized path of each live meeting's non-empty `refinedTranscriptPath`.
    let liveRefinedPathByMeetingID: [UUID: String]
    /// Filesystem-aware set of all persisted files currently owned by any live meeting.
    let protectedFiles: ProtectedFileSet
    /// Standardized paths of all persisted files currently owned by any live meeting.
    var protectedPaths: Set<String> { protectedFiles.standardizedPaths }
    /// Pre-captured per-meeting protected file sets (preserving pre-staging inodes and canonical paths).
    private let ownedFilesByMeetingID: [UUID: ProtectedFileSet]

    init(
        snapshots: [MeetingArtifactOwnershipSnapshot],
        appSupportRoot: URL
    ) {
        self.snapshots = snapshots
        var liveIDs = Set<UUID>()
        var refinedByID: [UUID: String] = [:]
        var allProtected = ProtectedFileSet()
        var perMeeting: [UUID: ProtectedFileSet] = [:]

        for snapshot in snapshots {
            liveIDs.insert(snapshot.id)
            if let refined = snapshot.refinedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !refined.isEmpty {
                let standardizedRefined = ArchiveWriter.resolveAppSupportPath(
                    refined,
                    appSupportRoot: appSupportRoot
                ).standardizedFileURL.path
                refinedByID[snapshot.id] = standardizedRefined
            }
            let snapshotFiles = Self.ownedFiles(for: snapshot, appSupportRoot: appSupportRoot)
            allProtected.formUnion(snapshotFiles)
            perMeeting[snapshot.id, default: .empty].formUnion(snapshotFiles)
        }

        self.liveMeetingIDs = liveIDs
        self.liveRefinedPathByMeetingID = refinedByID
        self.protectedFiles = allProtected
        self.ownedFilesByMeetingID = perMeeting
    }

    static func ownedFiles(
        for snapshot: MeetingArtifactOwnershipSnapshot,
        appSupportRoot: URL
    ) -> ProtectedFileSet {
        var files = ProtectedFileSet()
        let derivedOriginal = snapshot.markdownPath
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : ArchiveWriter.originalTranscriptRelativePath(for: $0) }
        for rawPath in [
            snapshot.markdownPath,
            snapshot.originalTranscriptPath,
            derivedOriginal,
            snapshot.refinedTranscriptPath,
            snapshot.audioPath,
            snapshot.activeJSONLPath,
        ] {
            guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { continue }
            files.insert(path: trimmed, appSupportRoot: appSupportRoot)
        }
        return files
    }

    static func standardizedOwnedPaths(
        for snapshot: MeetingArtifactOwnershipSnapshot,
        appSupportRoot: URL
    ) -> Set<String> {
        ownedFiles(for: snapshot, appSupportRoot: appSupportRoot).standardizedPaths
    }

    func protectedFiles(excludingMeetingIDs excludedIDs: Set<UUID>) -> ProtectedFileSet {
        guard !excludedIDs.isEmpty else { return protectedFiles }
        var result = ProtectedFileSet()
        for (id, files) in ownedFilesByMeetingID where !excludedIDs.contains(id) {
            result.formUnion(files)
        }
        return result
    }

    func protectedPaths(
        excludingMeetingIDs excludedIDs: Set<UUID>,
        appSupportRoot: URL
    ) -> Set<String> {
        _ = appSupportRoot
        return protectedFiles(excludingMeetingIDs: excludedIDs).standardizedPaths
    }
}

/// Structured result returned by `MeetingArtifactCoordinator.reconcileStagedRemovals`.
struct ReconcileStagedRemovalsReport: Sendable, Equatable {
    var restoredStagingDirectories: Int = 0
    var restoredItems: Int = 0
    var finalizedStagingDirectories: Int = 0
    var finalizedItems: Int = 0
    var retiredPreservedItems: Int = 0
    var pendingItems: Int = 0
    var prunedJournalEntries: Int = 0
    var unresolvedStagingManifestCount: Int = 0
    var unresolvedCommittedManifestCount: Int = 0
    var unresolvedPaths: Set<String> = []
    var failureReason: String? = nil

    var hasUnresolvedPendingState: Bool {
        failureReason != nil
            || unresolvedStagingManifestCount > 0
            || unresolvedCommittedManifestCount > 0
            || pendingItems > 0
            || !unresolvedPaths.isEmpty
    }

    var succeeded: Bool {
        !hasUnresolvedPendingState
    }

    /// Returns `true` when reconciliation failed, left any unresolved `.staging` restore manifest,
    /// left an unresolved manifest overlapping `targetPaths`, or (when `requireAllCommittedResolved`
    /// is set) left any unresolved `.committed` manifest.
    func blocksOperation(
        targetingPaths targetPaths: Set<String> = [],
        requireAllCommittedResolved: Bool = false
    ) -> Bool {
        if failureReason != nil || unresolvedStagingManifestCount > 0 {
            return true
        }
        if requireAllCommittedResolved && unresolvedCommittedManifestCount > 0 {
            return true
        }
        if !targetPaths.isEmpty && !unresolvedPaths.isDisjoint(with: targetPaths) {
            return true
        }
        return false
    }
}

typealias ReconcileResult = ReconcileStagedRemovalsReport

/// Durable write-ahead manifest (`manifest.json`, `0o600`, Time Machine excluded) stored inside
/// each `.staged-delete-<UUID>` directory so crash recovery can verify SwiftData commit state,
/// either restoring pre-commit staged files or completing post-commit finalization without
/// relying on in-memory state.
struct StagedRemovalManifest: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        case staging
        case committed
    }

    enum OperationKind: String, Codable, Sendable {
        case delete
        case revert
    }

    struct RevertExpectation: Codable, Sendable, Equatable {
        let meetingID: UUID
        let previousRefinedPath: String
    }

    struct Item: Codable, Sendable, Equatable {
        let originalPath: String
        let stagedPath: String
        let stagedName: String
        let posixMode: Int?
        let hadUserImmutableFlag: Bool
        let isCrossDeviceDeferred: Bool
        let originalDevice: UInt64?
        let originalInode: UInt64?
        let fileDevice: UInt64?
        let fileInode: UInt64?
        let fileSize: Int64?
        let fileModTimeSec: Int64?
        let fileModTimeNsec: Int64?
        let fileSHA256: String?
        let claimedPath: String?

        init(
            originalPath: String,
            stagedPath: String,
            stagedName: String,
            posixMode: Int?,
            hadUserImmutableFlag: Bool,
            isCrossDeviceDeferred: Bool,
            originalDevice: UInt64? = nil,
            originalInode: UInt64? = nil,
            fileDevice: UInt64? = nil,
            fileInode: UInt64? = nil,
            fileSize: Int64? = nil,
            fileModTimeSec: Int64? = nil,
            fileModTimeNsec: Int64? = nil,
            fileSHA256: String? = nil,
            claimedPath: String? = nil
        ) {
            self.originalPath = originalPath
            self.stagedPath = stagedPath
            self.stagedName = stagedName
            self.posixMode = posixMode
            self.hadUserImmutableFlag = hadUserImmutableFlag
            self.isCrossDeviceDeferred = isCrossDeviceDeferred
            self.originalDevice = originalDevice
            self.originalInode = originalInode
            self.fileDevice = fileDevice
            self.fileInode = fileInode
            self.fileSize = fileSize
            self.fileModTimeSec = fileModTimeSec
            self.fileModTimeNsec = fileModTimeNsec
            self.fileSHA256 = fileSHA256
            self.claimedPath = claimedPath
        }

        func withClaimedPath(_ claimedPath: String?) -> Item {
            Item(
                originalPath: originalPath,
                stagedPath: stagedPath,
                stagedName: stagedName,
                posixMode: posixMode,
                hadUserImmutableFlag: hadUserImmutableFlag,
                isCrossDeviceDeferred: isCrossDeviceDeferred,
                originalDevice: originalDevice,
                originalInode: originalInode,
                fileDevice: fileDevice,
                fileInode: fileInode,
                fileSize: fileSize,
                fileModTimeSec: fileModTimeSec,
                fileModTimeNsec: fileModTimeNsec,
                fileSHA256: fileSHA256,
                claimedPath: claimedPath
            )
        }

        func withOriginalIdentity(device: UInt64, inode: UInt64, posixMode fallbackPOSIXMode: Int? = nil) -> Item {
            Item(
                originalPath: originalPath,
                stagedPath: stagedPath,
                stagedName: stagedName,
                posixMode: posixMode ?? fallbackPOSIXMode,
                hadUserImmutableFlag: hadUserImmutableFlag,
                isCrossDeviceDeferred: isCrossDeviceDeferred,
                originalDevice: device,
                originalInode: inode,
                fileDevice: fileDevice,
                fileInode: fileInode,
                fileSize: fileSize,
                fileModTimeSec: fileModTimeSec,
                fileModTimeNsec: fileModTimeNsec,
                fileSHA256: fileSHA256,
                claimedPath: claimedPath
            )
        }

        var deferredFileIdentity: DeferredFileIdentity? {
            guard let fileDevice,
                  let fileInode,
                  let fileSize,
                  let fileModTimeSec,
                  let fileModTimeNsec,
                  let fileSHA256,
                  !fileSHA256.isEmpty else {
                return nil
            }
            return DeferredFileIdentity(
                fileDevice: fileDevice,
                fileInode: fileInode,
                fileSize: fileSize,
                fileModTimeSec: fileModTimeSec,
                fileModTimeNsec: fileModTimeNsec,
                fileSHA256: fileSHA256
            )
        }
    }

    var version: Int
    var state: State
    var operationKind: OperationKind
    var targetMeetingIDs: [UUID]
    var targetReverts: [RevertExpectation]
    var items: [Item]

    init(
        version: Int = 2,
        state: State,
        operationKind: OperationKind = .delete,
        targetMeetingIDs: [UUID] = [],
        targetReverts: [RevertExpectation] = [],
        items: [Item]
    ) {
        self.version = version
        self.state = state
        self.operationKind = operationKind
        self.targetMeetingIDs = targetMeetingIDs
        self.targetReverts = targetReverts
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case state
        case operationKind
        case targetMeetingIDs
        case targetReverts
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.state = try container.decode(State.self, forKey: .state)
        self.operationKind = try container.decodeIfPresent(OperationKind.self, forKey: .operationKind) ?? .delete
        self.targetMeetingIDs = try container.decodeIfPresent([UUID].self, forKey: .targetMeetingIDs) ?? []
        self.targetReverts = try container.decodeIfPresent([RevertExpectation].self, forKey: .targetReverts) ?? []
        self.items = try container.decode([Item].self, forKey: .items)
    }
}

/// Operation metadata persisted in `manifest.json` before staging moves any files so crash
/// recovery can distinguish an uncommitted `.staging` manifest from a crash between
/// SwiftData `context.save()` and `markCommitted()`.
enum StagedRemovalOperation: Sendable, Equatable {
    case delete(meetingIDs: [UUID])
    case revert([StagedRemovalManifest.RevertExpectation])

    var operationKind: StagedRemovalManifest.OperationKind {
        switch self {
        case .delete: return .delete
        case .revert: return .revert
        }
    }

    var targetMeetingIDs: [UUID] {
        switch self {
        case .delete(let ids): return ids
        case .revert: return []
        }
    }

    var targetReverts: [StagedRemovalManifest.RevertExpectation] {
        switch self {
        case .delete: return []
        case .revert(let expectations): return expectations
        }
    }
}

enum StagedFileRemovalError: LocalizedError, Sendable, Equatable {
    case unsupportedArtifactFileType(path: String, fileTypeDescription: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedArtifactFileType(let path, let fileTypeDescription):
            return "Refusing to stage unsupported artifact file type (\(fileTypeDescription)) at \(path)"
        }
    }
}

/// Transactional two-phase file removal helper used across meeting deletion, retention purge,
/// empty-meeting purge, revert, and workspace clear.
///
/// - Phase 1 (`stageFile`): persists an atomic `manifest.json` (`state = "staging"` with
///   operation verification metadata) before moving each target file into a `0o700` staging
///   directory under the resolved app-support root via POSIX `rename(2)`. On `EXDEV`, first
///   attempts same-volume atomic staging to a sibling hidden file (`.resonant-staged-delete-<UUID>-<N>`);
///   if sibling staging is also unavailable, records `isCrossDeviceDeferred = true` along with
///   exact regular-file identity (`st_dev`, `st_ino`, `st_size`, `st_mtimespec`, `SHA256`) in
///   `manifest.json` before DB commit.
/// - Rollback (`rollback`): restores every staged file back to its exact `originalPath` with
///   exact POSIX mode and `UF_IMMUTABLE` flag. If ANY item fails to restore, retains the
///   unrecovered item(s) in `manifest.json`, preserves the staging directory intact, and
///   reports `succeeded == false` so `reconcileStagedRemovals` can retry once permissions recover.
/// - Phase 3 (`finalize`): atomically marks `manifest.json` `state = "committed"`, unlinks
///   all staged files / sibling files / verified deferred originals, and deletes the staging
///   directory ONLY if every unlink succeeds (or gets `ENOENT` / is safely retired). Any failed
///   unlink is retained in the committed manifest for row-independent retry via
///   `reconcileStagedRemovals`, and `finalize()` reports `succeeded == false`.
final class StagedFileRemoval: @unchecked Sendable {
    static let stagingDirectoryPrefix = ".staged-delete-"
    static let manifestFileName = "manifest.json"
    static let siblingStagingPrefix = ".resonant-staged-delete-"
    static let verifyClaimPrefix = ".resonant-verify-claim-"

    enum StageFileOutcome: Sendable, Equatable {
        case staged
        case alreadyMissing
    }

    enum StageJournalEntryOutcome: Sendable, Equatable {
        case staged
        case alreadyMissing
        case retiredPreserved
        case skippedProtected
    }

    struct RollbackResult: Sendable {
        let unrecoveredItems: [StagedRemovalManifest.Item]
        let directoryCleanupFailed: Bool

        var succeeded: Bool {
            unrecoveredItems.isEmpty && !directoryCleanupFailed
        }
    }

    struct FinalizeResult: Sendable {
        let failedOriginalPaths: Set<String>
        let failedStagedPaths: Set<String>
        let confirmedCleanedOriginalPaths: Set<String>
        let manifestUpdateError: String?
        let directoryCleanupFailed: Bool

        var succeeded: Bool {
            failedOriginalPaths.isEmpty
                && failedStagedPaths.isEmpty
                && manifestUpdateError == nil
                && !directoryCleanupFailed
        }
    }

    enum TestingRenameBehavior: Sendable {
        case normal
        case simulateEXDEV
        case simulateEXDEVForceDeferredUnlink
    }

    fileprivate enum DeferredUnlinkOutcome: Sendable, Equatable {
        case unlinkedOrMissing
        case retiredPreserved(wasReplaced: Bool)
        case failed
    }

    fileprivate enum CaptureDeferredIdentityResult {
        case identity(DeferredFileIdentity)
        case missing
    }

    private enum ClaimedFileVerification {
        case matched
        case mismatched
        case missing
        case failed(Int32)
    }

    private static let testHooksLock = NSLock()
    private static var _renameBehaviorForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) -> TestingRenameBehavior)?
    private static var _beforeClaimDeferredFileForTesting: (@Sendable (_ originalURL: URL, _ claimedURL: URL) throws -> Void)?
    #if DEBUG
    private static var _beforeStageRenameForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) throws -> Void)?
    private static var _afterStageRenameForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) -> Void)?
    private static var _afterClaimDeferredFileForTesting: (@Sendable (_ originalURL: URL, _ claimedURL: URL) throws -> Void)?
    private static var _restoreRenameBehaviorForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) -> TestingRenameBehavior)?
    private static var _afterRestoreRenameForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) throws -> Void)?
    private static var _afterRestoreTempChmodForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) throws -> Void)?
    private static var _afterOpenStagingDirForCleanupForTesting: (@Sendable (_ stagingDir: URL) -> Void)?
    private static var _beforeClearStagingChildFlagsForTesting: (@Sendable (_ stagingDir: URL, _ childName: String) -> Void)?
    #endif
    private static var _beforeUnlinkOnFinalizeForTesting: (@Sendable (_ url: URL) throws -> Void)?

    static var renameBehaviorForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) -> TestingRenameBehavior)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _renameBehaviorForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _renameBehaviorForTesting = newValue
        }
    }

    static var beforeClaimDeferredFileForTesting: (@Sendable (_ originalURL: URL, _ claimedURL: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _beforeClaimDeferredFileForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _beforeClaimDeferredFileForTesting = newValue
        }
    }

    #if DEBUG
    /// Debug-only hook invoked immediately BEFORE staging `rename(2)` (on both the primary
    /// `.staged-delete-*` rename path and the same-volume sibling rename path), allowing tests
    /// to deterministically exercise post-precheck TOCTOU substitutions.
    static var beforeStageRenameForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _beforeStageRenameForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _beforeStageRenameForTesting = newValue
        }
    }

    /// Debug-only hook invoked immediately AFTER staging `rename(2)` succeeds (before post-rename
    /// verification/reversion), allowing tests to deterministically inject an `EEXIST` occupant at
    /// `originalURL` during mismatch revert.
    static var afterStageRenameForTesting: (@Sendable (_ originalURL: URL, _ stagedURL: URL) -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _afterStageRenameForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _afterStageRenameForTesting = newValue
        }
    }

    /// Debug-only hook invoked immediately AFTER `renamex_np(originalPath, claimedPath, RENAME_EXCL)`
    /// succeeds. Throwing from this hook simulates an immediate process crash right after atomic claim,
    /// leaving `claimedPath` on disk and persisted in the manifest/journal without restoring or unlinking.
    static var afterClaimDeferredFileForTesting: (@Sendable (_ originalURL: URL, _ claimedURL: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _afterClaimDeferredFileForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _afterClaimDeferredFileForTesting = newValue
        }
    }

    /// Debug-only hook to simulate unexpected `EXDEV` when `restoreStagingItem` renames a staged
    /// file back to `originalURL`, verifying rollback retains `stagedPath` + manifest cleanly
    /// without creating any temp sibling files.
    static var restoreRenameBehaviorForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) -> TestingRenameBehavior)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _restoreRenameBehaviorForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _restoreRenameBehaviorForTesting = newValue
        }
    }

    /// Debug-only hook invoked immediately AFTER `renamex_np(stagedURL, originalURL, RENAME_EXCL)`
    /// succeeds inside `restoreStagingItem` and BEFORE post-rename `fchmod`/`fchflags` metadata
    /// restoration runs. Throwing simulates a crash between rename and metadata restoration.
    static var afterRestoreRenameForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _afterRestoreRenameForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _afterRestoreRenameForTesting = newValue
        }
    }

    /// Debug-only hook invoked immediately AFTER temporary permission relaxation (`chmod`/`fchmod`)
    /// inside `restoreStagingItem` and BEFORE `renamex_np(RENAME_EXCL)` runs. Throwing simulates an
    /// abrupt crash right after temporary permission relaxation without reverting the temporary mode.
    static var afterRestoreTempChmodForTesting: (@Sendable (_ stagedURL: URL, _ originalURL: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _afterRestoreTempChmodForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _afterRestoreTempChmodForTesting = newValue
        }
    }

    /// Debug-only hook invoked immediately AFTER `removeStagingDirectoryCompletely` opens and
    /// `fstat`s `stagingDir` with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW`, allowing tests to swap
    /// `stagingDir` on disk with a symlink to verify descriptor-pinned `*at()` cleanup never
    /// follows the swap.
    static var afterOpenStagingDirForCleanupForTesting: (@Sendable (_ stagingDir: URL) -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _afterOpenStagingDirForCleanupForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _afterOpenStagingDirForCleanupForTesting = newValue
        }
    }

    /// Debug-only hook invoked inside `unlinkNonDirectoryEntryAt` immediately AFTER `fstatat`
    /// detects an immutable `S_IFREG` entry and BEFORE opening a verified child descriptor for
    /// `fchflags`, allowing tests to swap the entry with an immutable directory.
    static var beforeClearStagingChildFlagsForTesting: (@Sendable (_ stagingDir: URL, _ childName: String) -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _beforeClearStagingChildFlagsForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _beforeClearStagingChildFlagsForTesting = newValue
        }
    }
    #endif

    static var beforeUnlinkOnFinalizeForTesting: (@Sendable (_ url: URL) throws -> Void)? {
        get {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            return _beforeUnlinkOnFinalizeForTesting
        }
        set {
            testHooksLock.lock()
            defer { testHooksLock.unlock() }
            _beforeUnlinkOnFinalizeForTesting = newValue
        }
    }

    private let appSupportRoot: URL
    private let operation: StagedRemovalOperation
    private let fileManager: FileManager
    private let stagingID = UUID().uuidString
    private var stagingDirectoryURL: URL?
    private var stagedItems: [StagedRemovalManifest.Item] = []
    private var stagedPaths = Set<String>()
    private var stagedDirectoryEntries = DirectoryEntrySet()
    private var stagedFiles = ProtectedFileSet()
    private var alreadyMissingPaths = Set<String>()
    private var retiredJournalPaths = Set<String>()
    private var nextItemIndex: Int = 0
    private var manifestState: StagedRemovalManifest.State = .staging

    var currentStagingDirectoryURLForTesting: URL? { stagingDirectoryURL }
    var stagedOriginalPaths: Set<String> { stagedPaths }
    var stagedFileSet: ProtectedFileSet { stagedFiles }

    func hasStaged(_ url: URL) -> Bool {
        stagedPaths.contains(url.standardizedFileURL.path) || stagedDirectoryEntries.contains(url)
    }

    init(
        appSupportRoot: URL,
        operation: StagedRemovalOperation = .delete(meetingIDs: []),
        fileManager: FileManager = .default
    ) {
        self.appSupportRoot = appSupportRoot
        self.operation = operation
        self.fileManager = fileManager
    }

    /// Stages a single file for transactional deletion. Missing files (`ENOENT`) are recorded
    /// as confirmed missing (`.alreadyMissing`). Any non-ENOENT error throws without altering
    /// the file.
    @discardableResult
    func stageFile(at url: URL) throws -> StageFileOutcome {
        let standardizedPath = url.standardizedFileURL.path
        if hasStaged(url) {
            return .staged
        }

        var st = Darwin.stat()
        let statResult = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.lstat(pathPtr, &st)
        }
        if statResult != 0 {
            let code = errno
            if code == ENOENT {
                alreadyMissingPaths.insert(standardizedPath)
                return .alreadyMissing
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }

        // Reject unsupported file types (directories, FIFOs, sockets, device nodes) BEFORE
        // creating any staging directory, writing any manifest item, or moving anything.
        let fileType = st.st_mode & S_IFMT
        guard fileType == S_IFREG || fileType == S_IFLNK else {
            throw StagedFileRemovalError.unsupportedArtifactFileType(
                path: url.path,
                fileTypeDescription: Self.fileTypeDescription(for: st.st_mode)
            )
        }

        // Capture filesystem-aware surviving-owner protection identity (canonical path + inode)
        // and directory-entry deduplication identity BEFORE rename(2) moves the file.
        var preMoveFileSet = ProtectedFileSet()
        preMoveFileSet.insert(url)
        var preMoveDirectoryEntries = DirectoryEntrySet()
        preMoveDirectoryEntries.insert(url)

        let originalDevice = Self.deviceID(from: st)
        let originalInode = UInt64(st.st_ino)
        let isSymlink = fileType == S_IFLNK
        let wasImmutable = !isSymlink && (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
        let originalPermissions: Int? = isSymlink ? nil : Int(st.st_mode & 0o7777)

        let stagingDir = try ensureStagingDirectory()
        let itemIndex = nextItemIndex
        nextItemIndex += 1
        let stagedName = "item-\(itemIndex)"
        let stagedURL = stagingDir.appendingPathComponent(stagedName)

        // Write-ahead manifest entry BEFORE modifying flags or renaming the file so a crash
        // at any point has durable metadata for commit verification or restoration.
        let initialItem = StagedRemovalManifest.Item(
            originalPath: url.path,
            stagedPath: stagedURL.path,
            stagedName: stagedName,
            posixMode: originalPermissions,
            hadUserImmutableFlag: wasImmutable,
            isCrossDeviceDeferred: false,
            originalDevice: originalDevice,
            originalInode: originalInode
        )
        stagedItems.append(initialItem)
        do {
            try persistManifest(state: .staging)
        } catch {
            stagedItems.removeLast()
            throw error
        }

        // Clear UF_IMMUTABLE before rename(2), restoring it if staging fails.
        if wasImmutable {
            do {
                try fileManager.setAttributes([.immutable: false], ofItemAtPath: url.path)
            } catch {
                stagedItems.removeLast()
                try? persistManifest(state: .staging)
                if ArchiveWriter.isFileNotFoundError(error) {
                    alreadyMissingPaths.insert(standardizedPath)
                    return .alreadyMissing
                }
                throw error
            }
        }

        let renameBehavior = Self.renameBehaviorForTesting?(url, stagedURL) ?? .normal
        let renameResult: Int32
        let renameErr: Int32
        switch renameBehavior {
        case .normal:
            #if DEBUG
            if let beforeRenameHook = Self.beforeStageRenameForTesting {
                do {
                    try beforeRenameHook(url, stagedURL)
                } catch {
                    if wasImmutable {
                        try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
                    }
                    stagedItems.removeLast()
                    try? persistManifest(state: .staging)
                    if stagedItems.isEmpty {
                        _ = cleanupStagingDirectory()
                    }
                    throw error
                }
            }
            #endif
            renameResult = url.withUnsafeFileSystemRepresentation { src in
                stagedURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.rename(src, dst)
                }
            }
            renameErr = renameResult == 0 ? 0 : errno
        case .simulateEXDEV, .simulateEXDEVForceDeferredUnlink:
            renameResult = -1
            renameErr = EXDEV
        }

        if renameResult == 0 {
            try verifyPostStageRenameOrRevert(
                originalURL: url,
                stagedURL: stagedURL,
                stagedName: stagedName,
                expectedDevice: originalDevice,
                expectedInode: originalInode
            )
            stagedPaths.insert(standardizedPath)
            stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
            stagedFiles.formUnion(preMoveFileSet)
            return .staged
        }

        if renameErr == ENOENT {
            stagedItems.removeLast()
            try? persistManifest(state: .staging)
            alreadyMissingPaths.insert(standardizedPath)
            return .alreadyMissing
        }

        if renameErr == EXDEV {
            // Step 1 on EXDEV: attempt same-volume atomic staging via a sibling hidden file in
            // the source directory so the file is moved out of its original path BEFORE DB commit.
            if renameBehavior != .simulateEXDEVForceDeferredUnlink {
                let siblingName = "\(Self.siblingStagingPrefix)\(stagingID)-\(itemIndex)"
                let siblingURL = url.deletingLastPathComponent().appendingPathComponent(siblingName)
                let siblingItem = StagedRemovalManifest.Item(
                    originalPath: url.path,
                    stagedPath: siblingURL.path,
                    stagedName: siblingName,
                    posixMode: originalPermissions,
                    hadUserImmutableFlag: wasImmutable,
                    isCrossDeviceDeferred: false,
                    originalDevice: originalDevice,
                    originalInode: originalInode
                )
                stagedItems[stagedItems.count - 1] = siblingItem
                do {
                    try persistManifest(state: .staging)
                } catch {
                    if wasImmutable {
                        try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
                    }
                    stagedItems.removeLast()
                    try? persistManifest(state: .staging)
                    throw error
                }

                #if DEBUG
                if let beforeRenameHook = Self.beforeStageRenameForTesting {
                    do {
                        try beforeRenameHook(url, siblingURL)
                    } catch {
                        if wasImmutable {
                            try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
                        }
                        stagedItems.removeLast()
                        try? persistManifest(state: .staging)
                        if stagedItems.isEmpty {
                            _ = cleanupStagingDirectory()
                        }
                        throw error
                    }
                }
                #endif
                let siblingRenameResult = url.withUnsafeFileSystemRepresentation { src in
                    siblingURL.withUnsafeFileSystemRepresentation { dst in
                        guard let src, let dst else { return Int32(-1) }
                        return Darwin.rename(src, dst)
                    }
                }
                if siblingRenameResult == 0 {
                    try verifyPostStageRenameOrRevert(
                        originalURL: url,
                        stagedURL: siblingURL,
                        stagedName: siblingName,
                        expectedDevice: originalDevice,
                        expectedInode: originalInode
                    )
                    stagedPaths.insert(standardizedPath)
                    stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
                    stagedFiles.formUnion(preMoveFileSet)
                    return .staged
                }
                let siblingErr = errno
                if siblingErr == ENOENT {
                    stagedItems.removeLast()
                    try? persistManifest(state: .staging)
                    alreadyMissingPaths.insert(standardizedPath)
                    return .alreadyMissing
                }
            }

            // Step 2 on EXDEV fallback: sibling staging was unavailable (or deferred fallback was
            // forced). Restore immutable flag on the untouched original, capture exact regular-file
            // identity + SHA256, and durably record `isCrossDeviceDeferred = true` in `manifest.json`
            // BEFORE DB commit.
            if wasImmutable {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
            }
            let identityResult: CaptureDeferredIdentityResult
            do {
                identityResult = try Self.captureDeferredFileIdentity(at: url)
            } catch {
                stagedItems.removeLast()
                try? persistManifest(state: .staging)
                throw error
            }
            let identity: DeferredFileIdentity
            switch identityResult {
            case .missing:
                stagedItems.removeLast()
                try? persistManifest(state: .staging)
                alreadyMissingPaths.insert(standardizedPath)
                return .alreadyMissing
            case .identity(let captured):
                identity = captured
            }

            let deferredItem = StagedRemovalManifest.Item(
                originalPath: url.path,
                stagedPath: "",
                stagedName: "",
                posixMode: originalPermissions,
                hadUserImmutableFlag: wasImmutable,
                isCrossDeviceDeferred: true,
                originalDevice: originalDevice,
                originalInode: originalInode,
                fileDevice: identity.fileDevice,
                fileInode: identity.fileInode,
                fileSize: identity.fileSize,
                fileModTimeSec: identity.fileModTimeSec,
                fileModTimeNsec: identity.fileModTimeNsec,
                fileSHA256: identity.fileSHA256
            )
            stagedItems[stagedItems.count - 1] = deferredItem
            do {
                try persistManifest(state: .staging)
            } catch {
                stagedItems.removeLast()
                try? persistManifest(state: .staging)
                throw error
            }
            stagedPaths.insert(standardizedPath)
            stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
            stagedFiles.formUnion(preMoveFileSet)
            return .staged
        }

        // Staging failed (e.g. EACCES on non-writable parent directory): restore immutable flag
        // on the original file before propagating the error.
        if wasImmutable {
            try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
        }
        stagedItems.removeLast()
        try? persistManifest(state: .staging)
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(renameErr),
            userInfo: [NSFilePathErrorKey: url.path]
        )
    }

    /// Post-rename TOCTOU verification executed immediately after staging `rename(2)` succeeds on
    /// either the primary `.staged-delete-*` path or the same-volume sibling path.
    ///
    /// Confirms the moved entry at `stagedURL` is STILL a supported type (`S_IFREG` or `S_IFLNK`)
    /// with the EXACT `(st_dev, st_ino)` observed during pre-check `lstat`. On any mismatch (e.g.,
    /// another process substituted a populated directory between pre-check and `rename`):
    /// - Immediately attempts `Darwin.renamex_np(stagedPath, originalPath, RENAME_EXCL)` to put
    ///   the swapped entry right back untouched.
    /// - If `renamex_np` succeeds: removes the reverted item from `stagedItems` and `manifest.json`
    ///   (cleaning up the staging dir if empty) and throws `.unsupportedArtifactFileType`.
    /// - If `renamex_np` fails (e.g., `EEXIST`): updates the persisted `.staging` manifest entry
    ///   with `movedStat`'s actual `(st_dev, st_ino)`, permissions, and `UF_IMMUTABLE` flag so
    ///   rollback / recovery preserves and restores it, and throws `.unsupportedArtifactFileType`.
    private func verifyPostStageRenameOrRevert(
        originalURL: URL,
        stagedURL: URL,
        stagedName: String,
        expectedDevice: UInt64,
        expectedInode: UInt64
    ) throws {
        #if DEBUG
        Self.afterStageRenameForTesting?(originalURL, stagedURL)
        #endif

        var movedStat = Darwin.stat()
        let movedStatRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &movedStat)
        }
        let movedStatErr = movedStatRC == 0 ? 0 : errno

        let movedType = movedStat.st_mode & S_IFMT
        let movedIsSupportedType = movedType == S_IFREG || movedType == S_IFLNK
        let movedDevice = Self.deviceID(from: movedStat)
        let movedInode = UInt64(movedStat.st_ino)

        if movedStatRC == 0,
           movedIsSupportedType,
           movedDevice == expectedDevice,
           movedInode == expectedInode {
            return
        }

        let mismatchDescription: String
        if movedStatRC != 0 {
            mismatchDescription = "unverifiable moved entry (errno \(movedStatErr))"
        } else if !movedIsSupportedType {
            mismatchDescription = Self.fileTypeDescription(for: movedStat.st_mode)
        } else {
            mismatchDescription = "concurrently replaced \(Self.fileTypeDescription(for: movedStat.st_mode))"
        }

        let revertRC = stagedURL.withUnsafeFileSystemRepresentation { src in
            originalURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
            }
        }
        if revertRC == 0 {
            if !stagedItems.isEmpty {
                stagedItems.removeLast()
            }
            try? persistManifest(state: .staging)
            if stagedItems.isEmpty {
                _ = cleanupStagingDirectory()
            }
            throw StagedFileRemovalError.unsupportedArtifactFileType(
                path: originalURL.path,
                fileTypeDescription: mismatchDescription
            )
        }

        if movedStatRC == 0, !stagedItems.isEmpty {
            let movedIsSymlink = movedType == S_IFLNK
            let movedImmutable = !movedIsSymlink && (movedStat.st_flags & UInt32(UF_IMMUTABLE)) != 0
            let movedPermissions: Int? = movedIsSymlink ? nil : Int(movedStat.st_mode & 0o7777)
            stagedItems[stagedItems.count - 1] = StagedRemovalManifest.Item(
                originalPath: originalURL.path,
                stagedPath: stagedURL.path,
                stagedName: stagedName,
                posixMode: movedPermissions,
                hadUserImmutableFlag: movedImmutable,
                isCrossDeviceDeferred: false,
                originalDevice: movedDevice,
                originalInode: movedInode
            )
            try? persistManifest(state: .staging)
        }

        throw StagedFileRemovalError.unsupportedArtifactFileType(
            path: originalURL.path,
            fileTypeDescription: mismatchDescription
        )
    }

    /// Stages a journal-only pending-cleanup artifact (`PendingRefinedOverlayCleanupEntry`) while
    /// preserving its `fileIdentity`:
    /// - Never stages or deletes an occupant when `fileIdentity == nil` (preserves occupant untouched
    ///   and marks the stale legacy journal entry prunable after DB commit).
    /// - When `fileIdentity != nil`, verifies exact identity via atomic claim + `O_RDONLY | O_NOFOLLOW`
    ///   `fstat` + `SHA256` BEFORE moving into `.staged-delete-*` (or records a verified deferred item
    ///   when forced/EXDEV). If the file was replaced, preserves/restores the replacement untouched at
    ///   `originalPath` and marks the stale journal entry prunable after DB commit.
    /// - If DB commit fails before `finalize()`, `rollback()` restores any staged verified file back
    ///   to `originalPath` and discards pending journal retirements.
    @discardableResult
    func stageVerifiedJournalEntry(
        _ entry: PendingRefinedOverlayCleanupEntry,
        protectedFiles: ProtectedFileSet,
        beforeRemoveOverlayHook: (@Sendable (_ url: URL) throws -> Void)? = nil
    ) throws -> StageJournalEntryOutcome {
        let trimmed = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .alreadyMissing }

        let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
        let standardizedPath = url.standardizedFileURL.path

        if protectedFiles.contains(url) {
            return .skippedProtected
        }
        if hasStaged(url) {
            return .staged
        }

        // Never authorize path-only staging/deletion when `fileIdentity` is missing or incomplete.
        guard let expectedIdentity = entry.fileIdentity, !expectedIdentity.fileSHA256.isEmpty else {
            var st = Darwin.stat()
            let statResult = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &st)
            }
            if statResult != 0 {
                let code = errno
                if code == ENOENT {
                    alreadyMissingPaths.insert(standardizedPath)
                    return .alreadyMissing
                }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [NSFilePathErrorKey: url.path]
                )
            }
            retiredJournalPaths.insert(standardizedPath)
            return .retiredPreserved
        }

        // Recover any previously persisted `claimedPath` on this journal entry first.
        if let existingClaimedPath = entry.claimedPath, !existingClaimedPath.isEmpty {
            let existingClaimedURL = URL(fileURLWithPath: existingClaimedPath)
            var claimedStat = Darwin.stat()
            let claimedStatRC = existingClaimedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &claimedStat)
            }
            if claimedStatRC == 0 {
                if protectedFiles.contains(existingClaimedURL) {
                    guard Self.restoreClaimedFileIfSlotFree(
                        claimedURL: existingClaimedURL,
                        to: url,
                        restoreImmutableFlag: false,
                        fileManager: fileManager
                    ) else {
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(EEXIST),
                            userInfo: [NSFilePathErrorKey: url.path]
                        )
                    }
                    try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                        nil,
                        for: entry,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                    return .skippedProtected
                }
                switch Self.verifyClaimedFile(at: existingClaimedURL, expectedIdentity: expectedIdentity) {
                case .matched:
                    try beforeRemoveOverlayHook?(url)
                    var preMoveFileSet = ProtectedFileSet()
                    preMoveFileSet.insert(url)
                    preMoveFileSet.insert(existingClaimedURL)
                    var preMoveDirectoryEntries = DirectoryEntrySet()
                    preMoveDirectoryEntries.insert(url)
                    let isSymlink = (claimedStat.st_mode & S_IFMT) == S_IFLNK
                    let wasImmutable = !isSymlink && (claimedStat.st_flags & UInt32(UF_IMMUTABLE)) != 0
                    let originalPermissions: Int? = isSymlink ? nil : Int(claimedStat.st_mode & 0o7777)
                    try stageVerifiedClaimedFile(
                        claimedURL: existingClaimedURL,
                        originalURL: url,
                        standardizedOriginalPath: standardizedPath,
                        preMoveDirectoryEntries: preMoveDirectoryEntries,
                        preMoveFileSet: preMoveFileSet,
                        originalPermissions: originalPermissions,
                        hadUserImmutableFlag: wasImmutable,
                        expectedIdentity: expectedIdentity,
                        journalEntry: entry
                    )
                    return .staged
                case .mismatched:
                    guard Self.restoreClaimedFileIfSlotFree(
                        claimedURL: existingClaimedURL,
                        to: url,
                        restoreImmutableFlag: false,
                        fileManager: fileManager
                    ) else {
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(EEXIST),
                            userInfo: [NSFilePathErrorKey: url.path]
                        )
                    }
                    try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                        nil,
                        for: entry,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                    retiredJournalPaths.insert(standardizedPath)
                    return .retiredPreserved
                case .missing:
                    try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                        nil,
                        for: entry,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                case .failed(let code):
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(code),
                        userInfo: [NSFilePathErrorKey: existingClaimedURL.path]
                    )
                }
            } else if errno == ENOENT {
                try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                    nil,
                    for: entry,
                    appSupportRoot: appSupportRoot,
                    fileManager: fileManager
                )
            } else {
                let code = errno
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [NSFilePathErrorKey: existingClaimedURL.path]
                )
            }
        }

        // Fast-path pre-claim `lstat`: detect ENOENT or already-replaced occupant without moving it.
        var preClaimStat = Darwin.stat()
        let preClaimRC = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &preClaimStat)
        }
        if preClaimRC != 0 {
            let code = errno
            if code == ENOENT {
                alreadyMissingPaths.insert(standardizedPath)
                return .alreadyMissing
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        guard Self.matchesStat(preClaimStat, expectedIdentity: expectedIdentity) else {
            retiredJournalPaths.insert(standardizedPath)
            return .retiredPreserved
        }

        try beforeRemoveOverlayHook?(url)

        var preMoveFileSet = ProtectedFileSet()
        preMoveFileSet.insert(url)
        var preMoveDirectoryEntries = DirectoryEntrySet()
        preMoveDirectoryEntries.insert(url)

        let wasImmutable = (preClaimStat.st_flags & UInt32(UF_IMMUTABLE)) != 0
        let originalPermissions: Int? = Int(preClaimStat.st_mode & 0o7777)

        let stagingDir = try ensureStagingDirectory()
        let previewStagedURL = stagingDir.appendingPathComponent("item-\(nextItemIndex)")
        let renameBehavior = Self.renameBehaviorForTesting?(url, previewStagedURL) ?? .normal

        // When deferred unlink is forced (or testing cross-device deferred finalization), record a
        // verified deferred manifest item so Phase 3 executes durable claim → verify → unlink.
        if renameBehavior == .simulateEXDEVForceDeferredUnlink {
            let deferredItem = StagedRemovalManifest.Item(
                originalPath: url.path,
                stagedPath: "",
                stagedName: "",
                posixMode: originalPermissions,
                hadUserImmutableFlag: wasImmutable,
                isCrossDeviceDeferred: true,
                originalDevice: expectedIdentity.fileDevice,
                originalInode: expectedIdentity.fileInode,
                fileDevice: expectedIdentity.fileDevice,
                fileInode: expectedIdentity.fileInode,
                fileSize: expectedIdentity.fileSize,
                fileModTimeSec: expectedIdentity.fileModTimeSec,
                fileModTimeNsec: expectedIdentity.fileModTimeNsec,
                fileSHA256: expectedIdentity.fileSHA256
            )
            stagedItems.append(deferredItem)
            do {
                try persistManifest(state: .staging)
            } catch {
                stagedItems.removeLast()
                throw error
            }
            stagedPaths.insert(standardizedPath)
            stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
            stagedFiles.formUnion(preMoveFileSet)
            return .staged
        }

        // Clear UF_IMMUTABLE before atomic claim, restoring it if claim fails or mismatches.
        var clearedImmutable = false
        if wasImmutable {
            do {
                try fileManager.setAttributes([.immutable: false], ofItemAtPath: url.path)
                clearedImmutable = true
            } catch {
                if ArchiveWriter.isFileNotFoundError(error) {
                    alreadyMissingPaths.insert(standardizedPath)
                    return .alreadyMissing
                }
                throw error
            }
        }

        // Durably persist `claimedPath` in the journal BEFORE calling `renamex_np`.
        let claimedURL = url
            .deletingLastPathComponent()
            .appendingPathComponent("\(Self.verifyClaimPrefix)\(UUID().uuidString)")
        do {
            try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                claimedURL.path,
                for: entry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
        } catch {
            if clearedImmutable {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
            }
            throw error
        }

        let claimRC: Int32
        let claimErr: Int32
        do {
            try Self.beforeClaimDeferredFileForTesting?(url, claimedURL)
            let rc = url.withUnsafeFileSystemRepresentation { src in
                claimedURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
                }
            }
            claimRC = rc
            claimErr = rc == 0 ? 0 : errno
        } catch {
            claimRC = -1
            claimErr = EACCES
        }

        if claimRC != 0 {
            try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: entry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
            if claimErr == ENOENT {
                alreadyMissingPaths.insert(standardizedPath)
                return .alreadyMissing
            }
            if clearedImmutable {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: url.path)
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(claimErr),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }

        // Verify `claimedURL` via `O_RDONLY | O_NOFOLLOW` `fstat` + streaming `SHA256`.
        switch Self.verifyClaimedFile(at: claimedURL, expectedIdentity: expectedIdentity) {
        case .matched:
            try stageVerifiedClaimedFile(
                claimedURL: claimedURL,
                originalURL: url,
                standardizedOriginalPath: standardizedPath,
                preMoveDirectoryEntries: preMoveDirectoryEntries,
                preMoveFileSet: preMoveFileSet,
                originalPermissions: originalPermissions,
                hadUserImmutableFlag: wasImmutable,
                expectedIdentity: expectedIdentity,
                journalEntry: entry
            )
            return .staged
        case .mismatched:
            let restored = Self.restoreClaimedFileIfSlotFree(
                claimedURL: claimedURL,
                to: url,
                restoreImmutableFlag: clearedImmutable,
                fileManager: fileManager
            )
            guard restored else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(EEXIST),
                    userInfo: [NSFilePathErrorKey: url.path]
                )
            }
            try PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: entry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
            retiredJournalPaths.insert(standardizedPath)
            return .retiredPreserved
        case .missing:
            try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: entry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
            alreadyMissingPaths.insert(standardizedPath)
            return .alreadyMissing
        case .failed(let code):
            if Self.restoreClaimedFileIfSlotFree(
                claimedURL: claimedURL,
                to: url,
                restoreImmutableFlag: clearedImmutable,
                fileManager: fileManager
            ) {
                try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                    nil,
                    for: entry,
                    appSupportRoot: appSupportRoot,
                    fileManager: fileManager
                )
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: claimedURL.path]
            )
        }
    }

    /// Moves an already-claimed, identity-verified file into `.staged-delete-*` (or a same-volume
    /// sibling staged path on `EXDEV`) with a write-ahead `.staging` manifest entry so DB rollback
    /// can cleanly restore it back to `originalURL`.
    private func stageVerifiedClaimedFile(
        claimedURL: URL,
        originalURL: URL,
        standardizedOriginalPath: String,
        preMoveDirectoryEntries: DirectoryEntrySet,
        preMoveFileSet: ProtectedFileSet,
        originalPermissions: Int?,
        hadUserImmutableFlag: Bool,
        expectedIdentity: DeferredFileIdentity,
        journalEntry: PendingRefinedOverlayCleanupEntry
    ) throws {
        let stagingDir = try ensureStagingDirectory()
        let itemIndex = nextItemIndex
        nextItemIndex += 1
        let stagedName = "item-\(itemIndex)"
        let stagedURL = stagingDir.appendingPathComponent(stagedName)

        let initialItem = StagedRemovalManifest.Item(
            originalPath: originalURL.path,
            stagedPath: stagedURL.path,
            stagedName: stagedName,
            posixMode: originalPermissions,
            hadUserImmutableFlag: hadUserImmutableFlag,
            isCrossDeviceDeferred: false,
            originalDevice: expectedIdentity.fileDevice,
            originalInode: expectedIdentity.fileInode,
            fileDevice: expectedIdentity.fileDevice,
            fileInode: expectedIdentity.fileInode,
            fileSize: expectedIdentity.fileSize,
            fileModTimeSec: expectedIdentity.fileModTimeSec,
            fileModTimeNsec: expectedIdentity.fileModTimeNsec,
            fileSHA256: expectedIdentity.fileSHA256
        )
        stagedItems.append(initialItem)
        do {
            try persistManifest(state: .staging)
        } catch {
            stagedItems.removeLast()
            if Self.restoreClaimedFileIfSlotFree(
                claimedURL: claimedURL,
                to: originalURL,
                restoreImmutableFlag: hadUserImmutableFlag,
                fileManager: fileManager
            ) {
                try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                    nil,
                    for: journalEntry,
                    appSupportRoot: appSupportRoot,
                    fileManager: fileManager
                )
            }
            throw error
        }

        let renameBehavior = Self.renameBehaviorForTesting?(originalURL, stagedURL) ?? .normal
        let moveRC: Int32
        let moveErr: Int32
        switch renameBehavior {
        case .normal:
            moveRC = claimedURL.withUnsafeFileSystemRepresentation { src in
                stagedURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.rename(src, dst)
                }
            }
            moveErr = moveRC == 0 ? 0 : errno
        case .simulateEXDEV, .simulateEXDEVForceDeferredUnlink:
            moveRC = -1
            moveErr = EXDEV
        }

        if moveRC == 0 {
            try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: journalEntry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
            stagedPaths.insert(standardizedOriginalPath)
            stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
            stagedFiles.formUnion(preMoveFileSet)
            return
        }

        if moveErr == EXDEV {
            // Keep the already-claimed same-volume file as the sibling staged file.
            let siblingItem = StagedRemovalManifest.Item(
                originalPath: originalURL.path,
                stagedPath: claimedURL.path,
                stagedName: claimedURL.lastPathComponent,
                posixMode: originalPermissions,
                hadUserImmutableFlag: hadUserImmutableFlag,
                isCrossDeviceDeferred: false,
                originalDevice: expectedIdentity.fileDevice,
                originalInode: expectedIdentity.fileInode,
                fileDevice: expectedIdentity.fileDevice,
                fileInode: expectedIdentity.fileInode,
                fileSize: expectedIdentity.fileSize,
                fileModTimeSec: expectedIdentity.fileModTimeSec,
                fileModTimeNsec: expectedIdentity.fileModTimeNsec,
                fileSHA256: expectedIdentity.fileSHA256
            )
            stagedItems[stagedItems.count - 1] = siblingItem
            do {
                try persistManifest(state: .staging)
            } catch {
                stagedItems.removeLast()
                try? persistManifest(state: .staging)
                if Self.restoreClaimedFileIfSlotFree(
                    claimedURL: claimedURL,
                    to: originalURL,
                    restoreImmutableFlag: hadUserImmutableFlag,
                    fileManager: fileManager
                ) {
                    try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                        nil,
                        for: journalEntry,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                }
                throw error
            }
            try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: journalEntry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
            stagedPaths.insert(standardizedOriginalPath)
            stagedDirectoryEntries.formUnion(preMoveDirectoryEntries)
            stagedFiles.formUnion(preMoveFileSet)
            return
        }

        stagedItems.removeLast()
        try? persistManifest(state: .staging)
        if Self.restoreClaimedFileIfSlotFree(
            claimedURL: claimedURL,
            to: originalURL,
            restoreImmutableFlag: hadUserImmutableFlag,
            fileManager: fileManager
        ) {
            try? PendingRefinedOverlayCleanupJournal.updateClaimedPath(
                nil,
                for: journalEntry,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(moveErr),
            userInfo: [NSFilePathErrorKey: originalURL.path]
        )
    }

    /// Atomically transitions `manifest.json` to `state = "committed"` immediately after
    /// SwiftData `context.save()` commits (before unlinking or deleting the staging directory).
    func markCommitted() throws {
        guard stagingDirectoryURL != nil else { return }
        guard manifestState != .committed else { return }
        try persistManifest(state: .committed)
        manifestState = .committed
    }

    /// Restores every staged file back to its exact `originalPath` in reverse order, restoring
    /// original POSIX permissions and `UF_IMMUTABLE` flags.
    ///
    /// If ANY item fails to restore its file or metadata, retains ONLY the unrecovered item(s)
    /// in `manifest.json` (`state = "staging"`), preserves the staging directory intact, and
    /// returns `RollbackResult` with `succeeded == false` so `reconcileStagedRemovals` can retry.
    @discardableResult
    func rollback() -> RollbackResult {
        var unrecoveredReversed: [StagedRemovalManifest.Item] = []

        for index in stagedItems.indices.reversed() {
            let item = stagedItems[index]
            let restored = Self.restoreStagingItem(
                item,
                fileManager: fileManager,
                persistItemIdentity: { [self] device, inode, fallbackPOSIXMode in
                    guard let stagingDir = self.stagingDirectoryURL else {
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(ENOENT),
                            userInfo: [NSLocalizedDescriptionKey: "Staging directory missing while persisting item identity"]
                        )
                    }
                    let updatedItem = self.stagedItems[index].withOriginalIdentity(
                        device: device,
                        inode: inode,
                        posixMode: fallbackPOSIXMode
                    )
                    var itemsToPersist = Array(self.stagedItems[0..<index])
                    itemsToPersist.append(updatedItem)
                    itemsToPersist.append(contentsOf: unrecoveredReversed.reversed())
                    let manifestURL = stagingDir.appendingPathComponent(Self.manifestFileName)
                    let manifest = StagedRemovalManifest(
                        state: .staging,
                        operationKind: self.operation.operationKind,
                        targetMeetingIDs: self.operation.targetMeetingIDs,
                        targetReverts: self.operation.targetReverts,
                        items: itemsToPersist
                    )
                    try Self.writeManifestAtomically(manifest, to: manifestURL, fileManager: self.fileManager)
                    self.stagedItems[index] = updatedItem
                }
            )
            if !restored {
                unrecoveredReversed.append(stagedItems[index])
            }
        }

        retiredJournalPaths.removeAll()

        if !unrecoveredReversed.isEmpty {
            let unrecovered = Array(unrecoveredReversed.reversed())
            let unrecoveredURLs = unrecovered.map { URL(fileURLWithPath: $0.originalPath) }
            stagedItems = unrecovered
            stagedPaths = Set(unrecoveredURLs.map { $0.standardizedFileURL.path })
            stagedDirectoryEntries = DirectoryEntrySet(urls: unrecoveredURLs)
            stagedFiles = ProtectedFileSet(urls: unrecoveredURLs)
            try? persistManifest(state: .staging)
            return RollbackResult(unrecoveredItems: unrecovered, directoryCleanupFailed: false)
        }

        stagedItems.removeAll()
        stagedPaths.removeAll()
        stagedDirectoryEntries = .empty
        stagedFiles = .empty
        alreadyMissingPaths.removeAll()
        let cleaned = cleanupStagingDirectory()
        return RollbackResult(unrecoveredItems: [], directoryCleanupFailed: !cleaned)
    }

    /// Permanently removes staged files, sibling files, and any verified deferred cross-volume
    /// originals after the SwiftData transaction has committed. Updates `manifest.json` to
    /// `state = "committed"` before unlinking, prunes matching `PendingRefinedOverlayCleanupJournal`
    /// entries BEFORE removing or rewriting the committed manifest, retains any failed items in
    /// `manifest.json` (preserving the staging dir), and removes the staging directory ONLY once
    /// every item is confirmed unlinked, `ENOENT`, or safely retired and its journal entries pruned.
    @discardableResult
    func finalize(
        protectedFiles: ProtectedFileSet = .empty,
        journalEntriesToPrune: [PendingRefinedOverlayCleanupEntry] = []
    ) -> FinalizeResult {
        guard let stagingDir = stagingDirectoryURL else {
            let prunablePreCleaned = alreadyMissingPaths.union(retiredJournalPaths)
            var confirmedCleaned = prunablePreCleaned
            var failedOriginals = Set<String>()
            if !journalEntriesToPrune.isEmpty, !prunablePreCleaned.isEmpty {
                let prunablePreCleanedEntries = DirectoryEntrySet(
                    urls: prunablePreCleaned.map { URL(fileURLWithPath: $0) }
                )
                let prunable = Set(journalEntriesToPrune.filter { entry in
                    let url = ArchiveWriter.resolveAppSupportPath(entry.path, appSupportRoot: appSupportRoot)
                    let standardized = url.standardizedFileURL.path
                    return (prunablePreCleaned.contains(standardized) || prunablePreCleanedEntries.contains(url))
                        && !protectedFiles.contains(url)
                })
                if !prunable.isEmpty {
                    do {
                        try PendingRefinedOverlayCleanupJournal.prune(
                            entriesToRemove: prunable,
                            appSupportRoot: appSupportRoot,
                            fileManager: fileManager
                        )
                    } catch {
                        for entry in prunable {
                            let standardized = ArchiveWriter.resolveAppSupportPath(entry.path, appSupportRoot: appSupportRoot)
                                .standardizedFileURL.path
                            failedOriginals.insert(standardized)
                            confirmedCleaned.remove(standardized)
                        }
                    }
                }
            }
            if failedOriginals.isEmpty {
                alreadyMissingPaths.removeAll()
                retiredJournalPaths.removeAll()
            } else {
                alreadyMissingPaths = failedOriginals
                retiredJournalPaths = retiredJournalPaths.intersection(failedOriginals)
            }
            return FinalizeResult(
                failedOriginalPaths: failedOriginals,
                failedStagedPaths: [],
                confirmedCleanedOriginalPaths: confirmedCleaned,
                manifestUpdateError: nil,
                directoryCleanupFailed: false
            )
        }

        do {
            try markCommitted()
        } catch {
            let failedOriginals = Set(
                stagedItems
                    .filter(\.isCrossDeviceDeferred)
                    .map { URL(fileURLWithPath: $0.originalPath).standardizedFileURL.path }
            )
            let failedStaged = Set(
                stagedItems
                    .filter { !$0.isCrossDeviceDeferred && !$0.stagedPath.isEmpty }
                    .map(\.stagedPath)
            )
            return FinalizeResult(
                failedOriginalPaths: failedOriginals,
                failedStagedPaths: failedStaged,
                confirmedCleanedOriginalPaths: alreadyMissingPaths.union(retiredJournalPaths),
                manifestUpdateError: error.localizedDescription,
                directoryCleanupFailed: true
            )
        }

        let stagingDirStandardized = stagingDir.standardizedFileURL.path
        var failedOriginalPaths = Set<String>()
        var failedStagedPaths = Set<String>()
        var confirmedCleaned = alreadyMissingPaths.union(retiredJournalPaths)
        var remainingItems: [StagedRemovalManifest.Item] = []
        var cleanedItemsByPath: [String: [StagedRemovalManifest.Item]] = [:]

        for index in stagedItems.indices {
            let item = stagedItems[index]
            let standardizedOriginal = URL(fileURLWithPath: item.originalPath).standardizedFileURL.path
            if item.isCrossDeviceDeferred {
                switch Self.verifyAndUnlinkDeferredItem(
                    item,
                    protectedFiles: protectedFiles,
                    persistClaimedPath: { [self] newClaimedPath in
                        self.stagedItems[index] = self.stagedItems[index].withClaimedPath(newClaimedPath)
                        try self.persistManifest(state: .committed)
                    },
                    fileManager: fileManager
                ) {
                case .unlinkedOrMissing:
                    confirmedCleaned.insert(standardizedOriginal)
                    cleanedItemsByPath[standardizedOriginal, default: []].append(stagedItems[index])
                case .retiredPreserved(let wasReplaced):
                    // File is either owned by a live meeting or replaced at this pathname.
                    // Retire the stale deferred entry without unlinking. If replaced, also
                    // mark cleaned for journal pruning so a later reconcile never unlinks the
                    // replacement file.
                    if wasReplaced {
                        confirmedCleaned.insert(standardizedOriginal)
                        cleanedItemsByPath[standardizedOriginal, default: []].append(stagedItems[index])
                    }
                case .failed:
                    failedOriginalPaths.insert(standardizedOriginal)
                    remainingItems.append(stagedItems[index])
                }
            } else if !item.stagedPath.isEmpty {
                let stagedURL = URL(fileURLWithPath: item.stagedPath)
                if Self.unlinkForFinalization(at: stagedURL, fileManager: fileManager) {
                    confirmedCleaned.insert(standardizedOriginal)
                    cleanedItemsByPath[standardizedOriginal, default: []].append(item)
                } else {
                    failedStagedPaths.insert(item.stagedPath)
                    if !stagedURL.standardizedFileURL.path.hasPrefix(stagingDirStandardized + "/") {
                        failedOriginalPaths.insert(standardizedOriginal)
                    }
                    remainingItems.append(item)
                }
            } else {
                confirmedCleaned.insert(standardizedOriginal)
                cleanedItemsByPath[standardizedOriginal, default: []].append(item)
            }
        }

        // STRICT ORDERING (P1-2): Prune matching journal entries BEFORE removing or rewriting
        // the committed manifest so a crash or prune failure preserves the manifest's identity
        // evidence for the next launch.
        if !journalEntriesToPrune.isEmpty, !confirmedCleaned.isEmpty {
            let confirmedCleanedEntries = DirectoryEntrySet(
                urls: confirmedCleaned.map { URL(fileURLWithPath: $0) }
            )
            let prunable = Set(journalEntriesToPrune.filter { entry in
                let url = ArchiveWriter.resolveAppSupportPath(entry.path, appSupportRoot: appSupportRoot)
                let standardized = url.standardizedFileURL.path
                return (confirmedCleaned.contains(standardized) || confirmedCleanedEntries.contains(url))
                    && !protectedFiles.contains(url)
            })
            if !prunable.isEmpty {
                do {
                    try PendingRefinedOverlayCleanupJournal.prune(
                        entriesToRemove: prunable,
                        appSupportRoot: appSupportRoot,
                        fileManager: fileManager
                    )
                } catch {
                    for entry in prunable {
                        let entryURL = ArchiveWriter.resolveAppSupportPath(entry.path, appSupportRoot: appSupportRoot)
                        let standardized = entryURL.standardizedFileURL.path
                        failedOriginalPaths.insert(standardized)
                        confirmedCleaned.remove(standardized)
                        if let items = cleanedItemsByPath[standardized] {
                            remainingItems.append(contentsOf: items)
                        } else {
                            let entrySet = DirectoryEntrySet(urls: [entryURL])
                            for (cleanedPath, items) in cleanedItemsByPath where entrySet.contains(URL(fileURLWithPath: cleanedPath)) {
                                confirmedCleaned.remove(cleanedPath)
                                remainingItems.append(contentsOf: items)
                            }
                        }
                    }
                }
            }
        }

        if !remainingItems.isEmpty {
            let manifestChanged = remainingItems != stagedItems
            let remainingURLs = remainingItems.map { URL(fileURLWithPath: $0.originalPath) }
            stagedItems = remainingItems
            stagedPaths = Set(remainingURLs.map { $0.standardizedFileURL.path })
            stagedDirectoryEntries = DirectoryEntrySet(urls: remainingURLs)
            stagedFiles = ProtectedFileSet(urls: remainingURLs)
            retiredJournalPaths = retiredJournalPaths.intersection(failedOriginalPaths)
            if manifestChanged {
                try? persistManifest(state: .committed)
            }
            return FinalizeResult(
                failedOriginalPaths: failedOriginalPaths,
                failedStagedPaths: failedStagedPaths,
                confirmedCleanedOriginalPaths: confirmedCleaned,
                manifestUpdateError: nil,
                directoryCleanupFailed: false
            )
        }

        stagedItems.removeAll()
        stagedPaths.removeAll()
        stagedDirectoryEntries = .empty
        stagedFiles = .empty
        alreadyMissingPaths.removeAll()
        retiredJournalPaths.removeAll()
        let cleaned = cleanupStagingDirectory()
        return FinalizeResult(
            failedOriginalPaths: failedOriginalPaths,
            failedStagedPaths: [],
            confirmedCleanedOriginalPaths: confirmedCleaned,
            manifestUpdateError: nil,
            directoryCleanupFailed: !cleaned
        )
    }

    // MARK: - Manifest & Restoration Helpers

    private func ensureStagingDirectory() throws -> URL {
        if let existing = stagingDirectoryURL {
            return existing
        }
        try MeetingArtifactCoordinator.ensureRootDirectory(appSupportRoot, fileManager: fileManager)
        let dir = appSupportRoot.appendingPathComponent("\(Self.stagingDirectoryPrefix)\(stagingID)", isDirectory: true)
        try fileManager.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        MeetingArtifactCoordinator.excludeFromBackup(dir)
        stagingDirectoryURL = dir
        return dir
    }

    private func persistManifest(state: StagedRemovalManifest.State) throws {
        guard let stagingDir = stagingDirectoryURL else { return }
        let manifestURL = stagingDir.appendingPathComponent(Self.manifestFileName)
        let manifest = StagedRemovalManifest(
            state: state,
            operationKind: operation.operationKind,
            targetMeetingIDs: operation.targetMeetingIDs,
            targetReverts: operation.targetReverts,
            items: stagedItems
        )
        try Self.writeManifestAtomically(manifest, to: manifestURL, fileManager: fileManager)
    }

    private func cleanupStagingDirectory() -> Bool {
        guard let stagingDir = stagingDirectoryURL else { return true }
        let removed = Self.removeStagingDirectoryCompletely(stagingDir, fileManager: fileManager)
        if removed {
            stagingDirectoryURL = nil
        }
        return removed
    }

    fileprivate static func writeManifestAtomically(
        _ manifest: StagedRemovalManifest,
        to url: URL,
        fileManager: FileManager = .default
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        try MeetingArtifactCoordinator.writeSecureAtomically(data, to: url, fileManager: fileManager)
    }

    /// Removes a staging directory strictly non-recursively using descriptor-pinned POSIX `*at()`
    /// syscalls: pins `stagingDir` via `open(O_RDONLY | O_DIRECTORY | O_NOFOLLOW)`, enumerates via
    /// `dup` + `fdopendir` + `readdir`, inspects every child via `fstatat(dirFD, ..., AT_SYMLINK_NOFOLLOW)`,
    /// refuses to touch anything if any child is a directory (`S_IFDIR`), unlinks every non-directory
    /// entry via `unlinkat(dirFD, ..., 0)` (clearing `UF_IMMUTABLE` on pinned `openat` FDs and unlinking
    /// `manifest.json` last), and removes the empty directory itself via `unlinkat(parentFD, dirName, AT_REMOVEDIR)`
    /// ONLY after verifying `(st_dev, st_ino)` still matches our pinned `dirFD`.
    static func removeStagingDirectoryCompletely(
        _ stagingDir: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        _ = fileManager
        let standardizedStagingDir = stagingDir.standardizedFileURL

        let dirFD = standardizedStagingDir.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        if dirFD < 0 {
            return errno == ENOENT
        }
        defer { _ = Darwin.close(dirFD) }

        var dirStat = Darwin.stat()
        guard Darwin.fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }

        #if DEBUG
        Self.afterOpenStagingDirForCleanupForTesting?(standardizedStagingDir)
        #endif

        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else {
            return false
        }
        guard let dirStream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return false
        }

        // First pass: refuse to touch anything (including `manifest.json`) if ANY subdirectory
        // is present inside the pinned `dirFD` so we NEVER recursively delete directory contents.
        var nonManifestNames: [[CChar]] = []
        var manifestNames: [[CChar]] = []
        let manifestCName: [CChar] = Array(Self.manifestFileName.utf8CString)
        let dotChar = CChar(UInt8(ascii: "."))

        var enumerationSucceeded = true
        while true {
            errno = 0
            guard let entryPtr = Darwin.readdir(dirStream) else {
                if errno != 0 {
                    enumerationSucceeded = false
                }
                break
            }
            let nameLen = Int(entryPtr.pointee.d_namlen)
            guard nameLen > 0 else {
                continue
            }
            let nameBytes: [CChar] = withUnsafePointer(to: entryPtr.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                    var bytes = [CChar](repeating: 0, count: nameLen + 1)
                    for i in 0..<nameLen {
                        bytes[i] = cStr[i]
                    }
                    bytes[nameLen] = 0
                    return bytes
                }
            }
            // Skip "." and ".."
            if (nameLen == 1 && nameBytes[0] == dotChar)
                || (nameLen == 2 && nameBytes[0] == dotChar && nameBytes[1] == dotChar) {
                continue
            }

            var childStat = Darwin.stat()
            let childStatRC = nameBytes.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.fstatat(dirFD, base, &childStat, AT_SYMLINK_NOFOLLOW)
            }
            if childStatRC != 0 {
                if errno == ENOENT {
                    continue
                }
                enumerationSucceeded = false
                break
            }
            guard (childStat.st_mode & S_IFMT) != S_IFDIR else {
                enumerationSucceeded = false
                break
            }
            if nameBytes == manifestCName {
                manifestNames.append(nameBytes)
            } else {
                nonManifestNames.append(nameBytes)
            }
        }
        _ = Darwin.closedir(dirStream)

        guard enumerationSucceeded else {
            return false
        }

        // Unlink any non-manifest entries first, then `manifest.json` last, strictly via `dirFD`.
        for nameBytes in nonManifestNames + manifestNames {
            guard Self.unlinkNonDirectoryEntryAt(
                dirFD: dirFD,
                name: nameBytes,
                stagingDir: standardizedStagingDir
            ) else {
                return false
            }
        }

        // Remove the empty staging directory via a pinned parent directory FD, verifying that
        // `dirName` in `parentFD` is still our exact `(dirStat.st_dev, dirStat.st_ino)` `S_IFDIR`.
        let parentURL = standardizedStagingDir.deletingLastPathComponent()
        let dirName = standardizedStagingDir.lastPathComponent
        guard !dirName.isEmpty, dirName != ".", dirName != "..", dirName != "/" else {
            return false
        }

        let parentFD = parentURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        if parentFD < 0 {
            return errno == ENOENT
        }
        defer { _ = Darwin.close(parentFD) }

        let dirNameBytes = Array(dirName.utf8CString)
        var currentStagingStat = Darwin.stat()
        let currentStatRC = dirNameBytes.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.fstatat(parentFD, base, &currentStagingStat, AT_SYMLINK_NOFOLLOW)
        }
        if currentStatRC != 0 {
            return errno == ENOENT
        }
        guard (currentStagingStat.st_mode & S_IFMT) == S_IFDIR,
              Self.deviceID(from: currentStagingStat) == Self.deviceID(from: dirStat),
              currentStagingStat.st_ino == dirStat.st_ino else {
            return false
        }

        let unlinkDirRC = dirNameBytes.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.unlinkat(parentFD, base, AT_REMOVEDIR)
        }
        if unlinkDirRC == 0 {
            return true
        }
        return errno == ENOENT
    }

    /// Unlinks a single non-directory entry relative to a pinned directory descriptor `dirFD`
    /// using `fstatat(AT_SYMLINK_NOFOLLOW)`, `openat`/`fstat`/`fchflags` (strictly on a verified
    /// child FD for immutable regular files — never name-based flag mutation), and
    /// `unlinkat(dirFD, name, 0)`. Never follows symlinks and refuses `S_IFDIR`.
    private static func unlinkNonDirectoryEntryAt(
        dirFD: Int32,
        name: [CChar],
        stagingDir: URL
    ) -> Bool {
        _ = stagingDir
        var childStat = Darwin.stat()
        let statRC = name.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.fstatat(dirFD, base, &childStat, AT_SYMLINK_NOFOLLOW)
        }
        if statRC != 0 {
            return errno == ENOENT
        }
        let fileType = childStat.st_mode & S_IFMT
        guard fileType != S_IFDIR else {
            return false
        }
        if fileType == S_IFREG, (childStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
            #if DEBUG
            if let beforeClearHook = Self.beforeClearStagingChildFlagsForTesting {
                let childName = String(cString: name)
                beforeClearHook(stagingDir, childName)
            }
            #endif
            var childFD = name.withUnsafeBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.openat(dirFD, base, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            }
            if childFD < 0 && errno == EACCES {
                childFD = name.withUnsafeBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return -1 }
                    return Darwin.openat(dirFD, base, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
                }
            }
            if childFD < 0 && (errno == EACCES || errno == EPERM) {
                childFD = name.withUnsafeBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return -1 }
                    return Darwin.openat(dirFD, base, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK)
                }
            }
            guard childFD >= 0 else {
                // Never mutate flags by name: if no verified child descriptor can be opened
                // (e.g. unreadable `0o000` immutable file or swapped symlink), leave the entry
                // untouched and report unresolved (`false`), unless it vanished (`ENOENT`).
                return errno == ENOENT
            }
            defer { _ = Darwin.close(childFD) }

            var fdStat = Darwin.stat()
            guard Darwin.fstat(childFD, &fdStat) == 0,
                  (fdStat.st_mode & S_IFMT) == S_IFREG,
                  Self.deviceID(from: fdStat) == Self.deviceID(from: childStat),
                  fdStat.st_ino == childStat.st_ino else {
                return false
            }
            if (fdStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
                let clearedFlags = fdStat.st_flags & ~UInt32(UF_IMMUTABLE)
                guard Darwin.fchflags(childFD, clearedFlags) == 0 else {
                    return false
                }
            }
        }
        let unlinkRC = name.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.unlinkat(dirFD, base, 0)
        }
        if unlinkRC == 0 {
            return true
        }
        return errno == ENOENT
    }

    /// Unlinks a single non-directory filesystem entry using `Darwin.unlink(2)`.
    /// Refuses directories (`S_IFDIR`) before clearing flags or calling `unlink(2)` (which also
    /// rejects directories at the kernel level with `EPERM`/`EISDIR`). Never follows symlinks.
    private static func unlinkNonDirectoryEntry(at url: URL) -> Bool {
        var st = Darwin.stat()
        let statRC = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &st)
        }
        if statRC != 0 {
            return errno == ENOENT
        }
        let fileType = st.st_mode & S_IFMT
        guard fileType != S_IFDIR else {
            return false
        }
        if fileType != S_IFLNK, (st.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
            let clearedFlags = st.st_flags & ~UInt32(UF_IMMUTABLE)
            _ = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.chflags(ptr, clearedFlags)
            }
        }
        let unlinkRC = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.unlink(ptr)
        }
        if unlinkRC == 0 {
            return true
        }
        return errno == ENOENT
    }

    /// Restores a single staged item atomically back to `item.originalPath` along with its exact
    /// POSIX mode and `UF_IMMUTABLE` flag. Returns `true` ONLY when both the file and its
    /// metadata are completely restored (or confirmed safely retired).
    ///
    /// - Deferred items (`isCrossDeviceDeferred == true`): `originalPath` was never moved during
    ///   staging; restores any in-flight `claimedPath` via `RENAME_EXCL`, removes any private
    ///   staged copy if present, and verifies metadata on `originalPath` without blocking on
    ///   non-regular files or mutating unrelated replacements.
    /// - Non-regular staged entries (`fileType != S_IFREG`, e.g., symlinks or directories/FIFOs
    ///   from an earlier manifest): calls `Darwin.renamex_np(stagedPath, originalPath, RENAME_EXCL)`
    ///   directly (no `open`, no `fchmod`, no `fchflags`); on any error, retains `stagedPath` +
    ///   manifest and returns `false`.
    /// - Regular staged files (`S_IFREG`):
    ///   - When `!hadUserImmutableFlag`: clears `UF_IMMUTABLE` (if set) and applies `chmod` on
    ///     `stagedPath` only if needed, then calls `Darwin.renamex_np(stagedPath, originalPath, RENAME_EXCL)`
    ///     directly without `open(O_RDONLY)` (so owner `0o200` write-only files roll back cleanly).
    ///   - When `hadUserImmutableFlag`: clears `UF_IMMUTABLE` on `stagedPath` (if set), opens
    ///     `stagedPath` with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` (temporarily adding `0o400` if
    ///     `open` fails with `EACCES` on a write-only `0o200` file), verifies `S_IFREG`, applies
    ///     `fchmod` directly on `fd` BEFORE renaming (so a failed rename leaves `stagedPath` at its
    ///     exact original mode), calls `Darwin.renamex_np(stagedPath, originalPath, RENAME_EXCL)`
    ///     while still holding `fd` open (pinning the exact inode), and applies `fchflags(fd, ... | UF_IMMUTABLE)`
    ///     directly on that pinned `fd` immediately after rename.
    ///   - On ANY error (`EEXIST`, `EXDEV`, `EACCES`, `ENOENT`, etc.), NEVER touches `originalPath`,
    ///     creates ZERO temp files, retains `stagedPath` + manifest, and returns `false`.
    /// - Missing-stage retry (`stagedPath` is `ENOENT`): verifies `lstat(originalPath)` matches
    ///   persisted `(originalDevice, originalInode)` before applying mode or `UF_IMMUTABLE`; leaves
    ///   unrelated replacements and legacy items lacking identity untouched.
    fileprivate static func restoreStagingItem(
        _ item: StagedRemovalManifest.Item,
        fileManager: FileManager = .default,
        persistItemIdentity: ((_ device: UInt64, _ inode: UInt64, _ fallbackPOSIXMode: Int?) throws -> Void)? = nil
    ) -> Bool {
        let originalURL = URL(fileURLWithPath: item.originalPath)

        if item.isCrossDeviceDeferred {
            if let claimedPath = item.claimedPath, !claimedPath.isEmpty {
                let claimedURL = URL(fileURLWithPath: claimedPath)
                var claimedStat = Darwin.stat()
                let claimedStatResult = claimedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.lstat(ptr, &claimedStat)
                }
                if claimedStatResult == 0 {
                    guard restoreClaimedFileIfSlotFree(
                        claimedURL: claimedURL,
                        to: originalURL,
                        restoreImmutableFlag: false,
                        fileManager: fileManager
                    ) else {
                        return false
                    }
                } else if errno != ENOENT {
                    return false
                }
            }
            if !item.stagedPath.isEmpty {
                let stagedURL = URL(fileURLWithPath: item.stagedPath)
                guard unlinkForFinalization(at: stagedURL, fileManager: fileManager) else {
                    return false
                }
            }
            // Original was never moved (or was just restored from claimedPath); verify metadata
            // without touching non-regular occupants or unrelated replacements.
            var origStat = Darwin.stat()
            let origStatResult = originalURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &origStat)
            }
            if origStatResult != 0 {
                return errno == ENOENT
            }
            if let expectedIdentity = item.deferredFileIdentity {
                guard matchesStat(origStat, expectedIdentity: expectedIdentity) else {
                    return true
                }
                return restoreRegularFileMetadata(
                    at: originalURL,
                    currentStat: origStat,
                    posixMode: item.posixMode,
                    hadUserImmutableFlag: item.hadUserImmutableFlag,
                    expectedDevice: expectedIdentity.fileDevice,
                    expectedInode: expectedIdentity.fileInode
                )
            }
            return restoreRegularFileMetadata(
                at: originalURL,
                currentStat: origStat,
                posixMode: item.posixMode,
                hadUserImmutableFlag: item.hadUserImmutableFlag,
                expectedDevice: item.originalDevice,
                expectedInode: item.originalInode
            )
        }

        guard !item.stagedPath.isEmpty else {
            return false
        }

        let stagedURL = URL(fileURLWithPath: item.stagedPath)
        var stagedStat = Darwin.stat()
        let stagedStatResult = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &stagedStat)
        }

        if stagedStatResult == 0 {
            let parentDir = originalURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                do {
                    try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                } catch {
                    return false
                }
            }

            // If the manifest recorded `(originalDevice, originalInode)` and the staged entry has
            // a different `(st_dev, st_ino)` (e.g., process crashed after a TOCTOU substituted
            // entry was moved into staging before `verifyPostStageRenameOrRevert` ran), treat it
            // as a substituted entry: NEVER apply the original item's `posixMode` or `UF_IMMUTABLE`
            // flag or alter its permissions/flags. Simply restore it exclusively via
            // `renamex_np(RENAME_EXCL)` with its own untouched metadata, retaining it on collision.
            if let expectedDevice = item.originalDevice,
               let expectedInode = item.originalInode,
               (Self.deviceID(from: stagedStat) != expectedDevice || UInt64(stagedStat.st_ino) != expectedInode) {
                return Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0
            }

            let fileType = stagedStat.st_mode & S_IFMT
            if fileType == S_IFDIR {
                if !item.hadUserImmutableFlag {
                    return Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0
                }
                // Legacy immutable directory (`S_IFDIR` with `hadUserImmutableFlag == true`):
                // Persist `(st_dev, st_ino)` and original `posixMode` STRICTLY BEFORE any
                // `chflags` / `chmod` / `fchmod` / `renamex_np` mutation so a crash immediately
                // after temporary permission relaxation (e.g. `0o555` -> `0o755`) can NEVER leave
                // widened permissions on disk with `posixMode == nil` in the manifest.
                let originalStagedMode = mode_t(stagedStat.st_mode & 0o7777)
                let desiredMode: mode_t? = item.posixMode.map { mode_t($0 & 0o7777) }
                let persistedPOSIXMode = item.posixMode.map { $0 & 0o7777 } ?? Int(originalStagedMode)
                if item.originalDevice == nil || item.originalInode == nil || item.posixMode == nil {
                    guard let persistItemIdentity else {
                        return false
                    }
                    do {
                        try persistItemIdentity(
                            Self.deviceID(from: stagedStat),
                            UInt64(stagedStat.st_ino),
                            persistedPOSIXMode
                        )
                    } catch {
                        return false
                    }
                }

                // Clear `UF_IMMUTABLE` on `stagedPath` if still set, open a pinned directory fd
                // (`O_EVTONLY | O_DIRECTORY | O_NOFOLLOW`), perform `renamex_np(RENAME_EXCL)`
                // while holding `dirFD` open, restore original mode (if needed), and apply
                // `fchflags(dirFD, ... | UF_IMMUTABLE)` directly on `dirFD` before closing.
                if (stagedStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
                    let clearedFlags = stagedStat.st_flags & ~UInt32(UF_IMMUTABLE)
                    let clearRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.chflags(ptr, clearedFlags)
                    }
                    guard clearRC == 0 else {
                        return false
                    }
                }

                var temporarilyModifiedMode = false

                var dirFD = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.open(ptr, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                if dirFD < 0 && errno == EACCES {
                    dirFD = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.open(ptr, O_SEARCH | O_DIRECTORY | O_NOFOLLOW)
                    }
                }
                if dirFD < 0 && errno == EACCES {
                    // Directory inside our private staging dir lacks read/search bits: temporarily
                    // grant owner `r-x` to open the pinned fd, then restore mode on `dirFD`.
                    let openableMode = originalStagedMode | mode_t(0o500)
                    let tempChmodRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.chmod(ptr, openableMode)
                    }
                    guard tempChmodRC == 0 else {
                        return false
                    }
                    temporarilyModifiedMode = true
                    #if DEBUG
                    if let afterTempChmodHook = Self.afterRestoreTempChmodForTesting {
                        do {
                            try afterTempChmodHook(stagedURL, originalURL)
                        } catch {
                            return false
                        }
                    }
                    #endif
                    dirFD = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.open(ptr, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
                    }
                    if dirFD < 0 {
                        _ = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                            guard let ptr else { return -1 }
                            return Darwin.chmod(ptr, originalStagedMode)
                        }
                        return false
                    }
                }
                guard dirFD >= 0 else {
                    return false
                }
                defer { _ = Darwin.close(dirFD) }

                var dirStat = Darwin.stat()
                guard Darwin.fstat(dirFD, &dirStat) == 0,
                      (dirStat.st_mode & S_IFMT) == S_IFDIR,
                      Self.deviceID(from: dirStat) == Self.deviceID(from: stagedStat),
                      dirStat.st_ino == stagedStat.st_ino else {
                    if temporarilyModifiedMode {
                        _ = Darwin.fchmod(dirFD, originalStagedMode)
                    }
                    return false
                }

                var currentFlags = dirStat.st_flags
                var currentlyImmutable = (currentFlags & UInt32(UF_IMMUTABLE)) != 0
                if currentlyImmutable {
                    guard Darwin.fchflags(dirFD, currentFlags & ~UInt32(UF_IMMUTABLE)) == 0 else {
                        if temporarilyModifiedMode {
                            _ = Darwin.fchmod(dirFD, originalStagedMode)
                        }
                        return false
                    }
                    currentFlags &= ~UInt32(UF_IMMUTABLE)
                    currentlyImmutable = false
                }

                // Moving a directory across parent directories on Darwin requires owner write
                // permission (`0o200`) to update `..`. Ensure owner write bit during `renamex_np`,
                // then restore the exact mode on the pinned `dirFD` immediately after.
                var currentDirMode = mode_t(dirStat.st_mode & 0o7777)
                if (currentDirMode & mode_t(0o200)) == 0 {
                    let writableMode = currentDirMode | mode_t(0o200)
                    guard Darwin.fchmod(dirFD, writableMode) == 0 else {
                        if temporarilyModifiedMode {
                            _ = Darwin.fchmod(dirFD, originalStagedMode)
                        }
                        return false
                    }
                    currentDirMode = writableMode
                    temporarilyModifiedMode = true
                    #if DEBUG
                    if let afterTempChmodHook = Self.afterRestoreTempChmodForTesting {
                        do {
                            try afterTempChmodHook(stagedURL, originalURL)
                        } catch {
                            return false
                        }
                    }
                    #endif
                }

                let targetMode: mode_t? = desiredMode ?? (temporarilyModifiedMode ? originalStagedMode : nil)

                guard Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0 else {
                    if temporarilyModifiedMode {
                        _ = Darwin.fchmod(dirFD, originalStagedMode)
                    }
                    return false
                }

                #if DEBUG
                if let afterRestoreRenameHook = Self.afterRestoreRenameForTesting {
                    do {
                        try afterRestoreRenameHook(stagedURL, originalURL)
                    } catch {
                        return false
                    }
                }
                #endif

                if let modeToApply = targetMode,
                   Int(currentDirMode & 0o7777) != Int(modeToApply) {
                    guard Darwin.fchmod(dirFD, modeToApply) == 0 else {
                        return false
                    }
                }

                if !currentlyImmutable {
                    guard Darwin.fchflags(dirFD, currentFlags | UInt32(UF_IMMUTABLE)) == 0 else {
                        return false
                    }
                }

                return true
            }

            if fileType != S_IFREG {
                // Other non-regular entries (symlinks, or FIFOs from an earlier manifest)
                // are restored directly via `RENAME_EXCL` without `open`, `fchmod`, or `fchflags`.
                return Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0
            }

            // Regular file (`S_IFREG`) without `UF_IMMUTABLE`: restore permissions directly on
            // `stagedPath` (if needed) and call `renamex_np(RENAME_EXCL)` with NO `open(O_RDONLY)`,
            // so owner write-only (`0o200`) files roll back cleanly without `EACCES`.
            if !item.hadUserImmutableFlag {
                if (stagedStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
                    let clearedFlags = stagedStat.st_flags & ~UInt32(UF_IMMUTABLE)
                    let clearRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.chflags(ptr, clearedFlags)
                    }
                    guard clearRC == 0 else {
                        return false
                    }
                }

                if let explicitMode = item.posixMode {
                    let desiredMode = mode_t(explicitMode & 0o7777)
                    if Int(stagedStat.st_mode & 0o7777) != Int(desiredMode) {
                        let chmodRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                            guard let ptr else { return -1 }
                            return Darwin.chmod(ptr, desiredMode)
                        }
                        guard chmodRC == 0 else {
                            return false
                        }
                    }
                }

                return Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0
            }

            // Regular file (`S_IFREG`) with `hadUserImmutableFlag == true`:
            // Persist `(st_dev, st_ino)` and original `posixMode` STRICTLY BEFORE any
            // `chflags` / `chmod` / `fchmod` / `renamex_np` mutation so a crash immediately
            // after clearing `UF_IMMUTABLE` or temporarily relaxing permissions (e.g. `0o000` -> `0o400`)
            // can NEVER leave widened permissions or unverified identity on disk.
            let originalStagedMode = mode_t(stagedStat.st_mode & 0o7777)
            let desiredMode: mode_t? = item.posixMode.map { mode_t($0 & 0o7777) }
            let persistedPOSIXMode = item.posixMode.map { $0 & 0o7777 } ?? Int(originalStagedMode)
            if item.originalDevice == nil || item.originalInode == nil || item.posixMode == nil {
                guard let persistItemIdentity else {
                    return false
                }
                do {
                    try persistItemIdentity(
                        Self.deviceID(from: stagedStat),
                        UInt64(stagedStat.st_ino),
                        persistedPOSIXMode
                    )
                } catch {
                    return false
                }
            }

            // Clear `UF_IMMUTABLE` on `stagedPath` if set, then open `stagedPath` to pin the
            // exact inode across `renamex_np(RENAME_EXCL)` so `fchflags(fd, ... | UF_IMMUTABLE)`
            // applies atomically to the restored inode.
            if (stagedStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
                let clearedFlags = stagedStat.st_flags & ~UInt32(UF_IMMUTABLE)
                let clearRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.chflags(ptr, clearedFlags)
                }
                guard clearRC == 0 else {
                    return false
                }
            }

            var temporarilyGrantedReadBit = false

            var fd = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            }
            if fd < 0 && errno == EACCES {
                // Write-only (`0o200`) regular file with `UF_IMMUTABLE` cleared: open `O_WRONLY`
                // (without `O_TRUNC`) so we pin the inode without relaxing permissions at all.
                fd = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.open(ptr, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
                }
            }
            if fd < 0 && errno == EACCES {
                // No-permission (e.g. `0o000`) file inside our private staging location:
                // temporarily add owner read permission to acquire the pinned `fd`, then restore
                // `desiredMode` via `fchmod(fd, ...)` BEFORE calling `renamex_np(RENAME_EXCL)`.
                let readableMode = (desiredMode ?? originalStagedMode) | mode_t(0o400)
                let tempChmodRC = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.chmod(ptr, readableMode)
                }
                guard tempChmodRC == 0 else {
                    return false
                }
                temporarilyGrantedReadBit = true
                #if DEBUG
                if let afterTempChmodHook = Self.afterRestoreTempChmodForTesting {
                    do {
                        try afterTempChmodHook(stagedURL, originalURL)
                    } catch {
                        return false
                    }
                }
                #endif
                fd = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                }
                if fd < 0 {
                    _ = stagedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                        guard let ptr else { return -1 }
                        return Darwin.chmod(ptr, desiredMode ?? originalStagedMode)
                    }
                    return false
                }
            }
            guard fd >= 0 else {
                return false
            }
            defer { _ = Darwin.close(fd) }

            var fdStat = Darwin.stat()
            guard Darwin.fstat(fd, &fdStat) == 0,
                  (fdStat.st_mode & S_IFMT) == S_IFREG,
                  Self.deviceID(from: fdStat) == Self.deviceID(from: stagedStat),
                  fdStat.st_ino == stagedStat.st_ino else {
                if temporarilyGrantedReadBit {
                    _ = Darwin.fchmod(fd, desiredMode ?? originalStagedMode)
                }
                return false
            }

            var currentFlags = fdStat.st_flags
            var currentlyImmutable = (currentFlags & UInt32(UF_IMMUTABLE)) != 0
            if currentlyImmutable {
                guard Darwin.fchflags(fd, currentFlags & ~UInt32(UF_IMMUTABLE)) == 0 else {
                    if temporarilyGrantedReadBit {
                        _ = Darwin.fchmod(fd, desiredMode ?? originalStagedMode)
                    }
                    return false
                }
                currentFlags &= ~UInt32(UF_IMMUTABLE)
                currentlyImmutable = false
            }

            let targetMode: mode_t? = desiredMode ?? (temporarilyGrantedReadBit ? originalStagedMode : nil)
            if let modeToApply = targetMode,
               Int(fdStat.st_mode & 0o7777) != Int(modeToApply) {
                guard Darwin.fchmod(fd, modeToApply) == 0 else {
                    return false
                }
            }

            // Single atomic syscall while holding `fd` open (pinning the exact inode).
            // On ANY error (EEXIST, EXDEV, EACCES, ENOENT, etc.): NEVER touch `originalPath`,
            // NEVER create temp files, NEVER delete `stagedPath`, retain manifest, return false.
            // Note: `fchmod(fd, modeToApply)` already restored `desiredMode` (e.g. `0o200`) on
            // `stagedPath` before `renamex_np`, so a failed rename leaves `stagedPath` intact.
            guard Self.performExclusiveRestoreRename(from: stagedURL, to: originalURL) == 0 else {
                return false
            }

            #if DEBUG
            if let afterRestoreRenameHook = Self.afterRestoreRenameForTesting {
                do {
                    try afterRestoreRenameHook(stagedURL, originalURL)
                } catch {
                    return false
                }
            }
            #endif

            if !currentlyImmutable {
                guard Darwin.fchflags(fd, currentFlags | UInt32(UF_IMMUTABLE)) == 0 else {
                    return false
                }
            }

            return true
        }

        let stagedErr = errno
        guard stagedErr == ENOENT else {
            return false
        }

        // Staged file is absent (either crash happened after write-ahead manifest before rename,
        // or a prior rollback already moved the file back and only metadata restoration remained).
        var origStat = Darwin.stat()
        let origStatResult = originalURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &origStat)
        }
        guard origStatResult == 0 else {
            return false
        }

        // Require exact `(originalDevice, originalInode)` match BEFORE touching `originalPath`'s
        // mode or `UF_IMMUTABLE`. If the occupant was replaced with a new inode (or this is a
        // legacy item lacking `(originalDevice, originalInode)`), retire cleanly untouched.
        guard let expectedDevice = item.originalDevice,
              let expectedInode = item.originalInode,
              Self.deviceID(from: origStat) == expectedDevice,
              UInt64(origStat.st_ino) == expectedInode else {
            return true
        }

        if (origStat.st_mode & S_IFMT) == S_IFDIR {
            return restoreDirectoryMetadata(
                at: originalURL,
                currentStat: origStat,
                posixMode: item.posixMode,
                hadUserImmutableFlag: item.hadUserImmutableFlag,
                expectedDevice: expectedDevice,
                expectedInode: expectedInode
            )
        }

        return restoreRegularFileMetadata(
            at: originalURL,
            currentStat: origStat,
            posixMode: item.posixMode,
            hadUserImmutableFlag: item.hadUserImmutableFlag,
            expectedDevice: expectedDevice,
            expectedInode: expectedInode
        )
    }

    private static func fileTypeDescription(for mode: mode_t) -> String {
        switch mode & S_IFMT {
        case S_IFDIR: return "directory"
        case S_IFIFO: return "FIFO"
        case S_IFSOCK: return "socket"
        case S_IFCHR: return "character device"
        case S_IFBLK: return "block device"
        case S_IFREG: return "regular file"
        case S_IFLNK: return "symlink"
        default: return String(format: "0x%x", mode & S_IFMT)
        }
    }

    private static func performExclusiveRestoreRename(
        from stagedURL: URL,
        to originalURL: URL
    ) -> Int32 {
        #if DEBUG
        let simulatedBehavior = Self.restoreRenameBehaviorForTesting?(stagedURL, originalURL) ?? .normal
        #else
        let simulatedBehavior: TestingRenameBehavior = .normal
        #endif
        switch simulatedBehavior {
        case .normal:
            return stagedURL.withUnsafeFileSystemRepresentation { src in
                originalURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
                }
            }
        case .simulateEXDEV, .simulateEXDEVForceDeferredUnlink:
            errno = EXDEV
            return -1
        }
    }

    private static func restoreRegularFileMetadata(
        at url: URL,
        currentStat: Darwin.stat,
        posixMode: Int?,
        hadUserImmutableFlag: Bool,
        expectedDevice: UInt64? = nil,
        expectedInode: UInt64? = nil
    ) -> Bool {
        guard (currentStat.st_mode & S_IFMT) == S_IFREG else {
            return true
        }

        // Fast path: if current mode and `UF_IMMUTABLE` already match on `currentStat`, return
        // immediately without `open(O_RDONLY)` (works even for write-only `0o200` files).
        let currentStatMode = Int(currentStat.st_mode & 0o7777)
        let statModeMatches = posixMode.map { currentStatMode == ($0 & 0o7777) } ?? true
        let statImmutableMatches = !hadUserImmutableFlag
            || (currentStat.st_flags & UInt32(UF_IMMUTABLE)) != 0
        if statModeMatches && statImmutableMatches {
            return true
        }

        var fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        if fd < 0 && errno == EACCES {
            // Write-only (`0o200`) regular files fail `O_RDONLY` (and `O_EVTONLY`) with `EACCES`
            // on macOS Darwin. Opening with `O_WRONLY | O_NOFOLLOW | O_NONBLOCK` (without `O_TRUNC`)
            // pins the inode without altering permissions or contents and permits `fstat`, `fchmod`,
            // and `fchflags` directly on `fd`.
            fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
            }
        }
        if fd < 0 {
            let openErr = errno
            return openErr == ENOENT || openErr == ELOOP || openErr == ENXIO || openErr == EOPNOTSUPP || openErr == EISDIR
        }
        defer { _ = Darwin.close(fd) }

        var fdStat = Darwin.stat()
        guard Darwin.fstat(fd, &fdStat) == 0 else {
            return false
        }
        guard (fdStat.st_mode & S_IFMT) == S_IFREG else {
            return true
        }
        if let expectedDevice, let expectedInode {
            guard Self.deviceID(from: fdStat) == expectedDevice,
                  UInt64(fdStat.st_ino) == expectedInode else {
                return true
            }
        }

        var currentFlags = fdStat.st_flags
        var currentlyImmutable = (currentFlags & UInt32(UF_IMMUTABLE)) != 0
        let currentMode = Int(fdStat.st_mode & 0o7777)

        if let explicitMode = posixMode {
            let desiredMode = mode_t(explicitMode & 0o7777)
            if currentMode != Int(desiredMode) {
                if currentlyImmutable {
                    guard Darwin.fchflags(fd, currentFlags & ~UInt32(UF_IMMUTABLE)) == 0 else {
                        return false
                    }
                    currentFlags &= ~UInt32(UF_IMMUTABLE)
                    currentlyImmutable = false
                }
                guard Darwin.fchmod(fd, desiredMode) == 0 else {
                    return false
                }
            }
        }

        if hadUserImmutableFlag && !currentlyImmutable {
            guard Darwin.fchflags(fd, currentFlags | UInt32(UF_IMMUTABLE)) == 0 else {
                return false
            }
        }

        return true
    }

    /// Missing-stage retry metadata restoration for a legacy directory (`S_IFDIR`).
    /// Opens a pinned directory descriptor (`O_EVTONLY | O_DIRECTORY | O_NOFOLLOW`, falling back
    /// to `O_SEARCH | O_DIRECTORY | O_NOFOLLOW`), verifies `fstat` matches `S_IFDIR` and the
    /// exact persisted `(expectedDevice, expectedInode)`, restores mode if specified, and applies
    /// `fchflags(dirFD, ... | UF_IMMUTABLE)` directly on `dirFD`.
    private static func restoreDirectoryMetadata(
        at url: URL,
        currentStat: Darwin.stat,
        posixMode: Int?,
        hadUserImmutableFlag: Bool,
        expectedDevice: UInt64,
        expectedInode: UInt64
    ) -> Bool {
        guard (currentStat.st_mode & S_IFMT) == S_IFDIR else {
            return true
        }

        let currentStatMode = Int(currentStat.st_mode & 0o7777)
        let statModeMatches = posixMode.map { currentStatMode == ($0 & 0o7777) } ?? true
        let statImmutableMatches = !hadUserImmutableFlag
            || (currentStat.st_flags & UInt32(UF_IMMUTABLE)) != 0
        if statModeMatches && statImmutableMatches {
            return true
        }

        var dirFD = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        if dirFD < 0 && errno == EACCES {
            dirFD = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_SEARCH | O_DIRECTORY | O_NOFOLLOW)
            }
        }
        if dirFD < 0 {
            let openErr = errno
            return openErr == ENOENT || openErr == ELOOP || openErr == ENOTDIR
        }
        defer { _ = Darwin.close(dirFD) }

        var fdStat = Darwin.stat()
        guard Darwin.fstat(dirFD, &fdStat) == 0 else {
            return false
        }
        guard (fdStat.st_mode & S_IFMT) == S_IFDIR else {
            return true
        }
        guard Self.deviceID(from: fdStat) == expectedDevice,
              UInt64(fdStat.st_ino) == expectedInode else {
            return true
        }

        var currentFlags = fdStat.st_flags
        var currentlyImmutable = (currentFlags & UInt32(UF_IMMUTABLE)) != 0
        let currentMode = Int(fdStat.st_mode & 0o7777)

        if let explicitMode = posixMode {
            let desiredMode = mode_t(explicitMode & 0o7777)
            if currentMode != Int(desiredMode) {
                if currentlyImmutable {
                    guard Darwin.fchflags(dirFD, currentFlags & ~UInt32(UF_IMMUTABLE)) == 0 else {
                        return false
                    }
                    currentFlags &= ~UInt32(UF_IMMUTABLE)
                    currentlyImmutable = false
                }
                guard Darwin.fchmod(dirFD, desiredMode) == 0 else {
                    return false
                }
            }
        }

        if hadUserImmutableFlag && !currentlyImmutable {
            guard Darwin.fchflags(dirFD, currentFlags | UInt32(UF_IMMUTABLE)) == 0 else {
                return false
            }
        }

        return true
    }

    fileprivate static func captureDeferredFileIdentity(at url: URL) throws -> CaptureDeferredIdentityResult {
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        if fd < 0 {
            let openErr = errno
            if openErr == ENOENT {
                return .missing
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(openErr),
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "Could not open deferred file for identity capture (errno \(openErr))"
                ]
            )
        }
        defer { _ = Darwin.close(fd) }

        var beforeStat = Darwin.stat()
        guard Darwin.fstat(fd, &beforeStat) == 0 else {
            let statErr = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(statErr),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        guard (beforeStat.st_mode & S_IFMT) == S_IFREG else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(EINVAL),
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "Deferred cross-device removal requires a regular file"
                ]
            )
        }

        let sha256Hex = try computeSHA256Hex(fd: fd, path: url.path)

        var afterStat = Darwin.stat()
        guard Darwin.fstat(fd, &afterStat) == 0 else {
            let statErr = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(statErr),
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        guard beforeStat.st_dev == afterStat.st_dev,
              beforeStat.st_ino == afterStat.st_ino,
              beforeStat.st_size == afterStat.st_size,
              beforeStat.st_mtimespec.tv_sec == afterStat.st_mtimespec.tv_sec,
              beforeStat.st_mtimespec.tv_nsec == afterStat.st_mtimespec.tv_nsec else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(EAGAIN),
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "Deferred file changed while computing identity"
                ]
            )
        }

        return .identity(
            DeferredFileIdentity(
                fileDevice: UInt64(UInt32(bitPattern: beforeStat.st_dev)),
                fileInode: UInt64(beforeStat.st_ino),
                fileSize: Int64(beforeStat.st_size),
                fileModTimeSec: Int64(beforeStat.st_mtimespec.tv_sec),
                fileModTimeNsec: Int64(beforeStat.st_mtimespec.tv_nsec),
                fileSHA256: sha256Hex
            )
        )
    }

    private static func computeSHA256Hex(fd: Int32, path: String) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if bytesRead > 0 {
                buffer.withUnsafeBytes { rawBuf in
                    hasher.update(
                        bufferPointer: UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: bytesRead)
                    )
                }
            } else if bytesRead == 0 {
                break
            } else {
                let readErr = errno
                if readErr == EINTR { continue }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(readErr),
                    userInfo: [NSFilePathErrorKey: path]
                )
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func deviceID(from statBuf: Darwin.stat) -> UInt64 {
        UInt64(UInt32(bitPattern: statBuf.st_dev))
    }

    private static func matchesStat(
        _ statBuf: Darwin.stat,
        expectedIdentity: DeferredFileIdentity
    ) -> Bool {
        (statBuf.st_mode & S_IFMT) == S_IFREG
            && deviceID(from: statBuf) == expectedIdentity.fileDevice
            && UInt64(statBuf.st_ino) == expectedIdentity.fileInode
            && Int64(statBuf.st_size) == expectedIdentity.fileSize
            && Int64(statBuf.st_mtimespec.tv_sec) == expectedIdentity.fileModTimeSec
            && Int64(statBuf.st_mtimespec.tv_nsec) == expectedIdentity.fileModTimeNsec
    }

    /// Opens an already-claimed sibling path with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` and verifies
    /// regular-file `fstat` + streaming `SHA256` against `expectedIdentity`.
    private static func verifyClaimedFile(
        at claimedURL: URL,
        expectedIdentity: DeferredFileIdentity
    ) -> ClaimedFileVerification {
        let fd = claimedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        if fd < 0 {
            let openErr = errno
            if openErr == ENOENT {
                return .missing
            }
            if openErr == ELOOP || openErr == ENXIO || openErr == EOPNOTSUPP {
                return .mismatched
            }
            return .failed(openErr)
        }
        defer { _ = Darwin.close(fd) }

        var fstatBuf = Darwin.stat()
        guard Darwin.fstat(fd, &fstatBuf) == 0 else {
            return .failed(errno)
        }
        guard (fstatBuf.st_mode & S_IFMT) == S_IFREG,
              matchesStat(fstatBuf, expectedIdentity: expectedIdentity) else {
            return .mismatched
        }

        let actualSHA256: String
        do {
            actualSHA256 = try computeSHA256Hex(fd: fd, path: claimedURL.path)
        } catch {
            let nsErr = error as NSError
            return .failed(Int32(nsErr.code != 0 ? nsErr.code : Int(EIO)))
        }

        guard actualSHA256 == expectedIdentity.fileSHA256 else {
            return .mismatched
        }
        return .matched
    }

    /// Atomically restores `claimedURL` back to `originalURL` ONLY if `originalURL` is still
    /// unoccupied (`RENAME_EXCL`). Returns `true` iff `renamex_np` succeeded. If another
    /// replacement has already arrived (`EEXIST`) or an error occurs, `claimedURL` is left
    /// safely un-deleted and `originalURL` is NEVER overwritten.
    @discardableResult
    private static func restoreClaimedFileIfSlotFree(
        claimedURL: URL,
        to originalURL: URL,
        restoreImmutableFlag: Bool,
        fileManager: FileManager
    ) -> Bool {
        let restoreResult = claimedURL.withUnsafeFileSystemRepresentation { src in
            originalURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
            }
        }
        if restoreResult == 0 {
            if restoreImmutableFlag {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: originalURL.path)
            }
            return true
        }
        return false
    }

    /// Verifies live SwiftData ownership AND exact regular-file identity (`st_dev`, `st_ino`,
    /// `st_size`, `st_mtimespec`, and `SHA256`) using durable atomic claim → verify → unlink
    /// before removing a deferred cross-device target.
    fileprivate static func verifyAndUnlinkDeferredItem(
        _ item: StagedRemovalManifest.Item,
        protectedFiles: ProtectedFileSet,
        persistClaimedPath: (_ claimedPath: String?) throws -> Void,
        fileManager: FileManager = .default
    ) -> DeferredUnlinkOutcome {
        let targetURL = URL(fileURLWithPath: item.originalPath)

        guard let expectedIdentity = item.deferredFileIdentity else {
            if protectedFiles.contains(targetURL) {
                return .retiredPreserved(wasReplaced: false)
            }
            return .retiredPreserved(wasReplaced: true)
        }

        return verifyAndUnlinkFile(
            at: targetURL,
            expectedIdentity: expectedIdentity,
            existingClaimedPath: item.claimedPath,
            protectedFiles: protectedFiles,
            persistClaimedPath: persistClaimedPath,
            fileManager: fileManager
        )
    }

    /// Durable atomic claim → verify → unlink helper shared by deferred manifest finalization
    /// and identity-fingerprinted journal cleanup:
    /// 1. If `existingClaimedPath` is set from a prior interrupted attempt and exists on disk,
    ///    verify it directly (`O_RDONLY | O_NOFOLLOW` `fstat` + `SHA256`):
    ///    - MATCH -> unlink `claimedPath` -> clear `claimedPath` -> confirmed cleaned.
    ///    - MISMATCH -> restore `claimedPath` back to `originalPath` via `renamex_np(..., RENAME_EXCL)`
    ///      -> clear `claimedPath` only once restore succeeds (or keep pending if restore fails).
    ///    - `ENOENT` -> clear `claimedPath` and fall through to check `originalPath` (only concluding
    ///      already-missing when BOTH `claimedPath` and `originalPath` are `ENOENT`).
    /// 2. Check `protectedFiles` (case-, symlink-, and inode-aware).
    /// 3. Durably persist fresh `claimedPath` via `persistClaimedPath` BEFORE calling
    ///    `renamex_np(originalPath, claimedPath, RENAME_EXCL)` (clearing `claimedPath` on failure).
    /// 4. Verify `claimedPath` (`O_RDONLY | O_NOFOLLOW` `fstat` + `SHA256`) and unlink or restore.
    fileprivate static func verifyAndUnlinkFile(
        at targetURL: URL,
        expectedIdentity: DeferredFileIdentity,
        existingClaimedPath: String? = nil,
        protectedFiles: ProtectedFileSet,
        persistClaimedPath: (_ claimedPath: String?) throws -> Void,
        fileManager: FileManager = .default
    ) -> DeferredUnlinkOutcome {
        // Require complete identity metadata; never unlink blindly.
        guard !expectedIdentity.fileSHA256.isEmpty else {
            if protectedFiles.contains(targetURL) {
                return .retiredPreserved(wasReplaced: false)
            }
            return .retiredPreserved(wasReplaced: true)
        }

        // Helper to finish verifying and either unlinking or restoring an already-claimed file.
        func finishClaimedFile(
            claimedURL: URL,
            clearedImmutable: Bool
        ) -> DeferredUnlinkOutcome? {
            switch verifyClaimedFile(at: claimedURL, expectedIdentity: expectedIdentity) {
            case .matched:
                // Never unlink a claimed file whose inode/canonical identity is protected.
                if protectedFiles.contains(claimedURL) {
                    guard restoreClaimedFileIfSlotFree(
                        claimedURL: claimedURL,
                        to: targetURL,
                        restoreImmutableFlag: clearedImmutable,
                        fileManager: fileManager
                    ) else {
                        return .failed
                    }
                    do {
                        try persistClaimedPath(nil)
                    } catch {
                        return .failed
                    }
                    return .retiredPreserved(wasReplaced: false)
                }

                // Identity MATCHED on `claimedPath`. Invoke any pre-unlink testing hook (passing
                // `targetURL` so tests can either simulate an unlink error or simulate an external
                // writer replacing `originalPath` during verification), then unlink `claimedPath`
                // — NEVER `originalPath`!
                do {
                    try Self.beforeUnlinkOnFinalizeForTesting?(targetURL)
                    guard Self.unlinkNonDirectoryEntry(at: claimedURL) else {
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(errno == 0 ? EPERM : errno),
                            userInfo: [NSFilePathErrorKey: claimedURL.path]
                        )
                    }
                    try? persistClaimedPath(nil)
                    return .unlinkedOrMissing
                } catch {
                    if ArchiveWriter.isFileNotFoundError(error) {
                        try? persistClaimedPath(nil)
                        return .unlinkedOrMissing
                    }
                    // Restore `claimedURL` back to `targetURL` if the slot is still free; only
                    // clear `claimedPath` if restore succeeded so `claimedURL` is never stranded.
                    if restoreClaimedFileIfSlotFree(
                        claimedURL: claimedURL,
                        to: targetURL,
                        restoreImmutableFlag: clearedImmutable,
                        fileManager: fileManager
                    ) {
                        try? persistClaimedPath(nil)
                    }
                    return .failed
                }

            case .mismatched:
                // Claimed file was a replacement (or symlink): restore back to `originalPath`
                // via `RENAME_EXCL` and clear `claimedPath` ONLY once restore succeeds.
                guard restoreClaimedFileIfSlotFree(
                    claimedURL: claimedURL,
                    to: targetURL,
                    restoreImmutableFlag: clearedImmutable,
                    fileManager: fileManager
                ) else {
                    return .failed
                }
                do {
                    try persistClaimedPath(nil)
                } catch {
                    return .failed
                }
                return .retiredPreserved(wasReplaced: true)

            case .missing:
                // `claimedURL` disappeared concurrently; clear `claimedPath` and fall through
                // so caller also verifies `originalPath` before concluding gone.
                do {
                    try persistClaimedPath(nil)
                } catch {
                    return .failed
                }
                return nil

            case .failed:
                if restoreClaimedFileIfSlotFree(
                    claimedURL: claimedURL,
                    to: targetURL,
                    restoreImmutableFlag: clearedImmutable,
                    fileManager: fileManager
                ) {
                    try? persistClaimedPath(nil)
                }
                return .failed
            }
        }

        // 0. Recovery path: if `existingClaimedPath` was persisted before a prior crash/failure,
        //    inspect `claimedPath` BEFORE checking `originalPath`.
        if let existingClaimedPath, !existingClaimedPath.isEmpty {
            let existingClaimedURL = URL(fileURLWithPath: existingClaimedPath)
            var existingClaimStat = Darwin.stat()
            let existingStatRC = existingClaimedURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &existingClaimStat)
            }
            if existingStatRC == 0 {
                if let outcome = finishClaimedFile(claimedURL: existingClaimedURL, clearedImmutable: false) {
                    return outcome
                }
            } else if errno == ENOENT {
                do {
                    try persistClaimedPath(nil)
                } catch {
                    return .failed
                }
            } else {
                return .failed
            }
        }

        // 1. Live SwiftData ownership check: preserve if any live meeting owns this file
        //    (case-, symlink-, and inode-aware).
        if protectedFiles.contains(targetURL) {
            return .retiredPreserved(wasReplaced: false)
        }

        // Pre-claim lstat check avoids transiently moving an already-replaced file and detects
        // whether UF_IMMUTABLE must be cleared on the matching target prior to atomic claim.
        var preClaimStat = Darwin.stat()
        let preClaimResult = targetURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &preClaimStat)
        }
        if preClaimResult != 0 {
            let err = errno
            if err == ENOENT {
                return .unlinkedOrMissing
            }
            return .failed
        }
        guard matchesStat(preClaimStat, expectedIdentity: expectedIdentity) else {
            return .retiredPreserved(wasReplaced: true)
        }

        var clearedImmutable = false
        if (preClaimStat.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
            do {
                try fileManager.setAttributes([.immutable: false], ofItemAtPath: targetURL.path)
                clearedImmutable = true
            } catch {
                if ArchiveWriter.isFileNotFoundError(error) {
                    return .unlinkedOrMissing
                }
                return .failed
            }
        }

        // 2. Durably persist `claimedPath` BEFORE calling `renamex_np(originalPath, claimedPath, RENAME_EXCL)`.
        let claimedURL = targetURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(Self.verifyClaimPrefix)\(UUID().uuidString)")
        do {
            try persistClaimedPath(claimedURL.path)
        } catch {
            if clearedImmutable {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: targetURL.path)
            }
            return .failed
        }

        let claimResult: Int32
        let claimErr: Int32
        do {
            try Self.beforeClaimDeferredFileForTesting?(targetURL, claimedURL)
            let rc = targetURL.withUnsafeFileSystemRepresentation { src in
                claimedURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return Int32(-1) }
                    return Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
                }
            }
            claimResult = rc
            claimErr = rc == 0 ? 0 : errno
        } catch {
            claimResult = -1
            claimErr = EACCES
        }

        if claimResult != 0 {
            try? persistClaimedPath(nil)
            if claimErr == ENOENT {
                return .unlinkedOrMissing
            }
            if clearedImmutable {
                try? fileManager.setAttributes([.immutable: true], ofItemAtPath: targetURL.path)
            }
            // NEVER fall back to path-based `unlink(originalPath)`; leave cleanup pending.
            return .failed
        }

        #if DEBUG
        if let afterClaimHook = Self.afterClaimDeferredFileForTesting {
            do {
                try afterClaimHook(targetURL, claimedURL)
            } catch {
                // Simulated crash immediately after `renamex_np`: leave `claimedPath` on disk
                // and persisted in manifest/journal without restoring or unlinking.
                return .failed
            }
        }
        #endif

        // 3. Open `claimedPath` with `O_RDONLY | O_NOFOLLOW` and verify exact `fstat` + `SHA256`.
        if let outcome = finishClaimedFile(claimedURL: claimedURL, clearedImmutable: clearedImmutable) {
            return outcome
        }

        // `claimedPath` was concurrently removed (`ENOENT`) and cleared; re-verify `originalPath`
        // is also `ENOENT` before concluding the target is gone.
        var recheckStat = Darwin.stat()
        let recheckRC = targetURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &recheckStat)
        }
        if recheckRC != 0, errno == ENOENT {
            return .unlinkedOrMissing
        }
        return .failed
    }

    /// Unlinks a file during Phase 3 finalization or post-commit reconciliation strictly
    /// non-recursively via `Darwin.unlink(2)` (refusing directories at both `lstat` and the
    /// kernel level with `EPERM`/`EISDIR`).
    /// Returns `true` ONLY when the file is confirmed unlinked or already missing (`ENOENT`).
    fileprivate static func unlinkForFinalization(
        at url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        _ = fileManager
        do {
            try Self.beforeUnlinkOnFinalizeForTesting?(url)
        } catch {
            return ArchiveWriter.isFileNotFoundError(error)
        }
        return Self.unlinkNonDirectoryEntry(at: url)
    }
}
