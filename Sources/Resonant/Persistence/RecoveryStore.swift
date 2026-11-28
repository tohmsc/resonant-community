import Foundation

struct ActiveCaptureRecovery: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case dictation
        case memo
    }

    enum PendingDisposition: String, Codable, Sendable {
        case persist
        case discard
    }

    let id: UUID
    var kind: Kind
    let startedAt: Date
    var audioPath: String
    let targetAppName: String?
    let targetBundleId: String?
    let windowTitle: String?
    let browserURL: String?
    var pendingEntryID: UUID? = nil
    var pendingEntryDate: Date? = nil
    var shouldPersistAudio: Bool? = nil
    var pendingDisposition: PendingDisposition? = nil
    var recoveryAttempts: Int? = nil
    /// The auth session that owned the capture when it started. Launch
    /// recovery discards a capture whose owner is no longer the signed-in
    /// session instead of publishing it under another account. Markers written
    /// before this field existed decode it as nil (no owner recorded).
    var ownerSessionID: UUID? = nil

    var audioURL: URL {
        URL(fileURLWithPath: audioPath)
    }

    var elapsedDuration: TimeInterval {
        max(0, Date().timeIntervalSince(startedAt))
    }
}

actor RecoveryStore {
    struct ActiveCaptureMarkerSnapshot: Sendable, Equatable {
        fileprivate let contents: Data?

        fileprivate init(contents: Data?) {
            self.contents = contents
        }

        var markerExisted: Bool { contents != nil }
    }

    enum ActiveCaptureLoadResult: Sendable, Equatable {
        case missing
        case loaded(ActiveCaptureRecovery)
        case unreadable
    }

    private let rootURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var failMarkForDiscardForTesting = false

    init(rootURL: URL = AppSupportPaths.resonantRoot(), fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    @discardableResult
    func saveActiveCapture(_ recovery: ActiveCaptureRecovery) -> Bool {
        do {
            try fileManager.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true)
            let data = try encoder.encode(recovery)
            try data.write(to: activeCaptureURL, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeCaptureURL.path)
            return true
        } catch {
            Self.report(error, source: "RecoveryStore.saveActiveCapture")
            print("[RecoveryStore] Failed to save active capture recovery marker: \(error)")
            return false
        }
    }

    @discardableResult
    func updateActiveCaptureKind(id: UUID, kind: ActiveCaptureRecovery.Kind) -> Bool {
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return false }
        guard recovery.kind != kind else { return true }
        recovery.kind = kind
        return saveActiveCapture(recovery)
    }

    @discardableResult
    func prepareActiveCaptureForPersistence(
        id: UUID,
        entryID: UUID,
        entryDate: Date,
        shouldPersistAudio: Bool
    ) -> Bool {
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return false }
        recovery.pendingEntryID = entryID
        recovery.pendingEntryDate = entryDate
        recovery.shouldPersistAudio = shouldPersistAudio
        recovery.pendingDisposition = .persist
        return saveActiveCapture(recovery)
    }

    func setFailMarkForDiscardForTesting(_ fail: Bool) {
        failMarkForDiscardForTesting = fail
    }

    @discardableResult
    func markActiveCaptureForDiscard(id: UUID) -> Bool {
        guard !failMarkForDiscardForTesting else { return false }
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return false }
        recovery.pendingDisposition = .discard
        return saveActiveCapture(recovery)
    }

    /// Records one more launch-recovery attempt on the marker and returns the
    /// new total, so callers can stop retrying a capture that will never
    /// recover. Returns 0 when the marker is missing, unreadable, or owned by
    /// a different capture.
    func noteRecoveryAttempt(id: UUID) -> Int {
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return 0 }
        let attempts = (recovery.recoveryAttempts ?? 0) + 1
        recovery.recoveryAttempts = attempts
        saveActiveCapture(recovery)
        return attempts
    }

    /// Moves the active capture's audio and marker into
    /// `recovery/unrecovered/` so a capture that repeatedly failed to recover
    /// stops holding up new recordings without deleting the user's audio.
    /// Returns the quarantine directory on success.
    @discardableResult
    func quarantineActiveCapture(id: UUID) -> URL? {
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return nil }
        do {
            try fileManager.createDirectory(
                at: unrecoveredDirectoryURL,
                withIntermediateDirectories: true
            )
            let audioURL = recovery.audioURL
            if fileManager.fileExists(atPath: audioURL.path) {
                let destination = unrecoveredDirectoryURL.appendingPathComponent(
                    "\(id.uuidString)-\(audioURL.lastPathComponent)"
                )
                try? fileManager.removeItem(at: destination)
                try fileManager.moveItem(at: audioURL, to: destination)
                recovery.audioPath = destination.path
            }
            let data = try encoder.encode(recovery)
            try data.write(
                to: unrecoveredDirectoryURL.appendingPathComponent("\(id.uuidString).json"),
                options: [.atomic]
            )
        } catch {
            Self.report(error, source: "RecoveryStore.quarantineActiveCapture")
            return nil
        }
        guard clearActiveCapture(id: id) else { return nil }
        return unrecoveredDirectoryURL
    }

    /// An unreadable marker cannot name its audio file, so its raw bytes and
    /// every leftover capture file are preserved together in
    /// `recovery/unrecovered/` instead of blocking new captures until the
    /// user clears workspace data.
    @discardableResult
    func quarantineUnreadableActiveCapture() -> URL? {
        guard case .unreadable = loadActiveCaptureResult() else { return nil }
        // Audio named by a queued discard still has an entry cleanup owed;
        // it stays where the queue expects it. If the queue cannot be read
        // in full, nothing moves and the marker keeps its reservation.
        let pendingScan = scanPendingDiscards()
        guard pendingScan.isComplete else { return nil }
        let protectedAudioPaths = Set(pendingScan.items.map { $0.audioURL.standardizedFileURL.path })
        do {
            try fileManager.createDirectory(
                at: unrecoveredDirectoryURL,
                withIntermediateDirectories: true
            )
            let token = UUID().uuidString
            let bytes = try Data(contentsOf: activeCaptureURL)
            try bytes.write(
                to: unrecoveredDirectoryURL
                    .appendingPathComponent("corrupt-marker-\(token).json"),
                options: [.atomic]
            )
            let captureDirectory = recoveryDirectoryURL
                .appendingPathComponent("captures", isDirectory: true)
            if fileManager.fileExists(atPath: captureDirectory.path) {
                for file in try fileManager.contentsOfDirectory(
                    at: captureDirectory,
                    includingPropertiesForKeys: nil,
                    options: .skipsHiddenFiles
                ) where !protectedAudioPaths.contains(file.standardizedFileURL.path) {
                    var destination = unrecoveredDirectoryURL
                        .appendingPathComponent(file.lastPathComponent)
                    if fileManager.fileExists(atPath: destination.path) {
                        destination = unrecoveredDirectoryURL
                            .appendingPathComponent("\(token)-\(file.lastPathComponent)")
                    }
                    try fileManager.moveItem(at: file, to: destination)
                }
            }
            // Only once its bytes and every unqueued recording are safe does
            // the marker give up its reservation; until then a later orphan
            // purge cannot touch the recording it may name.
            try fileManager.removeItem(at: activeCaptureURL)
            return unrecoveredDirectoryURL
        } catch {
            Self.report(error, source: "RecoveryStore.quarantineUnreadableActiveCapture")
            return nil
        }
    }

    /// Quarantined captures are a manual-rescue courtesy, not history — drop
    /// them on the same retention clock as the rest of the workspace.
    func purgeUnrecoveredCaptures(olderThan days: Int) {
        guard days > 0,
              fileManager.fileExists(atPath: unrecoveredDirectoryURL.path) else { return }
        let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 86_400)
        let files = (try? fileManager.contentsOfDirectory(
            at: unrecoveredDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        )) ?? []
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? fileManager.removeItem(at: file)
        }
    }

    func loadActiveCapture() -> ActiveCaptureRecovery? {
        guard case .loaded(let recovery) = loadActiveCaptureResult() else { return nil }
        return recovery
    }

    func loadActiveCaptureResult() -> ActiveCaptureLoadResult {
        guard fileManager.fileExists(atPath: activeCaptureURL.path) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: activeCaptureURL)
            return .loaded(try decoder.decode(ActiveCaptureRecovery.self, from: data))
        } catch {
            Self.report(error, source: "RecoveryStore.loadActiveCapture")
            return .unreadable
        }
    }

    /// Captures the marker bytes exactly, including an unreadable/corrupt
    /// marker. Destructive workflows use this as their rollback token so a
    /// later failure cannot silently turn an attempted clear/supersession into
    /// lost recovery ownership.
    func snapshotActiveCaptureMarker() -> ActiveCaptureMarkerSnapshot? {
        guard fileManager.fileExists(atPath: activeCaptureURL.path) else {
            return ActiveCaptureMarkerSnapshot(contents: nil)
        }
        do {
            return ActiveCaptureMarkerSnapshot(contents: try Data(contentsOf: activeCaptureURL))
        } catch {
            Self.report(error, source: "RecoveryStore.snapshotActiveCaptureMarker")
            return nil
        }
    }

    /// Restores a marker snapshot byte-for-byte. A missing-marker snapshot is
    /// restored by verifying that the current marker is absent.
    @discardableResult
    func restoreActiveCaptureMarker(_ snapshot: ActiveCaptureMarkerSnapshot) -> Bool {
        guard let contents = snapshot.contents else {
            return clearActiveCapture()
        }
        do {
            try fileManager.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true)
            try contents.write(to: activeCaptureURL, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activeCaptureURL.path)
            return try Data(contentsOf: activeCaptureURL) == contents
        } catch {
            Self.report(error, source: "RecoveryStore.restoreActiveCaptureMarker")
            return false
        }
    }

    @discardableResult
    func clearActiveCapture(id: UUID? = nil) -> Bool {
        if let id {
            switch loadActiveCaptureResult() {
            case .missing:
                return true
            case .loaded(let existing) where existing.id == id:
                break
            case .loaded, .unreadable:
                return false
            }
        }
        guard fileManager.fileExists(atPath: activeCaptureURL.path) else {
            return true
        }
        do {
            try fileManager.removeItem(at: activeCaptureURL)
            return !fileManager.fileExists(atPath: activeCaptureURL.path)
        } catch {
            Self.report(error, source: "RecoveryStore.clearActiveCapture")
            return false
        }
    }

    /// Moves the active capture into the durable pending-discard queue. Used
    /// when a capture must be discarded but its saved entry could not be
    /// deleted yet: the queue keeps the retry (and the audio it names) across
    /// launches without blocking new captures behind `active-capture.json`.
    /// The queue file is written before the active marker is cleared, so a
    /// failure at any step leaves at least one durable record.
    @discardableResult
    func transferActiveCaptureToPendingDiscard(id: UUID) -> Bool {
        guard case .loaded(var recovery) = loadActiveCaptureResult(),
              recovery.id == id else { return false }
        recovery.pendingDisposition = .discard
        let destination = pendingDiscardURL(for: id)
        do {
            try fileManager.createDirectory(
                at: pendingDiscardsDirectoryURL,
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(recovery)
            try data.write(to: destination, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            Self.report(error, source: "RecoveryStore.transferActiveCaptureToPendingDiscard")
            return false
        }
        guard clearActiveCapture(id: id) else {
            try? fileManager.removeItem(at: destination)
            return false
        }
        return true
    }

    private struct PendingDiscardScanResult {
        let items: [ActiveCaptureRecovery]
        /// False when the queue could not be listed or a queue file could
        /// not be read: some queued audio may be unknown.
        let isComplete: Bool
    }

    private func scanPendingDiscards() -> PendingDiscardScanResult {
        guard fileManager.fileExists(atPath: pendingDiscardsDirectoryURL.path) else {
            return PendingDiscardScanResult(items: [], isComplete: true)
        }
        let files: [URL]
        do {
            files = try fileManager.contentsOfDirectory(
                at: pendingDiscardsDirectoryURL,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles
            )
        } catch {
            Self.report(error, source: "RecoveryStore.loadPendingDiscards")
            return PendingDiscardScanResult(items: [], isComplete: false)
        }
        var items: [ActiveCaptureRecovery] = []
        var isComplete = true
        for file in files where file.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: file)
                items.append(try decoder.decode(ActiveCaptureRecovery.self, from: data))
            } catch {
                isComplete = false
                Self.report(error, source: "RecoveryStore.loadPendingDiscards")
            }
        }
        items.sort { lhs, rhs in
            lhs.startedAt != rhs.startedAt
                ? lhs.startedAt < rhs.startedAt
                : lhs.id.uuidString < rhs.id.uuidString
        }
        return PendingDiscardScanResult(items: items, isComplete: isComplete)
    }

    /// Every capture waiting in the pending-discard queue, oldest first.
    /// Unreadable queue files are skipped (and stay on disk).
    func loadPendingDiscards() -> [ActiveCaptureRecovery] {
        scanPendingDiscards().items
    }

    @discardableResult
    func removePendingDiscard(id: UUID) -> Bool {
        let url = pendingDiscardURL(for: id)
        if fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                Self.report(error, source: "RecoveryStore.removePendingDiscard")
            }
        }
        return !fileManager.fileExists(atPath: url.path)
    }

    @discardableResult
    func clearPendingDiscards() -> Bool {
        guard fileManager.fileExists(atPath: pendingDiscardsDirectoryURL.path) else { return true }
        let files: [URL]
        do {
            files = try fileManager.contentsOfDirectory(
                at: pendingDiscardsDirectoryURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            Self.report(error, source: "RecoveryStore.clearPendingDiscards")
            return false
        }
        var allRemoved = true
        for file in files {
            do {
                try fileManager.removeItem(at: file)
                allRemoved = allRemoved && !fileManager.fileExists(atPath: file.path)
            } catch {
                allRemoved = false
                Self.report(error, source: "RecoveryStore.clearPendingDiscards")
            }
        }
        return allRemoved
    }

    /// A fresh process has no live recorder other than the one named by the
    /// marker. Remove command-mode/crash leftovers from app-owned capture
    /// storage so switching away from purgeable `/tmp` does not create a
    /// permanent audio-retention leak. Audio named by the pending-discard
    /// queue is kept by default: its entry's cleanup is still owed. If the
    /// queue cannot be read in full, nothing is deleted (returns false).
    @discardableResult
    func purgeOrphanedCaptureFiles(
        keepingAudioPath: String?,
        preservingPendingDiscardAudio: Bool = true
    ) -> Bool {
        let captureDirectory = recoveryDirectoryURL
            .appendingPathComponent("captures", isDirectory: true)
        guard fileManager.fileExists(atPath: captureDirectory.path) else { return true }
        let files: [URL]
        do {
            files = try fileManager.contentsOfDirectory(
                at: captureDirectory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: .skipsHiddenFiles
            )
        } catch {
            Self.report(error, source: "RecoveryStore.purgeOrphanedCaptureFiles")
            return false
        }
        var keptPaths = Set<String>()
        if let keepingAudioPath {
            keptPaths.insert(URL(fileURLWithPath: keepingAudioPath).standardizedFileURL.path)
        }
        if preservingPendingDiscardAudio {
            let pendingScan = scanPendingDiscards()
            guard pendingScan.isComplete else { return false }
            for item in pendingScan.items {
                keptPaths.insert(item.audioURL.standardizedFileURL.path)
            }
        }
        var allRemoved = true
        for file in files {
            guard !keptPaths.contains(file.standardizedFileURL.path) else { continue }
            do {
                try fileManager.removeItem(at: file)
                allRemoved = allRemoved && !fileManager.fileExists(atPath: file.path)
            } catch {
                allRemoved = false
                Self.report(error, source: "RecoveryStore.purgeOrphanedCaptureFiles")
            }
        }
        return allRemoved
    }

    private var recoveryDirectoryURL: URL {
        rootURL.appendingPathComponent("recovery", isDirectory: true)
    }

    private var activeCaptureURL: URL {
        recoveryDirectoryURL.appendingPathComponent("active-capture.json")
    }

    private var unrecoveredDirectoryURL: URL {
        recoveryDirectoryURL.appendingPathComponent("unrecovered", isDirectory: true)
    }

    private var pendingDiscardsDirectoryURL: URL {
        recoveryDirectoryURL.appendingPathComponent("pending-discards", isDirectory: true)
    }

    private func pendingDiscardURL(for id: UUID) -> URL {
        pendingDiscardsDirectoryURL.appendingPathComponent("\(id.uuidString).json")
    }

    private nonisolated static func report(_ error: Error, source: String) {
        Task { @MainActor in
            SentryManager.shared.captureException(error, context: ["source": source])
        }
    }
}
