import Foundation
import SwiftData

/// Writes dictation and memo events to a local JSONL stream and generates daily markdown journals.
@MainActor
final class ActivityStreamWriter {

    nonisolated private static let appendLock = NSLock()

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

    /// Tests pin the time zone that day files use.
    var timeZoneForTesting: TimeZone?
    /// Tests act right after a recovered dictation or memo event write
    /// finished (outside the write's drain accounting).
    var afterWriteEventForTesting: (@MainActor () async -> Void)?

    /// The `yyyy-MM-dd` day of `date` (shifted by `dayOffset` days) in the
    /// current time zone, read at call time so a zone change is followed.
    private func dayString(for date: Date, dayOffset: Int = 0) -> String {
        let timeZone = timeZoneForTesting ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = dayOffset == 0
            ? date
            : (calendar.date(byAdding: .day, value: dayOffset, to: date) ?? date)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        return formatter.string(from: day)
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
        ambientWriteLedger: AmbientStreamWriteLedger = .shared
    ) {
        fm = fileManager
        self.ambientWriteLedger = ambientWriteLedger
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
        let context = includeContextMetadata ? entry.capturedContext : nil

        var audioPath = entry.audioPath
        if audioPath == nil,
           saveAudioEnabled, let recordingURL = result.recordingURL,
           fm.fileExists(atPath: recordingURL.path) {
            let ext = recordingURL.pathExtension.isEmpty ? "m4a" : recordingURL.pathExtension.lowercased()
            let fileName = "\(eventID.uuidString).\(ext)"
            let dest = audioDirectory.appendingPathComponent(fileName)
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: recordingURL, to: dest)
                audioPath = "stream/audio/\(fileName)"
            } catch {
                print("[ActivityStream] Failed to copy audio: \(error)")
            }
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

        let dateString = dayString(for: now)
        let fileURL = eventsDirectory.appendingPathComponent("\(dateString).jsonl")
        let target = PendingJournalTarget(dateString: dateString, jsonlURL: fileURL)
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(
            jsonData,
            to: fileURL,
            eventID: event.id
        ) else { return false }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: target)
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
            audioPath: entry.audioPath,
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
        let dateString = dayString(for: entry.date)
        let fileURL = eventsDirectory.appendingPathComponent("\(dateString).jsonl")
        let target = PendingJournalTarget(dateString: dateString, jsonlURL: fileURL)
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(
            jsonData,
            to: fileURL,
            eventID: event.id
        ) else { return false }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: target)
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

        let dateString = dayString(for: date)
        let fileURL = eventsDirectory.appendingPathComponent("\(dateString).jsonl")
        let target = PendingJournalTarget(dateString: dateString, jsonlURL: fileURL)
        guard let jsonData = try? encoder.encode(event) else { return false }
        guard await Self.appendLine(jsonData, to: fileURL, eventID: event.id) else {
            return false
        }
        if let hook = afterAppendEventForTesting {
            await hook()
        }
        scheduleJournalUpdate(for: target)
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

        let dateString = dayString(for: date)
        let fileURL = eventsDirectory.appendingPathComponent("\(dateString).jsonl")
        let target = PendingJournalTarget(dateString: dateString, jsonlURL: fileURL)
        guard let jsonData = try? encoder.encode(event) else { return }
        _ = await Self.appendLine(jsonData, to: fileURL, eventID: event.id)
        scheduleJournalUpdate(for: target)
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
        let fileURL = ambientDirectory.appendingPathComponent("\(dayString(for: timestamp)).jsonl")
        guard let jsonData = try? encoder.encode(event) else { return }
        // Recorded so workspace sync doesn't re-import our own line.
        _ = await Self.appendLine(jsonData, to: fileURL, eventID: event.id, ledger: ambientWriteLedger)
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
                if fm.fileExists(atPath: streamRoot.path) {
                    try? fm.removeItem(at: streamRoot)
                }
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

    private nonisolated static func appendLineOffMain(
        _ jsonData: Data,
        to fileURL: URL,
        eventID: String? = nil,
        ledger: AmbientStreamWriteLedger? = nil
    ) -> Bool {
        appendLock.lock()
        defer { appendLock.unlock() }

        let fm = FileManager.default
        var repairedExistingData = Data()
        var existingData = Data()
        var alreadyCommitted = false
        if fm.fileExists(atPath: fileURL.path) {
            do {
                existingData = try Data(contentsOf: fileURL)
            } catch {
                return false
            }
            // Keep only complete, decodable JSON objects. A process kill during
            // a historical FileHandle append could leave a partial tail; retry
            // must neither concatenate onto it nor treat raw ID bytes as a
            // committed event.
            for rawLine in existingData.split(separator: 0x0A) {
                let line = Data(rawLine)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    continue
                }
                if let eventID, object["id"] as? String == eventID {
                    alreadyCommitted = true
                }
                repairedExistingData.append(line)
                repairedExistingData.append(0x0A)
            }
        }

        var line = jsonData
        line.append(0x0A)

        do {
            let needsRepair = repairedExistingData != existingData
            if needsRepair {
                try repairedExistingData.write(to: fileURL, options: .atomic)
            }
            if alreadyCommitted {
                // Record only a write made here, never someone else's change.
                if needsRepair { ledger?.recordWrite(to: fileURL) }
                return true
            }
            if fm.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                try handle.synchronize()
            } else {
                try line.write(to: fileURL, options: .atomic)
            }
            // Still under `appendLock`, so no other own append lands in between.
            ledger?.recordWrite(to: fileURL)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func appendLine(
        _ jsonData: Data,
        to fileURL: URL,
        eventID: String? = nil,
        ledger: AmbientStreamWriteLedger? = nil
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            appendLineOffMain(jsonData, to: fileURL, eventID: eventID, ledger: ledger)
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
        let iso8601Formatter = makeISO8601Formatter()
        let dateFormatter = makeDayFormatter()
        let existingFiles = (try? fm.contentsOfDirectory(
            at: ambientDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )) ?? []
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
        let dateString = dayString(for: date)
        await generateDailyMarkdown(
            dateString: dateString,
            jsonlURL: eventsDirectory.appendingPathComponent("\(dateString).jsonl")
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
            try? fm.removeItem(at: file)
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
        let iso8601Formatter = makeISO8601Formatter()
        guard let date = iso8601Formatter.date(from: iso) else {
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
