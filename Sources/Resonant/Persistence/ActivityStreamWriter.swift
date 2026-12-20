import Darwin
import Foundation
import SwiftData

/// Writes dictation and memo events to a local JSONL stream and generates daily markdown journals.
@MainActor
final class ActivityStreamWriter {

    struct AppendMetrics: Sendable {
        let bytesRead: Int
        let bytesWritten: Int
        let parsedLines: Int
        let didRepair: Bool
        let alreadyCommitted: Bool
    }

    nonisolated(unsafe) static var onAppendMetricsForTesting: ((AppendMetrics) -> Void)?
    nonisolated(unsafe) static var onBeforePublishDedupIndexForTesting: ((URL) -> Void)?

    private nonisolated static let appendLock = NSLock()
    private nonisolated(unsafe) static var dedupIndexByPath: [String: FileDedupIndex] = [:]
    private nonisolated(unsafe) static var dedupAccessSequence: UInt64 = 0
    private nonisolated static let maxDedupIndexEntries = 64
    nonisolated static let maxCachedOpenFDs = 8

    private struct FileFingerprint: Equatable {
        let dev: dev_t
        let ino: ino_t
        let nlink: nlink_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let isRegularFile: Bool

        init(_ st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.nlink = st.st_nlink
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
            self.ctimeSec = st.st_ctimespec.tv_sec
            self.ctimeNsec = st.st_ctimespec.tv_nsec
            self.isRegularFile = (st.st_mode & S_IFMT) == S_IFREG
        }

        func sameFileIdentity(as other: FileFingerprint) -> Bool {
            dev == other.dev && ino == other.ino && isRegularFile && other.isRegularFile
        }

        func sameContentSnapshot(as other: FileFingerprint) -> Bool {
            sameFileIdentity(as: other)
                && size == other.size
                && mtimeSec == other.mtimeSec
                && mtimeNsec == other.mtimeNsec
        }
    }

    private enum StatResult: Equatable {
        case found(FileFingerprint)
        case missing
        case error
    }

    /// Reference-type cache entry so warm appends mutate `eventIDs` in place under
    /// `appendLock` without triggering Swift `Set` copy-on-write across the dictionary.
    private final class FileDedupIndex {
        var fingerprint: FileFingerprint
        var eventIDs: Set<String>
        var lastAccess: UInt64
        var cachedFD: Int32

        init(
            fingerprint: FileFingerprint,
            eventIDs: Set<String>,
            lastAccess: UInt64,
            cachedFD: Int32 = -1
        ) {
            self.fingerprint = fingerprint
            self.eventIDs = eventIDs
            self.lastAccess = lastAccess
            self.cachedFD = cachedFD
        }

        func closeCachedFD() {
            if cachedFD >= 0 {
                _ = Darwin.close(cachedFD)
                cachedFD = -1
            }
        }

        deinit {
            closeCachedFD()
        }
    }

    private let fm: FileManager
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private let eventsDirectory: URL
    private let journalDirectory: URL
    private let audioDirectory: URL
    private let ambientDirectory: URL
    private let currentAmbientFileURL: URL
    private let streamRoot: URL
    private let ambientWriteLedger: AmbientStreamWriteLedger
    private let timeZoneProvider: @MainActor () -> TimeZone
    private let notificationObservers = NotificationObserverRegistry()

    private struct DayTarget: Sendable {
        let url: URL
        let path: String
        let cacheKey: String
    }

    private struct CachedDayBucket {
        let dayStart: Date
        let dayEnd: Date
        let timeZoneIdentifier: String
        let dayStartOffsetSeconds: Int
        let dateString: String
        let events: DayTarget
        let ambient: DayTarget
    }

    /// The day a digest refresh is for: the day file the event was written
    /// to, resolved once before the write, so a later time-zone change never
    /// moves the refresh to another day.
    private struct PendingJournalTarget: Hashable {
        let dateString: String
        let jsonlURL: URL
    }

    /// Every day with a digest refresh owed, by day. Each schedule bumps the
    /// day's generation, so an event that lands while that day renders keeps
    /// it owed for the next render.
    private var pendingJournalTargets: [String: (target: PendingJournalTarget, generation: UInt64)] = [:]
    private var nextJournalGeneration: UInt64 = 0
    private var journalDebounceTask: Task<Void, Never>?
    private var cachedDayBucket: CachedDayBucket?
    private var journalDebounceTaskToken: UInt64 = 0
    var journalDebounceDelayForTesting: Duration?
    /// Runs right after an event line was appended, before its digest
    /// refresh is scheduled.
    var afterAppendEventForTesting: (@MainActor () async -> Void)?
    /// Runs right after a digest render released the stream lock.
    var afterDailyMarkdownLockedRenderForTesting: (@Sendable () async -> Void)?
    private var isWorkspaceWriteSuspended = false
    private var activeWriteCount = 0
    private var writeDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var lockedDictationEventIDs: Set<UUID> = []
    private var dictationEventLockWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    /// Tests pin the time zone that day files use.
    var timeZoneForTesting: TimeZone? {
        didSet { cachedDayBucket = nil }
    }
    /// Tests act right after a recovered dictation or memo event write
    /// finished (outside the write's drain accounting).
    var afterWriteEventForTesting: (@MainActor () async -> Void)?

    private let dayFormatter: DateFormatter = ActivityStreamWriter.makeDayFormatter()

    private func effectiveTimeZone() -> TimeZone {
        timeZoneForTesting ?? timeZoneProvider()
    }

    /// The `yyyy-MM-dd` day of `date` (shifted by `dayOffset` days) in the
    /// current time zone, read at call time so a zone change is followed.
    private func dayString(for date: Date, dayOffset: Int = 0) -> String {
        let liveTimeZone = effectiveTimeZone()
        let snapshotTimeZone = TimeZone(identifier: liveTimeZone.identifier)
            ?? TimeZone(secondsFromGMT: liveTimeZone.secondsFromGMT(for: date))
            ?? liveTimeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = snapshotTimeZone
        let day = dayOffset == 0
            ? date
            : (calendar.date(byAdding: .day, value: dayOffset, to: date) ?? date)
        dayFormatter.calendar = calendar
        dayFormatter.timeZone = snapshotTimeZone
        return dayFormatter.string(from: day)
    }

    // ISO8601DateFormatter is thread-safe; `makeAmbientEvent` runs on background contexts.
    private nonisolated(unsafe) static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f
    }()

    // MARK: - Init

    init(
        fileManager: FileManager = .default,
        supportRoot: URL? = nil,
        ambientWriteLedger: AmbientStreamWriteLedger = .shared,
        timeZone: TimeZone? = nil,
        timeZoneProvider: (@MainActor () -> TimeZone)? = nil
    ) {
        fm = fileManager
        self.ambientWriteLedger = ambientWriteLedger
        if let timeZoneProvider {
            self.timeZoneProvider = timeZoneProvider
        } else if let timeZone {
            self.timeZoneProvider = { timeZone }
        } else {
            self.timeZoneProvider = { TimeZone.autoupdatingCurrent }
        }
        let support = supportRoot ?? AppSupportPaths.resonantRoot(fileManager: fileManager)
        streamRoot = support.appendingPathComponent("stream", isDirectory: true)
        eventsDirectory = streamRoot.appendingPathComponent("events", isDirectory: true)
        journalDirectory = streamRoot.appendingPathComponent("journal", isDirectory: true)
        audioDirectory = streamRoot.appendingPathComponent("audio", isDirectory: true)
        ambientDirectory = streamRoot.appendingPathComponent("ambient", isDirectory: true)
        currentAmbientFileURL = ambientDirectory.appendingPathComponent("current.json")

        for dir in [eventsDirectory, journalDirectory, audioDirectory, ambientDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if timeZone == nil && timeZoneProvider == nil {
            notificationObservers.observe(.NSSystemTimeZoneDidChange) { [weak self] _ in
                // NotificationObserverRegistry delivers on OperationQueue.main.
                MainActor.assumeIsolated {
                    NSTimeZone.resetSystemTimeZone()
                    self?.cachedDayBucket = nil
                }
            }
        }
    }

    deinit {
        Self.closeCachedFDs(under: streamRoot)
    }

    // MARK: - Dictation events

    @discardableResult
    func writeDictationEvent(
        result: TranscriptionResult,
        resolvedText: String,
        entry: DictationEntry,
        autoPasted: Bool,
        autoSent: Bool,
        copiedToClipboard: Bool,
        saveAudioEnabled: Bool,
        includeContextMetadata: Bool
    ) async -> Bool {
        guard beginWrite() else { return false }
        defer { endWrite() }
        // Entry identity and date are stable across crash-recovery retries;
        // wall-clock retry time is not. Use the transaction date so the same
        // ID always targets the same daily stream file.
        let now = entry.date
        let eventID = entry.id
        await acquireEventLock(for: eventID)
        defer { releaseEventLock(for: eventID) }
        let context = includeContextMetadata ? entry.capturedContext : nil

        var audioPath = entry.audioPath
        if audioPath == nil, saveAudioEnabled {
            audioPath = await Self.copyAudioOffMain(
                from: result.recordingURL,
                to: audioDirectory,
                eventID: eventID
            )
        }

        let event = ActivityStreamEvent(
            id: eventID.uuidString,
            timestamp: Self.iso8601Formatter.string(from: now),
            type: .dictation,
            text: resolvedText,
            rawTranscript: result.text != resolvedText ? result.text : nil,
            context: context,
            durationSeconds: result.duration,
            wordCount: entry.wordCount,
            mode: entry.mode,
            audioPath: audioPath,
            delivery: .init(
                autoPasted: autoPasted,
                autoSent: autoSent,
                copiedToClipboard: copiedToClipboard,
                verification: entry.deliveryVerification,
                targetBundleId: includeContextMetadata ? entry.deliveryTargetBundleId : nil
            ),
            memoTitle: nil,
            meetingTitle: nil
        )

        let bucket = dayBucket(for: now)
        let target = bucket.events
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(
            jsonData,
            to: target.url,
            precomputedPath: target.path,
            precomputedCacheKey: target.cacheKey,
            eventID: event.id
        ) else { return false }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: PendingJournalTarget(dateString: bucket.dateString, jsonlURL: target.url))
        return true
    }

    @discardableResult
    func writeRecoveredDictationEvent(
        entry: DictationEntry,
        includeContextMetadata: Bool
    ) async -> Bool {
        let wrote = await writeRecoveredDictationEventLine(
            entry: entry,
            includeContextMetadata: includeContextMetadata
        )
        if let hook = afterWriteEventForTesting {
            await hook()
        }
        return wrote
    }

    private func writeRecoveredDictationEventLine(
        entry: DictationEntry,
        includeContextMetadata: Bool
    ) async -> Bool {
        guard beginWrite() else { return false }
        defer { endWrite() }
        await acquireEventLock(for: entry.id)
        defer { releaseEventLock(for: entry.id) }

        var resolvedAudioPath = entry.audioPath
        if resolvedAudioPath == nil {
            resolvedAudioPath = await Self.existingAudioRelativePathOffMain(
                in: audioDirectory,
                eventID: entry.id
            )
        }

        let event = ActivityStreamEvent(
            id: entry.id.uuidString,
            timestamp: Self.iso8601Formatter.string(from: entry.date),
            type: .dictation,
            text: entry.text,
            rawTranscript: entry.rawTranscript,
            context: includeContextMetadata ? entry.capturedContext : nil,
            durationSeconds: entry.duration,
            wordCount: entry.wordCount,
            mode: entry.mode,
            audioPath: resolvedAudioPath,
            delivery: .init(
                autoPasted: entry.autoPasted == true,
                autoSent: entry.autoSent == true,
                copiedToClipboard: entry.copiedToClipboard == true,
                verification: entry.deliveryVerification,
                targetBundleId: includeContextMetadata ? entry.deliveryTargetBundleId : nil
            ),
            memoTitle: nil,
            meetingTitle: nil
        )
        let bucket = dayBucket(for: entry.date)
        let target = bucket.events
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(
            jsonData,
            to: target.url,
            precomputedPath: target.path,
            precomputedCacheKey: target.cacheKey,
            eventID: event.id
        ) else { return false }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: PendingJournalTarget(dateString: bucket.dateString, jsonlURL: target.url))
        return true
    }

    // MARK: - Memo events

    @discardableResult
    func writeMemoEvent(memo: MemoEntry) async -> Bool {
        let wrote = await writeMemoEventLine(memo: memo)
        if let hook = afterWriteEventForTesting {
            await hook()
        }
        return wrote
    }

    private func writeMemoEventLine(memo: MemoEntry) async -> Bool {
        guard beginWrite() else { return false }
        defer { endWrite() }
        let date = memo.date

        let event = ActivityStreamEvent(
            id: memo.id.uuidString,
            timestamp: Self.iso8601Formatter.string(from: date),
            type: .memo,
            text: memo.text,
            rawTranscript: nil,
            selectedText: nil,
            appName: nil,
            bundleId: nil,
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            durationSeconds: memo.duration,
            wordCount: memo.text.split(separator: " ").count,
            mode: DictationMode.memo.rawValue,
            audioPath: memo.audioPath,
            delivery: nil,
            memoTitle: memo.displayTitle,
            meetingTitle: nil
        )

        let bucket = dayBucket(for: date)
        let target = bucket.events
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(
            jsonData,
            to: target.url,
            precomputedPath: target.path,
            precomputedCacheKey: target.cacheKey,
            eventID: event.id
        ) else {
            return false
        }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: PendingJournalTarget(dateString: bucket.dateString, jsonlURL: target.url))
        return true
    }

    // MARK: - Meeting events

    func writeMeetingEvent(entry: MeetingEntry, transcript: String) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        let date = entry.startedAt
        let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmedTranscript.isEmpty ? entry.displayTitle : trimmedTranscript
        let context = CapturedContext(
            appName: entry.detectedApp,
            bundleId: nil,
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil
        )

        let event = ActivityStreamEvent(
            id: entry.id.uuidString,
            timestamp: Self.iso8601Formatter.string(from: date),
            type: .meeting,
            text: text,
            rawTranscript: nil,
            context: context,
            durationSeconds: entry.durationSeconds,
            wordCount: entry.wordCount,
            mode: "meeting",
            audioPath: entry.audioPath,
            delivery: nil,
            memoTitle: nil,
            meetingTitle: entry.displayTitle
        )

        let bucket = dayBucket(for: date)
        let target = bucket.events
        guard let jsonData = try? encoder.encode(event) else { return }
        _ = await Self.appendLine(
            jsonData,
            to: target.url,
            precomputedPath: target.path,
            precomputedCacheKey: target.cacheKey,
            eventID: event.id
        )
        scheduleJournalUpdate(for: PendingJournalTarget(dateString: bucket.dateString, jsonlURL: target.url))
    }

    // MARK: - Ambient events

    func writeAmbientSnapshot(_ snapshot: AmbientContextSnapshot) async {
        await writeAmbientEvent(Self.makeAmbientEvent(from: snapshot), timestamp: snapshot.timestamp)
    }

    /// Event built inside the background write that persisted the snapshot, so
    /// the main thread never re-fetches the unindexed snapshot table by ID.
    func writeAmbientEvent(_ event: AmbientStreamEvent, timestamp: Date) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        let target = dayBucket(for: timestamp).ambient
        guard let jsonData = try? encoder.encode(event) else { return }
        // Recorded so workspace sync doesn't re-import our own line.
        // Skip per-event fsync on high-frequency ambient switches; kernel writeback +
        // size/inode checks handle normal durability without stalling APFS.
        _ = await Self.appendLine(
            jsonData,
            to: target.url,
            precomputedPath: target.path,
            precomputedCacheKey: target.cacheKey,
            eventID: event.id,
            ledger: ambientWriteLedger,
            requiresFsync: false
        )
    }

    private func dayBucket(for date: Date) -> CachedDayBucket {
        let liveTimeZone = effectiveTimeZone()
        let liveIdentifier = liveTimeZone.identifier
        if let cached = cachedDayBucket,
           cached.timeZoneIdentifier == liveIdentifier,
           date >= cached.dayStart,
           date < cached.dayEnd,
           cached.dayStartOffsetSeconds == liveTimeZone.secondsFromGMT(for: cached.dayStart) {
            return cached
        }
        let snapshotTimeZone = TimeZone(identifier: liveIdentifier)
            ?? TimeZone(secondsFromGMT: liveTimeZone.secondsFromGMT(for: date))
            ?? liveTimeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = snapshotTimeZone
        let dayInterval = calendar.dateInterval(of: .day, for: date)
        let dayStart = dayInterval?.start ?? calendar.startOfDay(for: date)
        let dayEnd = dayInterval?.end
            ?? calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(86_400)
        dayFormatter.calendar = calendar
        dayFormatter.timeZone = snapshotTimeZone
        let dateString = dayFormatter.string(from: date)
        let eventsURL = eventsDirectory.appendingPathComponent("\(dateString).jsonl")
        let ambientURL = ambientDirectory.appendingPathComponent("\(dateString).jsonl")
        let bucket = CachedDayBucket(
            dayStart: dayStart,
            dayEnd: dayEnd,
            timeZoneIdentifier: liveIdentifier,
            dayStartOffsetSeconds: snapshotTimeZone.secondsFromGMT(for: dayStart),
            dateString: dateString,
            events: DayTarget(
                url: eventsURL,
                path: eventsURL.path,
                cacheKey: Self.dedupCacheKey(for: eventsURL)
            ),
            ambient: DayTarget(
                url: ambientURL,
                path: ambientURL.path,
                cacheKey: Self.dedupCacheKey(for: ambientURL)
            )
        )
        cachedDayBucket = bucket
        return bucket
    }

    func writeCurrentAmbientSnapshot(_ snapshot: AmbientContextSnapshot) async {
        await writeCurrentAmbientEvent(Self.makeAmbientEvent(from: snapshot))
    }

    func writeCurrentAmbientEvent(_ event: AmbientStreamEvent) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        guard let jsonData = try? encoder.encode(event) else { return }
        await Self.writeData(jsonData, to: currentAmbientFileURL)
    }

    /// Whether `bootstrapAmbientFiles` would write anything. Lets launch skip
    /// fetching the whole snapshot table when the file mirror already exists.
    func needsAmbientBootstrap() async -> Bool {
        let ambientDirectory = ambientDirectory
        let currentAmbientFileURL = currentAmbientFileURL
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let hasHistoryFiles = ((try? fm.contentsOfDirectory(
                at: ambientDirectory,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles
            )) ?? []).contains { $0.pathExtension == "jsonl" }
            return !hasHistoryFiles || !fm.fileExists(atPath: currentAmbientFileURL.path)
        }.value
    }

    /// Maps the whole snapshot table to events on a background context. Handing
    /// main-context models in here faulted every row (and decoded its JSON) on
    /// the main thread during launch.
    func bootstrapAmbientFiles(using dataStore: DataStore) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        let events = await dataStore.fetchMappedInBackground(
            FetchDescriptor<AmbientContextSnapshot>(sortBy: [SortDescriptor(\.timestamp)]),
            map: { Self.makeAmbientEvent(from: $0) }
        )
        guard let latest = events.last else { return }

        let ambientDirectory = ambientDirectory
        let currentAmbientFileURL = currentAmbientFileURL
        let ambientWriteLedger = ambientWriteLedger

        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let hasHistoryFiles = ((try? fm.contentsOfDirectory(
                at: ambientDirectory,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles
            )) ?? []).contains { $0.pathExtension == "jsonl" }
            if !hasHistoryFiles {
                Self.rewriteAmbientHistoryOffMain(
                    using: events,
                    ambientDirectory: ambientDirectory,
                    ledger: ambientWriteLedger
                )
            }
            if !fm.fileExists(atPath: currentAmbientFileURL.path) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let jsonData = try? encoder.encode(latest) {
                    try? jsonData.write(to: currentAmbientFileURL, options: .atomic)
                }
            }
        }.value
    }

    func clearCurrentAmbientSnapshot() async {
        guard beginWrite() else { return }
        defer { endWrite() }
        let currentAmbientFileURL = currentAmbientFileURL
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: currentAmbientFileURL.path) {
                try? fm.removeItem(at: currentAmbientFileURL)
            }
        }.value
    }

    // MARK: - Retention

    func purgeOldFiles(olderThan days: Int) async {
        guard beginWrite() else { return }
        defer { endWrite() }
        guard days > 0, days < 36500 else { return }
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let eventsDirectory = eventsDirectory
        let journalDirectory = journalDirectory
        let ambientDirectory = ambientDirectory
        let audioDirectory = audioDirectory
        await Task.detached(priority: .utility) {
            for dir in [eventsDirectory, journalDirectory, ambientDirectory] {
                Self.purgeFilesByDateStemOffMain(in: dir, before: cutoff)
            }
            Self.purgeFilesByCreationDateOffMain(in: audioDirectory, before: cutoff)
        }.value
    }

    func clearWorkspaceData() async {
        await quiesceForWorkspaceClear()

        let streamRoot = streamRoot
        let directories = [eventsDirectory, journalDirectory, audioDirectory, ambientDirectory]
        await Task.detached(priority: .utility) {
            // Under the stream lock, so no digest render interleaves.
            Self.appendLock.withLock {
                let fm = FileManager.default
                Self.invalidateDedupIndexUnlocked(under: streamRoot)
                if fm.fileExists(atPath: streamRoot.path) {
                    try? fm.removeItem(at: streamRoot)
                }
                Self.invalidateDedupIndexUnlocked(under: streamRoot)
                for dir in directories {
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
            }
        }.value
        isWorkspaceWriteSuspended = false
    }

    /// Prevents new stream mutations and joins every mutation already admitted,
    /// including a detached markdown render owned by the debounce task.
    func quiesceForWorkspaceClear() async {
        isWorkspaceWriteSuspended = true
        let journalTask = journalDebounceTask
        journalTask?.cancel()
        journalDebounceTask = nil
        pendingJournalTargets.removeAll()
        await journalTask?.value
        // Joins every admitted mutation, including a digest render whose
        // debounce task was superseded.
        await waitForActiveWrites()
        let root = streamRoot
        await Task.detached(priority: .userInitiated) {
            Self.closeCachedFDs(under: root)
        }.value
    }

    /// Use when a multi-store clear aborts before `clearWorkspaceData()`.
    func resumeAfterWorkspaceClear() {
        isWorkspaceWriteSuspended = false
    }

    // MARK: - Rollback

    /// Removes one event (and any audio copied for it) from its day's
    /// stream, for an entry rolled back before its commit finished. Other
    /// events in the same file are kept. Returns false when the stream, its
    /// audio or the day's digest could not be updated, so the caller keeps
    /// its cleanup retry.
    @discardableResult
    func removeEvent(id: UUID, date: Date) async -> Bool {
        let eventID = id.uuidString
        let audioDir = audioDirectory
        let journalDir = journalDirectory
        let refreshJournal = !isWorkspaceWriteSuspended
        // The event may sit in a neighbouring day file if the time zone
        // changed since it was written (UTC-12 to UTC+14 spans two days
        // either way). The event's own day comes first.
        var candidates: [(dateString: String, fileURL: URL)] = []
        for offset in [0, -1, 1, -2, 2] {
            let dateString = dayString(for: date, dayOffset: offset)
            guard !candidates.contains(where: { $0.dateString == dateString }) else { continue }
            candidates.append((dateString, eventsDirectory.appendingPathComponent("\(dateString).jsonl")))
        }
        // Digests are refreshed below, in the same lock hold as the removal.
        // A pending refresh for a candidate day (the day it was scheduled
        // for, whatever the time zone is now) is taken over there, so it is
        // run even when that day held nothing of this event.
        var takenOverDateStrings = Set<String>()
        if refreshJournal {
            for candidate in candidates
            where pendingJournalTargets.removeValue(forKey: candidate.dateString) != nil {
                takenOverDateStrings.insert(candidate.dateString)
            }
            if !takenOverDateStrings.isEmpty {
                // Unrelated days stay owed and keep their debounce.
                rescheduleJournalDebounce()
            }
        }
        let dayCandidates = candidates
        let cancelledPendingDateStrings = takenOverDateStrings
        return await Task.detached(priority: .utility) {
            Self.removeEventOffMain(
                eventID: eventID,
                candidates: dayCandidates,
                audioDirectory: audioDir,
                journalDirectory: journalDir,
                refreshJournal: refreshJournal,
                cancelledPendingDateStrings: cancelledPendingDateStrings
            )
        }.value
    }

    /// Removes the event from every candidate day and its audio and, if
    /// asked, re-renders the digest of its own day, of any day it was found
    /// in, of any day that already has a digest (a retry after the line went
    /// but the digest did not), and of the day whose pending refresh was
    /// taken over — all in one hold of the stream lock, so no render that
    /// read the old stream can land afterwards.
    private nonisolated static func removeEventOffMain(
        eventID: String,
        candidates: [(dateString: String, fileURL: URL)],
        audioDirectory: URL,
        journalDirectory: URL,
        refreshJournal: Bool,
        cancelledPendingDateStrings: Set<String>
    ) -> Bool {
        appendLock.withLock {
            var allSucceeded = true
            for (index, candidate) in candidates.enumerated() {
                let streamResult = removeEventFromStreamLocked(eventID: eventID, from: candidate.fileURL)
                allSucceeded = streamResult.succeeded && allSucceeded
                guard refreshJournal else { continue }
                let hasExistingDigest = FileManager.default.fileExists(
                    atPath: journalDirectory.appendingPathComponent("\(candidate.dateString).md").path
                )
                if index == 0 || streamResult.removedAny || hasExistingDigest
                    || cancelledPendingDateStrings.contains(candidate.dateString) {
                    allSucceeded = generateDailyMarkdownLocked(
                        dateString: candidate.dateString,
                        jsonlURL: candidate.fileURL,
                        journalDir: journalDirectory
                    ) && allSucceeded
                }
            }
            allSucceeded = removeEventAudioLocked(eventID: eventID, audioDirectory: audioDirectory) && allSucceeded
            return allSucceeded
        }
    }

    /// Drops the event's line from one day's stream. Call only while
    /// holding `appendLock`. `succeeded` is false when the file could not be
    /// read, rewritten or removed.
    private nonisolated static func removeEventFromStreamLocked(
        eventID: String,
        from fileURL: URL
    ) -> (succeeded: Bool, removedAny: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return (true, false) }
        let existingData: Data
        do {
            existingData = try Data(contentsOf: fileURL)
        } catch {
            return (false, false)
        }
        var kept = Data()
        var removedAny = false
        for rawLine in existingData.split(separator: 0x0A) {
            let line = Data(rawLine)
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               object["id"] as? String == eventID {
                removedAny = true
                continue
            }
            kept.append(line)
            kept.append(0x0A)
        }
        guard removedAny else { return (true, false) }
        do {
            if kept.isEmpty {
                try fm.removeItem(at: fileURL)
            } else {
                try kept.write(to: fileURL, options: .atomic)
            }
            return (true, true)
        } catch {
            return (false, true)
        }
    }

    /// Removes audio copied for the event. Call only while holding
    /// `appendLock`.
    private nonisolated static func removeEventAudioLocked(eventID: String, audioDirectory: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: audioDirectory.path) else { return true }
        let prefix = "\(eventID)."
        let audioFiles: [URL]
        do {
            audioFiles = try fm.contentsOfDirectory(at: audioDirectory, includingPropertiesForKeys: nil)
        } catch {
            return false
        }
        var allRemoved = true
        for url in audioFiles where url.lastPathComponent.hasPrefix(prefix) {
            do {
                try fm.removeItem(at: url)
            } catch {
                allRemoved = false
            }
        }
        return allRemoved
    }

    // MARK: - Private

    private func acquireEventLock(for eventID: UUID) async {
        while lockedDictationEventIDs.contains(eventID) {
            await withCheckedContinuation { cont in
                dictationEventLockWaiters[eventID, default: []].append(cont)
            }
        }
        lockedDictationEventIDs.insert(eventID)
    }

    private func releaseEventLock(for eventID: UUID) {
        lockedDictationEventIDs.remove(eventID)
        if var waiters = dictationEventLockWaiters[eventID], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                dictationEventLockWaiters.removeValue(forKey: eventID)
            } else {
                dictationEventLockWaiters[eventID] = waiters
            }
            next.resume()
        }
    }

    private nonisolated static func existingAudioRelativePathUnlocked(
        in audioDirectory: URL,
        eventID: UUID,
        preferredExtension: String? = nil
    ) -> String? {
        let fm = FileManager.default
        let prefix = "\(eventID.uuidString)."
        var candidateNames: [String] = []
        if let preferredExtension, !preferredExtension.isEmpty {
            candidateNames.append("\(prefix)\(preferredExtension.lowercased())")
        }
        for fallbackExt in ["caf", "m4a", "wav"] {
            let name = "\(prefix)\(fallbackExt)"
            if !candidateNames.contains(name) {
                candidateNames.append(name)
            }
        }
        for name in candidateNames {
            let candidateURL = audioDirectory.appendingPathComponent(name)
            if case .found(let fp) = statPath(at: candidateURL), fp.isRegularFile, fp.size > 0 {
                return "stream/audio/\(name)"
            }
        }
        if let entries = try? fm.contentsOfDirectory(atPath: audioDirectory.path) {
            for entry in entries where entry.hasPrefix(prefix) && !entry.hasPrefix(".") {
                let candidateURL = audioDirectory.appendingPathComponent(entry)
                if case .found(let fp) = statPath(at: candidateURL), fp.isRegularFile, fp.size > 0 {
                    return "stream/audio/\(entry)"
                }
            }
        }
        return nil
    }

    private nonisolated static func existingAudioRelativePathOffMain(
        in audioDirectory: URL,
        eventID: UUID
    ) async -> String? {
        await Task.detached(priority: .utility) {
            existingAudioRelativePathUnlocked(in: audioDirectory, eventID: eventID)
        }.value
    }

    private nonisolated static func copyAudioOffMain(
        from recordingURL: URL?,
        to audioDirectory: URL,
        eventID: UUID
    ) async -> String? {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let preferredExt = recordingURL.flatMap {
                $0.pathExtension.isEmpty ? "m4a" : $0.pathExtension.lowercased()
            }
            if let existing = existingAudioRelativePathUnlocked(
                in: audioDirectory,
                eventID: eventID,
                preferredExtension: preferredExt
            ) {
                return existing
            }

            guard let recordingURL, fm.fileExists(atPath: recordingURL.path) else {
                return nil
            }
            let ext = preferredExt ?? "m4a"
            let fileName = "\(eventID.uuidString).\(ext)"
            let dest = audioDirectory.appendingPathComponent(fileName)
            let stagedTemp = audioDirectory.appendingPathComponent(".\(eventID.uuidString).tmp-\(UUID().uuidString).\(ext)")
            defer { try? fm.removeItem(at: stagedTemp) }

            do {
                try fm.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
                try fm.copyItem(at: recordingURL, to: stagedTemp)
                guard case .found(let stagedFP) = statPath(at: stagedTemp),
                      stagedFP.isRegularFile,
                      stagedFP.size > 0 else {
                    return nil
                }

                if Darwin.link(stagedTemp.path, dest.path) == 0 {
                    _ = fsyncParentDirectory(of: dest)
                    return "stream/audio/\(fileName)"
                }
                if errno == EEXIST {
                    if case .found(let existingFP) = statPath(at: dest),
                       existingFP.isRegularFile,
                       existingFP.size > 0 {
                        return "stream/audio/\(fileName)"
                    }
                    if Darwin.rename(stagedTemp.path, dest.path) == 0 {
                        _ = fsyncParentDirectory(of: dest)
                        return "stream/audio/\(fileName)"
                    }
                }
                return nil
            } catch {
                print("[ActivityStream] Failed to copy audio: \(error)")
                return existingAudioRelativePathUnlocked(
                    in: audioDirectory,
                    eventID: eventID,
                    preferredExtension: ext
                )
            }
        }.value
    }

    private nonisolated static func dedupCacheKey(for url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }

    private nonisolated static func statPath(at url: URL) -> StatResult {
        statPath(atPath: url.path)
    }

    private nonisolated static func statPath(atPath path: String) -> StatResult {
        var st = stat()
        if stat(path, &st) == 0 {
            return .found(FileFingerprint(st))
        }
        return errno == ENOENT ? .missing : .error
    }

    private nonisolated static func fstatFD(_ fd: Int32) -> StatResult {
        var st = stat()
        if Darwin.fstat(fd, &st) == 0 {
            return .found(FileFingerprint(st))
        }
        return .error
    }

    private nonisolated static func writeAllFD(_ fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 {
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private nonisolated static func readAllFD(_ fd: Int32) -> Data? {
        guard Darwin.lseek(fd, 0, SEEK_SET) >= 0 else { return nil }
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.read(fd, base, buf.count)
            }
            if bytesRead > 0 {
                result.append(chunk, count: bytesRead)
            } else if bytesRead == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    private nonisolated static func fsyncFD(_ fd: Int32) -> Bool {
        while Darwin.fsync(fd) != 0 {
            if errno == EINTR { continue }
            return false
        }
        return true
    }

    private nonisolated static func fsyncParentDirectory(of fileURL: URL) -> Bool {
        let dirPath = fileURL.deletingLastPathComponent().path
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return false }
        defer { _ = Darwin.close(dirFD) }
        return fsyncFD(dirFD)
    }

    private nonisolated static func acquireAdvisoryExclusiveLock(_ fd: Int32) -> Bool {
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            return false
        }
        return true
    }

    private nonisolated static func releaseAdvisoryLock(_ fd: Int32) -> Bool {
        while flock(fd, LOCK_UN) != 0 {
            if errno == EINTR { continue }
            return false
        }
        return true
    }

    private nonisolated static func removeDedupIndexUnlocked(for key: String) {
        dedupIndexByPath.removeValue(forKey: key)?.closeCachedFD()
    }

    private nonisolated static func enforceOpenFDLimitUnlocked(keeping protectedKey: String? = nil) {
        var openEntries = dedupIndexByPath.compactMap { key, entry -> (key: String, entry: FileDedupIndex)? in
            guard entry.cachedFD >= 0 else { return nil }
            return (key, entry)
        }
        guard openEntries.count > maxCachedOpenFDs else { return }
        openEntries.sort { $0.entry.lastAccess < $1.entry.lastAccess }
        var remainingOpen = openEntries.count
        for item in openEntries where remainingOpen > maxCachedOpenFDs {
            if item.key == protectedKey { continue }
            item.entry.closeCachedFD()
            remainingOpen -= 1
        }
    }

    private nonisolated static func storeDedupIndexUnlocked(
        for key: String,
        fingerprint: FileFingerprint,
        eventIDs: Set<String>,
        cachedFD: Int32 = -1
    ) {
        dedupAccessSequence &+= 1
        if let existing = dedupIndexByPath[key] {
            if existing.cachedFD != cachedFD {
                existing.closeCachedFD()
                existing.cachedFD = cachedFD
            }
            existing.fingerprint = fingerprint
            existing.eventIDs = eventIDs
            existing.lastAccess = dedupAccessSequence
            if cachedFD >= 0 {
                enforceOpenFDLimitUnlocked(keeping: key)
            }
            return
        }
        if dedupIndexByPath.count >= maxDedupIndexEntries {
            if let lruKey = dedupIndexByPath.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
                removeDedupIndexUnlocked(for: lruKey)
            }
        }
        dedupIndexByPath[key] = FileDedupIndex(
            fingerprint: fingerprint,
            eventIDs: eventIDs,
            lastAccess: dedupAccessSequence,
            cachedFD: cachedFD
        )
        if cachedFD >= 0 {
            enforceOpenFDLimitUnlocked(keeping: key)
        }
    }

    private nonisolated static func invalidateDedupIndex(for fileURL: URL) {
        let cacheKey = dedupCacheKey(for: fileURL)
        appendLock.lock()
        removeDedupIndexUnlocked(for: cacheKey)
        appendLock.unlock()
    }

    private nonisolated static func invalidateDedupIndex(under directory: URL) {
        appendLock.lock()
        invalidateDedupIndexUnlocked(under: directory)
        appendLock.unlock()
    }

    private nonisolated static func invalidateDedupIndexUnlocked(under directory: URL) {
        let prefix = directory.standardizedFileURL.path.lowercased()
        let prefixWithSlash = prefix.hasSuffix("/") ? prefix : prefix + "/"
        let matchingKeys = dedupIndexByPath.keys.filter { key in
            key == prefix || key.hasPrefix(prefixWithSlash)
        }
        for key in matchingKeys {
            removeDedupIndexUnlocked(for: key)
        }
    }

    private nonisolated static func closeCachedFDs(under directory: URL) {
        let prefix = directory.standardizedFileURL.path.lowercased()
        let prefixWithSlash = prefix.hasSuffix("/") ? prefix : prefix + "/"
        appendLock.lock()
        for (key, entry) in dedupIndexByPath where key == prefix || key.hasPrefix(prefixWithSlash) {
            entry.closeCachedFD()
        }
        appendLock.unlock()
    }

    nonisolated static func cachedOpenFDCountForTesting(under directory: URL) -> Int {
        let prefix = directory.standardizedFileURL.path.lowercased()
        let prefixWithSlash = prefix.hasSuffix("/") ? prefix : prefix + "/"
        appendLock.lock()
        defer { appendLock.unlock() }
        return dedupIndexByPath.reduce(0) { count, pair in
            let (key, entry) = pair
            guard key == prefix || key.hasPrefix(prefixWithSlash), entry.cachedFD >= 0 else {
                return count
            }
            return count + 1
        }
    }

    private enum WarmAppendOutcome {
        case succeeded
        case mismatchRetry
        case failed
    }

    private nonisolated static func warmAppendWithLockedFDUnlocked(
        fd: Int32,
        preFP: FileFingerprint,
        cached: FileDedupIndex,
        cacheKey: String,
        fileURL: URL,
        filePath: String,
        line: Data,
        eventID: String?,
        ledger: AmbientStreamWriteLedger?,
        requiresFsync: Bool
    ) -> (outcome: WarmAppendOutcome, keepFD: Bool) {
        dedupAccessSequence &+= 1
        cached.lastAccess = dedupAccessSequence
        // Confirm the live pathname still refers to the locked file before reading cache hits or writing bytes;
        // moving or replacing a parent directory leaves `fstatFD` identity and `nlink > 0` intact.
        guard case .found(let livePathFP) = statPath(atPath: filePath),
              livePathFP == preFP else {
            return (.mismatchRetry, false)
        }
        if let eventID, cached.eventIDs.contains(eventID) {
            onAppendMetricsForTesting?(AppendMetrics(
                bytesRead: 0,
                bytesWritten: 0,
                parsedLines: 0,
                didRepair: false,
                alreadyCommitted: true
            ))
            return (.succeeded, true)
        }

        guard writeAllFD(fd, data: line),
              !requiresFsync || fsyncFD(fd),
              case .found(let postFP) = fstatFD(fd),
              postFP.sameFileIdentity(as: preFP),
              postFP.nlink > 0,
              postFP.size == preFP.size + off_t(line.count) else {
            return (.failed, false)
        }

        onBeforePublishDedupIndexForTesting?(fileURL)
        guard case .found(let verifiedPathFP) = statPath(atPath: filePath),
              verifiedPathFP == postFP else {
            return (.failed, false)
        }

        ledger?.recordWrite(
            precomputedKey: cacheKey,
            modificationDate: FileModificationDate.from(
                mtimeSec: verifiedPathFP.mtimeSec,
                mtimeNsec: verifiedPathFP.mtimeNsec
            )
        )
        let hasEventID = eventID != nil
        if let eventID {
            cached.eventIDs.insert(eventID)
            cached.fingerprint = verifiedPathFP
            dedupAccessSequence &+= 1
            cached.lastAccess = dedupAccessSequence
        }
        onAppendMetricsForTesting?(AppendMetrics(
            bytesRead: 0,
            bytesWritten: line.count,
            parsedLines: 0,
            didRepair: false,
            alreadyCommitted: false
        ))
        return (.succeeded, hasEventID)
    }

    private nonisolated static func createNewStreamFile(
        line: Data,
        at fileURL: URL,
        filePath: String,
        cacheKey: String,
        eventID: String?,
        ledger: AmbientStreamWriteLedger?
    ) -> (handled: Bool, succeeded: Bool, shouldRetry: Bool) {
        let tempURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let tmpFD = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC, 0o600)
        guard tmpFD >= 0 else {
            return (true, false, false)
        }
        var shouldUnlinkTemp = true
        var tmpFDOpen = true
        defer {
            if tmpFDOpen {
                _ = Darwin.close(tmpFD)
            }
            if shouldUnlinkTemp {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        guard writeAllFD(tmpFD, data: line),
              fsyncFD(tmpFD),
              case .found(let preLinkFP) = fstatFD(tmpFD),
              preLinkFP.isRegularFile else {
            return (true, false, false)
        }

        if Darwin.link(tempURL.path, filePath) != 0 {
            if errno == EEXIST {
                return (false, false, true)
            }
            return (true, false, false)
        }
        _ = Darwin.unlink(tempURL.path)
        shouldUnlinkTemp = false
        _ = fsyncParentDirectory(of: fileURL)

        guard case .found(let postPublishFP) = fstatFD(tmpFD),
              postPublishFP.sameContentSnapshot(as: preLinkFP),
              postPublishFP.nlink > 0 else {
            removeDedupIndexUnlocked(for: cacheKey)
            return (true, false, false)
        }

        onBeforePublishDedupIndexForTesting?(fileURL)
        guard case .found(let pathFP) = statPath(atPath: filePath),
              pathFP == postPublishFP,
              pathFP.isRegularFile else {
            removeDedupIndexUnlocked(for: cacheKey)
            return (true, false, false)
        }

        ledger?.recordWrite(
            precomputedKey: cacheKey,
            modificationDate: FileModificationDate.from(
                mtimeSec: pathFP.mtimeSec,
                mtimeNsec: pathFP.mtimeNsec
            )
        )
        if let eventID {
            tmpFDOpen = false
            storeDedupIndexUnlocked(
                for: cacheKey,
                fingerprint: pathFP,
                eventIDs: [eventID],
                cachedFD: tmpFD
            )
        }
        onAppendMetricsForTesting?(AppendMetrics(
            bytesRead: 0,
            bytesWritten: line.count,
            parsedLines: 0,
            didRepair: false,
            alreadyCommitted: false
        ))
        return (true, true, false)
    }

    private nonisolated static func appendLineOffMain(
        _ jsonData: Data,
        to fileURL: URL,
        precomputedPath: String? = nil,
        precomputedCacheKey: String? = nil,
        eventID: String? = nil,
        ledger: AmbientStreamWriteLedger? = nil,
        requiresFsync: Bool = true
    ) -> Bool {
        appendLock.lock()
        defer { appendLock.unlock() }

        var line = jsonData
        line.append(0x0A)
        let cacheKey = precomputedCacheKey ?? dedupCacheKey(for: fileURL)
        let filePath = precomputedPath ?? fileURL.path

        for attempt in 0..<4 {
            if let cached = dedupIndexByPath[cacheKey], cached.cachedFD >= 0 {
                let fd = cached.cachedFD
                var acquiredLock = false
                var keepFD = true
                defer {
                    if acquiredLock && !releaseAdvisoryLock(fd) {
                        keepFD = false
                    }
                    if !keepFD {
                        removeDedupIndexUnlocked(for: cacheKey)
                    }
                }

                guard acquireAdvisoryExclusiveLock(fd) else {
                    keepFD = false
                    if attempt < 3 { continue }
                    return false
                }
                acquiredLock = true

                guard case .found(let preFP) = fstatFD(fd),
                      preFP.isRegularFile,
                      preFP.nlink > 0,
                      cached.fingerprint == preFP else {
                    keepFD = false
                    if attempt < 3 { continue }
                    return false
                }

                let warm = warmAppendWithLockedFDUnlocked(
                    fd: fd,
                    preFP: preFP,
                    cached: cached,
                    cacheKey: cacheKey,
                    fileURL: fileURL,
                    filePath: filePath,
                    line: line,
                    eventID: eventID,
                    ledger: ledger,
                    requiresFsync: requiresFsync
                )
                keepFD = warm.keepFD
                switch warm.outcome {
                case .succeeded:
                    return true
                case .mismatchRetry:
                    if attempt < 3 { continue }
                    return false
                case .failed:
                    return false
                }
            }

            let tryWarmWriteOnly = dedupIndexByPath[cacheKey] != nil
            let openFlags: Int32 = (tryWarmWriteOnly ? O_WRONLY : O_RDWR) | O_APPEND | O_CLOEXEC
            let fd = Darwin.open(filePath, openFlags)
            if fd < 0 {
                removeDedupIndexUnlocked(for: cacheKey)
                if errno == ENOENT {
                    let created = createNewStreamFile(
                        line: line,
                        at: fileURL,
                        filePath: filePath,
                        cacheKey: cacheKey,
                        eventID: eventID,
                        ledger: ledger
                    )
                    if created.handled {
                        return created.succeeded
                    }
                    if created.shouldRetry && attempt < 3 {
                        continue
                    }
                }
                return false
            }
            var closeLocalFD = true
            var acquiredLock = false
            defer {
                if acquiredLock && !closeLocalFD {
                    if !releaseAdvisoryLock(fd) {
                        removeDedupIndexUnlocked(for: cacheKey)
                    }
                } else if closeLocalFD {
                    _ = Darwin.close(fd)
                }
            }

            guard acquireAdvisoryExclusiveLock(fd) else {
                removeDedupIndexUnlocked(for: cacheKey)
                return false
            }
            acquiredLock = true

            guard case .found(let preFP) = fstatFD(fd),
                  preFP.isRegularFile else {
                removeDedupIndexUnlocked(for: cacheKey)
                return false
            }
            guard preFP.nlink > 0 else {
                removeDedupIndexUnlocked(for: cacheKey)
                if attempt < 3 { continue }
                return false
            }

            // Warm O(1) path: O_WRONLY avoids APFS O_RDWR metadata overhead and promotes to cached FD on success.
            if let cached = dedupIndexByPath[cacheKey], cached.fingerprint == preFP {
                let warm = warmAppendWithLockedFDUnlocked(
                    fd: fd,
                    preFP: preFP,
                    cached: cached,
                    cacheKey: cacheKey,
                    fileURL: fileURL,
                    filePath: filePath,
                    line: line,
                    eventID: eventID,
                    ledger: ledger,
                    requiresFsync: requiresFsync
                )
                switch warm.outcome {
                case .succeeded:
                    if warm.keepFD && tryWarmWriteOnly {
                        if cached.cachedFD != fd {
                            cached.closeCachedFD()
                            cached.cachedFD = fd
                        }
                        closeLocalFD = false
                        enforceOpenFDLimitUnlocked(keeping: cacheKey)
                    } else {
                        removeDedupIndexUnlocked(for: cacheKey)
                    }
                    return true
                case .mismatchRetry:
                    removeDedupIndexUnlocked(for: cacheKey)
                    if attempt < 3 { continue }
                    return false
                case .failed:
                    removeDedupIndexUnlocked(for: cacheKey)
                    return false
                }
            }

            // Fingerprint changed while cached under O_WRONLY: evict cache and reopen O_RDWR for cold scan / repair.
            if tryWarmWriteOnly {
                removeDedupIndexUnlocked(for: cacheKey)
                if attempt < 3 { continue }
                return false
            }

            // Cold scan / repair path bound strictly to the same locked O_RDWR file descriptor.
            removeDedupIndexUnlocked(for: cacheKey)
            guard case .found(let livePathFP) = statPath(atPath: filePath),
                  livePathFP == preFP,
                  let existingData = readAllFD(fd),
                  case .found(let readVerifiedFP) = fstatFD(fd),
                  readVerifiedFP == preFP else {
                if attempt < 3 { continue }
                return false
            }

                var repairedExistingData = Data()
                var seenIDs: Set<String> = []
                var alreadyCommitted = false
                var parsedLines = 0

                for rawLine in existingData.split(separator: 0x0A) {
                    parsedLines += 1
                    let existingLine = Data(rawLine)
                    guard let object = try? JSONSerialization.jsonObject(with: existingLine) as? [String: Any] else {
                        continue
                    }
                    if let existingID = object["id"] as? String {
                        seenIDs.insert(existingID)
                        if let eventID, existingID == eventID {
                            alreadyCommitted = true
                        }
                    }
                    repairedExistingData.append(existingLine)
                    repairedExistingData.append(0x0A)
                }

                let needsRepair = repairedExistingData != existingData
                if needsRepair {
                    var replacementData = repairedExistingData
                    var bytesWritten = repairedExistingData.count
                    if !alreadyCommitted {
                        replacementData.append(line)
                        bytesWritten += line.count
                        if let eventID {
                            seenIDs.insert(eventID)
                        }
                    }

                    let tempURL = fileURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(fileURL.lastPathComponent).repair-\(UUID().uuidString)")
                    let tmpFD = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_CLOEXEC, 0o600)
                    guard tmpFD >= 0 else { return false }
                    var shouldUnlinkTemp = true
                    var tmpFDOpen = true
                    defer {
                        if tmpFDOpen {
                            _ = Darwin.close(tmpFD)
                        }
                        if shouldUnlinkTemp {
                            _ = Darwin.unlink(tempURL.path)
                        }
                    }

                    guard writeAllFD(tmpFD, data: replacementData),
                          fsyncFD(tmpFD),
                          case .found(let preRenameFP) = fstatFD(tmpFD),
                          preRenameFP.isRegularFile else {
                        return false
                    }

                    guard case .found(let stillCurrentFP) = statPath(atPath: filePath),
                          stillCurrentFP == preFP else {
                        removeDedupIndexUnlocked(for: cacheKey)
                        return false
                    }
                    guard Darwin.rename(tempURL.path, filePath) == 0 else {
                        return false
                    }
                    shouldUnlinkTemp = false
                    _ = fsyncParentDirectory(of: fileURL)

                    guard case .found(let postRenameFP) = fstatFD(tmpFD),
                          postRenameFP.sameContentSnapshot(as: preRenameFP),
                          postRenameFP.nlink > 0 else {
                        removeDedupIndexUnlocked(for: cacheKey)
                        return false
                    }

                    onBeforePublishDedupIndexForTesting?(fileURL)
                    guard case .found(let verifiedFP) = statPath(atPath: filePath),
                          verifiedFP == postRenameFP else {
                        removeDedupIndexUnlocked(for: cacheKey)
                        return false
                    }

                    ledger?.recordWrite(
                        precomputedKey: cacheKey,
                        modificationDate: FileModificationDate.from(
                            mtimeSec: verifiedFP.mtimeSec,
                            mtimeNsec: verifiedFP.mtimeNsec
                        )
                    )
                    if eventID != nil || alreadyCommitted {
                        tmpFDOpen = false
                        storeDedupIndexUnlocked(
                            for: cacheKey,
                            fingerprint: verifiedFP,
                            eventIDs: seenIDs,
                            cachedFD: tmpFD
                        )
                    } else {
                        storeDedupIndexUnlocked(for: cacheKey, fingerprint: verifiedFP, eventIDs: seenIDs)
                    }
                    onAppendMetricsForTesting?(AppendMetrics(
                        bytesRead: existingData.count,
                        bytesWritten: bytesWritten,
                        parsedLines: parsedLines,
                        didRepair: true,
                        alreadyCommitted: alreadyCommitted
                    ))
                    return true
                }

                if alreadyCommitted {
                    onBeforePublishDedupIndexForTesting?(fileURL)
                    guard case .found(let verifiedFP) = statPath(atPath: filePath),
                          verifiedFP == preFP else {
                        removeDedupIndexUnlocked(for: cacheKey)
                        return false
                    }
                    storeDedupIndexUnlocked(for: cacheKey, fingerprint: verifiedFP, eventIDs: seenIDs)
                    onAppendMetricsForTesting?(AppendMetrics(
                        bytesRead: existingData.count,
                        bytesWritten: 0,
                        parsedLines: parsedLines,
                        didRepair: false,
                        alreadyCommitted: true
                    ))
                    return true
                }

                guard writeAllFD(fd, data: line),
                      !requiresFsync || fsyncFD(fd),
                      case .found(let postFP) = fstatFD(fd),
                      postFP.sameFileIdentity(as: preFP),
                      postFP.size == preFP.size + off_t(line.count) else {
                    removeDedupIndexUnlocked(for: cacheKey)
                    return false
                }

                onBeforePublishDedupIndexForTesting?(fileURL)
                guard case .found(let verifiedFP) = statPath(atPath: filePath),
                      verifiedFP == postFP else {
                    removeDedupIndexUnlocked(for: cacheKey)
                    return false
                }

                ledger?.recordWrite(
                    precomputedKey: cacheKey,
                    modificationDate: FileModificationDate.from(
                        mtimeSec: verifiedFP.mtimeSec,
                        mtimeNsec: verifiedFP.mtimeNsec
                    )
                )
                if let eventID {
                    seenIDs.insert(eventID)
                }
                storeDedupIndexUnlocked(for: cacheKey, fingerprint: verifiedFP, eventIDs: seenIDs)
                onAppendMetricsForTesting?(AppendMetrics(
                    bytesRead: existingData.count,
                    bytesWritten: line.count,
                    parsedLines: parsedLines,
                    didRepair: false,
                    alreadyCommitted: false
                ))
                return true
        }
        removeDedupIndexUnlocked(for: cacheKey)
        return false
    }

    private nonisolated static func appendLine(
        _ jsonData: Data,
        to fileURL: URL,
        precomputedPath: String? = nil,
        precomputedCacheKey: String? = nil,
        eventID: String? = nil,
        ledger: AmbientStreamWriteLedger? = nil,
        requiresFsync: Bool = true
    ) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            appendLineOffMain(
                jsonData,
                to: fileURL,
                precomputedPath: precomputedPath,
                precomputedCacheKey: precomputedCacheKey,
                eventID: eventID,
                ledger: ledger,
                requiresFsync: requiresFsync
            )
        }.value
    }

    private nonisolated static func writeData(_ data: Data, to fileURL: URL) async {
        await Task.detached(priority: .utility) {
            try? data.write(to: fileURL, options: .atomic)
        }.value
    }

    private nonisolated static func rewriteAmbientHistoryOffMain(
        using events: [AmbientStreamEvent],
        ambientDirectory: URL,
        ledger: AmbientStreamWriteLedger
    ) {
        let fm = FileManager.default
        let iso8601Formatter = Self.iso8601Formatter
        let dateFormatter = makeDayFormatter()
        let existingFiles = (try? fm.contentsOfDirectory(
            at: ambientDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )) ?? []
        invalidateDedupIndex(under: ambientDirectory)
        for file in existingFiles where file.pathExtension == "jsonl" {
            try? fm.removeItem(at: file)
        }

        let eventsByDay = Dictionary(grouping: events) { event in
            let date = iso8601Formatter.date(from: event.timestamp) ?? Date.distantPast
            return dateFormatter.string(from: date)
        }

        for (dateString, dayEvents) in eventsByDay {
            let fileURL = ambientDirectory.appendingPathComponent("\(dateString).jsonl")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = dayEvents.reduce(into: Data()) { result, event in
                guard var line = try? encoder.encode(event) else { return }
                line.append(0x0A)
                result.append(line)
            }
            if (try? data.write(to: fileURL, options: .atomic)) != nil {
                // Rebuilt from SwiftData, so there is nothing for sync to import.
                ledger.recordWrite(to: fileURL)
            }
        }
        invalidateDedupIndex(under: ambientDirectory)
    }

    nonisolated static func makeAmbientEvent(from snapshot: AmbientContextSnapshot) -> AmbientStreamEvent {
        AmbientStreamEvent(
            id: snapshot.id.uuidString,
            timestamp: Self.iso8601Formatter.string(from: snapshot.timestamp),
            appName: snapshot.appName,
            bundleId: snapshot.bundleId,
            windowTitle: snapshot.windowTitle,
            browserURL: snapshot.browserURL,
            codeFileName: snapshot.codeFileName,
            slackRecipient: snapshot.slackRecipient,
            focusedFieldContent: snapshot.focusedFieldContent,
            visibleTextSnippets: snapshot.visibleTextSnippets.isEmpty ? nil : snapshot.visibleTextSnippets,
            dwellDurationSeconds: snapshot.dwellDurationSeconds,
            clipboardText: snapshot.clipboardText,
            browserTabs: snapshot.browserTabs.isEmpty ? nil : snapshot.browserTabs,
            notificationAppName: snapshot.notificationAppName,
            notificationBundleId: snapshot.notificationBundleId,
            notificationTitle: snapshot.notificationTitle,
            notificationBody: snapshot.notificationBody,
            notificationURL: snapshot.notificationURL,
            notificationReceivedAt: snapshot.notificationReceivedAt.map {
                Self.iso8601Formatter.string(from: $0)
            }
        )
    }

    private func scheduleJournalUpdate(for target: PendingJournalTarget) {
        guard !isWorkspaceWriteSuspended else { return }
        nextJournalGeneration &+= 1
        pendingJournalTargets[target.dateString] = (target, nextJournalGeneration)
        rescheduleJournalDebounce()
    }

    /// Restarts the debounce for every owed day (or stops it when none is).
    private func rescheduleJournalDebounce() {
        journalDebounceTask?.cancel()
        guard !pendingJournalTargets.isEmpty, !isWorkspaceWriteSuspended else {
            journalDebounceTask = nil
            return
        }
        journalDebounceTaskToken &+= 1
        let token = journalDebounceTaskToken
        let delay = journalDebounceDelayForTesting ?? .seconds(5)
        journalDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingDailyMarkdowns()
            if self.journalDebounceTaskToken == token {
                self.journalDebounceTask = nil
            }
        }
    }

    /// Renders every owed day. A day scheduled again while it rendered keeps
    /// its newer generation and is rendered again.
    private func flushPendingDailyMarkdowns() async {
        while !Task.isCancelled, !isWorkspaceWriteSuspended {
            let snapshot = pendingJournalTargets.sorted { $0.key < $1.key }
            guard !snapshot.isEmpty else { break }
            for (dateString, entry) in snapshot {
                guard !Task.isCancelled, !isWorkspaceWriteSuspended else { return }
                guard pendingJournalTargets[dateString]?.generation == entry.generation else { continue }
                await generateDailyMarkdown(dateString: entry.target.dateString, jsonlURL: entry.target.jsonlURL)
                if pendingJournalTargets[dateString]?.generation == entry.generation {
                    pendingJournalTargets.removeValue(forKey: dateString)
                }
            }
        }
    }

    /// Tests pause a digest render here, before it takes the stream lock.
    var beforeDailyMarkdownGenerationForTesting: (@Sendable () async -> Void)?

    /// Writes the day's Markdown digest from its stream; a day with no
    /// events left loses its digest. The read and the write happen under the
    /// stream lock, so a removal in between cannot be undone by a stale render.
    func generateDailyMarkdown(for date: Date) async {
        let bucket = dayBucket(for: date)
        await generateDailyMarkdown(
            dateString: bucket.dateString,
            jsonlURL: bucket.events.url
        )
    }

    private func generateDailyMarkdown(dateString: String, jsonlURL: URL) async {
        // Counted as a write, so a workspace clear waits for a render already
        // under way (even one whose debounce was superseded).
        guard beginWrite() else { return }
        defer { endWrite() }
        let journalDir = journalDirectory
        let beforeGenerate = beforeDailyMarkdownGenerationForTesting
        let afterRender = afterDailyMarkdownLockedRenderForTesting

        await Task.detached(priority: .utility) {
            if let beforeGenerate { await beforeGenerate() }
            _ = Self.appendLock.withLock {
                Self.generateDailyMarkdownLocked(dateString: dateString, jsonlURL: jsonlURL, journalDir: journalDir)
            }
            if let afterRender { await afterRender() }
        }.value
    }

    /// Renders (or removes) the day's digest. Call only while holding
    /// `appendLock`. Returns false when the digest could not be written or
    /// removed, or its stream could not be read.
    @discardableResult
    private nonisolated static func generateDailyMarkdownLocked(dateString: String, jsonlURL: URL, journalDir: URL) -> Bool {
        let fm = FileManager.default
        let mdURL = journalDir.appendingPathComponent("\(dateString).md")
        func removeDigestIfPresent() -> Bool {
            guard fm.fileExists(atPath: mdURL.path) else { return true }
            do {
                try fm.removeItem(at: mdURL)
                return true
            } catch {
                return false
            }
        }
        guard fm.fileExists(atPath: jsonlURL.path) else {
            return removeDigestIfPresent()
        }
        let data: Data
        do {
            data = try Data(contentsOf: jsonlURL)
        } catch {
            return false
        }

        let decoder = JSONDecoder()
        let events = data.split(separator: 0x0A).compactMap {
            try? decoder.decode(ActivityStreamEvent.self, from: Data($0))
        }
        guard !events.isEmpty else {
            return removeDigestIfPresent()
        }

        let dictationCount = events.filter { $0.type == .dictation }.count
        let memoCount = events.filter { $0.type == .memo }.count
        let meetingCount = events.filter { $0.type == .meeting }.count
        let totalWords = events.reduce(0) { $0 + $1.wordCount }
        let totalDuration = events.reduce(0.0) { $0 + $1.durationSeconds }

        var md = "# Activity — \(dateString)\n\n"
        md += "**\(dictationCount)** dictations, **\(memoCount)** memos, **\(meetingCount)** meetings — "
        md += "**\(totalWords)** words, **\(Self.formatDurationStatic(totalDuration))**\n\n"

        var grouped: [(key: String, events: [ActivityStreamEvent])] = []
        var index: [String: Int] = [:]

        for event in events {
            let key = event.capturedContext.appName
                ?? (event.type == .memo ? "Memos" : event.type == .meeting ? "Meetings" : "Unknown")
            if let i = index[key] {
                grouped[i].events.append(event)
            } else {
                index[key] = grouped.count
                grouped.append((key, [event]))
            }
        }

        for (appName, groupEvents) in grouped {
            md += "## \(appName)\n\n"
            for event in groupEvents {
                let time = Self.formatTimestampStatic(event.timestamp)
                let preview = String(event.text.prefix(120)).replacingOccurrences(of: "\n", with: " ")
                let context = event.capturedContext

                if event.type == .memo, let title = event.memoTitle {
                    md += "- **\(time)** 🎙 _\(title)_\n"
                } else if event.type == .meeting {
                    let title = event.meetingTitle ?? "Meeting"
                    md += "- **\(time)** 📞 _\(title)_"
                    if let appName = context.appName, !appName.isEmpty {
                        md += " · \(appName)"
                    }
                    md += "\n"
                } else {
                    md += "- **\(time)** \(preview)"
                    if let url = context.browserURL {
                        md += " · [\(url)](\(url))"
                    } else if let file = context.codeFileName {
                        md += " · `\(file)`"
                    }
                    md += "\n"
                }
            }
            md += "\n"
        }

        do {
            try md.write(to: mdURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    private func beginWrite() -> Bool {
        guard !isWorkspaceWriteSuspended else { return false }
        activeWriteCount += 1
        return true
    }

    private func endWrite() {
        precondition(activeWriteCount > 0)
        activeWriteCount -= 1
        guard activeWriteCount == 0 else { return }
        let waiters = writeDrainWaiters
        writeDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForActiveWrites() async {
        guard activeWriteCount > 0 else { return }
        await withCheckedContinuation { continuation in
            writeDrainWaiters.append(continuation)
        }
    }

    private nonisolated static func purgeFilesByDateStemOffMain(in directory: URL, before cutoff: Date) {
        let fm = FileManager.default
        let dateFormatter = makeDayFormatter()
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return }

        for file in files {
            let stem = file.deletingPathExtension().lastPathComponent
            guard let fileDate = dateFormatter.date(from: stem), fileDate < cutoff else { continue }
            invalidateDedupIndex(for: file)
            _ = try? fm.removeItem(at: file)
        }
    }

    private nonisolated static func purgeFilesByCreationDateOffMain(in directory: URL, before cutoff: Date) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles
        ) else { return }

        for file in files {
            guard let attrs = try? fm.attributesOfItem(atPath: file.path),
                  let created = attrs[.creationDate] as? Date,
                  created < cutoff else { continue }
            try? fm.removeItem(at: file)
        }
    }

    private nonisolated static func formatDurationStatic(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        let m = total / 60
        let s = total % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    private nonisolated static func formatTimestampStatic(_ iso: String) -> String {
        guard let date = Self.iso8601Formatter.date(from: iso) else {
            return String(iso.prefix(5))
        }
        return makeTimeFormatter().string(from: date)
    }

    private nonisolated static func makeDayFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter
    }

    private nonisolated static func makeISO8601Formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    private nonisolated static func makeTimeFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter
    }
}
