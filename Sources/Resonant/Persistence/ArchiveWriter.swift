import Foundation
import os

actor ArchiveFileMutationCoordinator {
    private var tailsByPath: [String: Task<Void, Never>] = [:]
    private var countsByPath: [String: Int] = [:]

    func run<T: Sendable>(
        for url: URL,
        operation: @escaping @Sendable () -> T
    ) async -> T {
        let key = url.standardizedFileURL.path
        let previous = tailsByPath[key]
        countsByPath[key, default: 0] += 1

        let workTask = Task<T, Never> {
            await previous?.value
            return operation()
        }
        let markerTask = Task<Void, Never> {
            _ = await workTask.value
        }
        tailsByPath[key] = markerTask

        let result = await workTask.value
        let remaining = (countsByPath[key] ?? 1) - 1
        if remaining <= 0 {
            countsByPath.removeValue(forKey: key)
            tailsByPath.removeValue(forKey: key)
        } else {
            countsByPath[key] = remaining
        }
        return result
    }

    func runAsync<T: Sendable>(
        for url: URL,
        operation: @escaping @Sendable () async -> T
    ) async -> T {
        let key = url.standardizedFileURL.path
        let previous = tailsByPath[key]
        countsByPath[key, default: 0] += 1

        let workTask = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        let markerTask = Task<Void, Never> {
            _ = await workTask.value
        }
        tailsByPath[key] = markerTask

        let result = await workTask.value
        let remaining = (countsByPath[key] ?? 1) - 1
        if remaining <= 0 {
            countsByPath.removeValue(forKey: key)
            tailsByPath.removeValue(forKey: key)
        } else {
            countsByPath[key] = remaining
        }
        return result
    }
}

/// Writes per-entry markdown files and copies audio to a date-organized archive directory.
///
/// Archive layout:
/// ```
/// ~/Library/Application Support/Resonant/archive/
/// ├── 2026/
/// │   └── 03/
/// │       └── 18/
/// │           ├── _daily-summary.md
/// │           ├── 09-15-32-a1b2c3d4-….md
/// │           ├── 09-15-32-a1b2c3d4-….caf
/// │           └── ...
/// ```
@MainActor
final class ArchiveWriter {

    struct MeetingWriteResult: Sendable {
        let didCopyRecordingToArchive: Bool
        let createdMarkdownRelativePath: String?
        let createdOriginalTranscriptRelativePath: String?
        let createdAudioRelativePath: String?

        init(
            didCopyRecordingToArchive: Bool,
            createdMarkdownRelativePath: String? = nil,
            createdOriginalTranscriptRelativePath: String? = nil,
            createdAudioRelativePath: String? = nil
        ) {
            self.didCopyRecordingToArchive = didCopyRecordingToArchive
            self.createdMarkdownRelativePath = createdMarkdownRelativePath
            self.createdOriginalTranscriptRelativePath = createdOriginalTranscriptRelativePath
            self.createdAudioRelativePath = createdAudioRelativePath
        }

        var newlyCreatedRelativePaths: [String] {
            [
                createdOriginalTranscriptRelativePath,
                createdMarkdownRelativePath,
                createdAudioRelativePath,
            ].compactMap { $0 }
        }

        var hasCreatedFiles: Bool {
            !newlyCreatedRelativePaths.isEmpty
        }
    }

    struct MeetingRefinementWriteResult: Sendable {
        let originalRelativePath: String?
        let refinedRelativePath: String?
    }

    struct DictationWriteResult {
        let didWriteMarkdown: Bool
        let didCopyRecordingToArchive: Bool
    }

    struct MemoWriteResult {
        let didWriteMarkdown: Bool
        let didCopyRecordingToArchive: Bool
    }

    private struct FileWriteResult: Sendable {
        let audioRelativePath: String?
        let markdownRelativePath: String?
        let didCopyRecordingToArchive: Bool
        let createdAudioRelativePath: String?
        let createdMarkdownRelativePath: String?
    }

    private let fm = FileManager.default
    private let log = Logger.resonant("ArchiveWriter")
    static let fileCoordinator = ArchiveFileMutationCoordinator()
    /// Serializes changes to day directories (entry writes, rollbacks, daily
    /// summaries, purge, clear), so a summary that read a day can never be
    /// written after a rollback changed it. Never held across an await, and
    /// never taken together with `fileCoordinator`.
    private nonisolated static let dayMutationLock = NSLock()
    private nonisolated static let beforeWriteArchiveDayLockHookForTesting = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private nonisolated static let afterWriteArchiveFilesBeforePostCheckHookForTesting = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// Tests pause a summary render here, before it takes the day lock.
    var beforeDailySummaryGenerationForTesting: (@Sendable () async -> Void)?

    nonisolated static func setBeforeWriteArchiveDayLockHookForTesting(_ hook: (@Sendable () -> Void)?) {
        beforeWriteArchiveDayLockHookForTesting.withLock { $0 = hook }
    }

    nonisolated static func setAfterWriteArchiveFilesBeforePostCheckHookForTesting(_ hook: (@Sendable () -> Void)?) {
        afterWriteArchiveFilesBeforePostCheckHookForTesting.withLock { $0 = hook }
    }

    nonisolated static func withDayMutationLockForTesting<T>(_ body: () throws -> T) rethrows -> T {
        try dayMutationLock.withLock(body)
    }

    let appSupportRoot: URL
    private let archiveRoot: URL

    /// Tests pin the time zone that day folders and file names use.
    var timeZoneForTesting: TimeZone?

    private var activeCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneForTesting ?? .current
        return calendar
    }

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()

    /// The day a summary refresh is for: the folder the entry was written
    /// to, resolved once before the write, so a later time-zone change never
    /// moves the refresh to another day.
    private struct PendingSummaryTarget: Hashable {
        let dayDir: URL
        let dateString: String
        var dayKey: String { dayDir.standardizedFileURL.path }
    }

    /// Every day with a summary refresh owed, by day. Each schedule bumps
    /// the day's generation, so a write that lands while that day renders
    /// keeps it owed for the next render.
    private var pendingSummaryTargets: [String: (target: PendingSummaryTarget, generation: UInt64)] = [:]
    private var nextSummaryGeneration: UInt64 = 0
    private var summaryDebounceTask: Task<Void, Never>?
    private var summaryDebounceTaskToken: UInt64 = 0
    /// Renders started and not yet finished; Clear Workspace waits for them.
    private var inFlightSummaryRenderTasks: [UUID: Task<Void, Never>] = [:]
    var summaryDebounceDelayForTesting: Duration?
    /// Runs right after a summary render released the day lock.
    var afterDailySummaryLockedRenderForTesting: (@Sendable () async -> Void)?
    /// Runs after a dictation or memo's files were written, before its
    /// summary refresh is scheduled.
    var afterWriteArchiveFilesForTesting: (@MainActor () async -> Void)?

    // MARK: - Init

    init(appSupportRoot: URL = AppSupportPaths.resonantRoot()) {
        self.appSupportRoot = appSupportRoot
        archiveRoot = appSupportRoot.appendingPathComponent("archive", isDirectory: true)
    }

    // MARK: - Dictation

    /// Writes a dictation archive entry: copies audio, sets `entry.audioPath`, writes `.md`.
    @discardableResult
    func writeDictation(
        entry: DictationEntry,
        rawTranscript: String?,
        deliveredText: String?,
        recordingURL: URL?
    ) async -> DictationWriteResult {
        let parts = DateParts(entry.date, calendar: activeCalendar)
        let baseName = baseName(for: entry.date, id: entry.id)
        let dayDir = parts.dayDirectory(under: archiveRoot)
        let target = PendingSummaryTarget(dayDir: dayDir, dateString: parts.dateString)

        let md = dictationMarkdown(
            entry: entry,
            rawTranscript: rawTranscript,
            deliveredText: deliveredText
        )
        let mdWithCopiedAudio = recordingURL.map { recordingURL in
            let ext = recordingURL.pathExtension.isEmpty
                ? "m4a"
                : recordingURL.pathExtension.lowercased()
            return dictationMarkdown(
                entry: entry,
                rawTranscript: rawTranscript,
                deliveredText: deliveredText,
                audioFileNameOverride: "\(baseName).\(ext)"
            )
        }
        let result = await Self.writeArchiveFilesOffMain(
            archiveRoot: archiveRoot,
            dayDir: dayDir,
            dayRelativePath: parts.relativePath,
            baseName: baseName,
            markdown: md,
            markdownWhenAudioCopied: mdWithCopiedAudio,
            recordingURL: recordingURL,
            label: "dictation"
        )
        entry.audioPath = result.audioRelativePath
        if let hook = afterWriteArchiveFilesForTesting {
            await hook()
        }

        scheduleDailySummaryUpdate(for: target)
        return DictationWriteResult(
            didWriteMarkdown: result.markdownRelativePath != nil,
            didCopyRecordingToArchive: result.didCopyRecordingToArchive
        )
    }

    // MARK: - Memo

    /// Writes a memo archive entry: copies audio from the memo's existing path, writes `.md`.
    @discardableResult
    func writeMemo(memo: MemoEntry) async -> MemoWriteResult {
        let parts = DateParts(memo.date, calendar: activeCalendar)
        let baseName = baseName(for: memo.date, id: memo.id)
        let dayDir = parts.dayDirectory(under: archiveRoot)
        let target = PendingSummaryTarget(dayDir: dayDir, dateString: parts.dateString)

        let sourceURL = memo.audioPath.map(resolveAppSupportPath(_:))
        let md = memoMarkdown(memo: memo, audioFileName: nil)
        let mdWithCopiedAudio = sourceURL.map { sourceURL in
            let ext = sourceURL.pathExtension.isEmpty
                ? "m4a"
                : sourceURL.pathExtension.lowercased()
            return memoMarkdown(
                memo: memo,
                audioFileName: "\(baseName).\(ext)"
            )
        }
        let result = await Self.writeArchiveFilesOffMain(
            archiveRoot: archiveRoot,
            dayDir: dayDir,
            dayRelativePath: parts.relativePath,
            baseName: baseName,
            markdown: md,
            markdownWhenAudioCopied: mdWithCopiedAudio,
            recordingURL: sourceURL,
            label: "memo"
        )
        if let hook = afterWriteArchiveFilesForTesting {
            await hook()
        }

        scheduleDailySummaryUpdate(for: target)
        return MemoWriteResult(
            didWriteMarkdown: result.markdownRelativePath != nil,
            didCopyRecordingToArchive: result.didCopyRecordingToArchive
        )
    }

    // MARK: - Meeting

    @discardableResult
    func writeMeeting(
        session: CompletedMeetingSession,
        entry: MeetingEntry,
        summary: String? = nil,
        refreshOriginalTranscript: Bool = false,
        shouldProceed: (@Sendable () -> Bool)? = nil,
        userNotesOverride: String? = nil,
        postMeetingNotesOverride: String? = nil,
        speakerAliasesOverride: MeetingSpeakerAliasMap? = nil
    ) async -> MeetingWriteResult {
        if let shouldProceed, !shouldProceed() {
            return MeetingWriteResult(didCopyRecordingToArchive: false)
        }
        let parts = DateParts(session.startedAt, calendar: activeCalendar)
        // An offline import can lose its revision while these files are being written.
        // Its cleanup must only ever remove files created by this transcription attempt.
        let archiveID = session.mobileInput == nil ? session.id : UUID()
        let baseName = baseName(for: session.startedAt, id: archiveID)
        let dayDir = parts.dayDirectory(under: archiveRoot)
        let target = PendingSummaryTarget(dayDir: dayDir, dateString: parts.dateString)

        let resolvedSpeakerAliases: MeetingSpeakerAliasMap? =
            speakerAliasesOverride ?? (entry.speakerAliases.isEmpty ? nil : entry.speakerAliases)
        let md = MeetingMarkdownExporter.markdown(
            for: session,
            title: entry.customTitle,
            summary: summary ?? entry.summary,
            speakerAliases: resolvedSpeakerAliases,
            enhancedNotes: entry.enhancedNotes,
            actionItems: entry.actionItems,
            bookmarks: entry.bookmarks.isEmpty ? session.bookmarks : entry.bookmarks,
            templateID: entry.templateID,
            folderID: entry.folderID,
            userNotes: userNotesOverride,
            postMeetingNotes: postMeetingNotesOverride
        )
        let result = await Self.writeArchiveFilesOffMain(
            archiveRoot: archiveRoot,
            dayDir: dayDir,
            dayRelativePath: parts.relativePath,
            baseName: baseName,
            markdown: md,
            recordingURL: session.recordingURL,
            label: "meeting",
            shouldProceed: shouldProceed
        )
        if let shouldProceed, !shouldProceed() {
            let pathsToRollback = [
                result.createdMarkdownRelativePath,
                result.createdAudioRelativePath,
            ].compactMap { $0 }
            if !pathsToRollback.isEmpty {
                await Self.removeCreatedArchiveFilesOffMain(
                    relativePaths: pathsToRollback,
                    appSupportRoot: appSupportRoot
                )
            }
            return MeetingWriteResult(didCopyRecordingToArchive: false)
        }
        let originalResult: (path: String?, createdNewFile: Bool)
        if let markdownRelativePath = result.markdownRelativePath {
            originalResult = await ensureImmutableOriginalTranscriptDetailed(
                markdownPath: markdownRelativePath,
                originalMarkdown: md,
                overwriteExisting: refreshOriginalTranscript,
                shouldProceed: shouldProceed
            )
        } else {
            originalResult = (nil, false)
        }
        let createdOriginalPath = originalResult.createdNewFile ? originalResult.path : nil
        if let shouldProceed, !shouldProceed() {
            let pathsToRollback = [
                createdOriginalPath,
                result.createdMarkdownRelativePath,
                result.createdAudioRelativePath,
            ].compactMap { $0 }
            if !pathsToRollback.isEmpty {
                await Self.removeCreatedArchiveFilesOffMain(
                    relativePaths: pathsToRollback,
                    appSupportRoot: appSupportRoot
                )
            }
            return MeetingWriteResult(didCopyRecordingToArchive: false)
        }
        entry.audioPath = result.audioRelativePath
        entry.markdownPath = result.markdownRelativePath
        entry.originalTranscriptPath = originalResult.path

        scheduleDailySummaryUpdate(for: target)

        return MeetingWriteResult(
            didCopyRecordingToArchive: result.didCopyRecordingToArchive,
            createdMarkdownRelativePath: result.createdMarkdownRelativePath,
            createdOriginalTranscriptRelativePath: createdOriginalPath,
            createdAudioRelativePath: result.createdAudioRelativePath
        )
    }

    /// Removes only the archive files created by an aborted `writeMeeting` call.
    func rollbackNewlyCreatedMeetingFiles(_ result: MeetingWriteResult) async {
        let paths = result.newlyCreatedRelativePaths
        guard !paths.isEmpty else { return }
        await Self.removeCreatedArchiveFilesOffMain(relativePaths: paths, appSupportRoot: appSupportRoot)
    }

    private nonisolated static func removeCreatedArchiveFilesOffMain(
        relativePaths: [String],
        appSupportRoot: URL
    ) async {
        guard !relativePaths.isEmpty else { return }
        await Task.detached(priority: .utility) {
            Self.dayMutationLock.withLock {
                let fm = FileManager.default
                var touchedDayDirs: [String: (dayDir: URL, dateString: String?)] = [:]
                for relativePath in relativePaths {
                    let url = Self.resolveAppSupportPath(relativePath, appSupportRoot: appSupportRoot)
                    Self.restoreWritePermissionsIfNeeded(at: url)
                    _ = Self.removeFileIfPresent(url, fileManager: fm)
                    let dayDir = url.deletingLastPathComponent()
                    let key = dayDir.standardizedFileURL.path
                    if touchedDayDirs[key] == nil {
                        touchedDayDirs[key] = (dayDir, Self.archiveDayDateString(for: dayDir))
                    }
                }
                for target in touchedDayDirs.values {
                    let summaryURL = target.dayDir.appendingPathComponent("_daily-summary.md")
                    if let dateString = target.dateString, fm.fileExists(atPath: summaryURL.path) {
                        _ = Self.generateDailySummaryLocked(dayDir: target.dayDir, dateString: dateString)
                    }
                }
            }
        }.value
    }

    private nonisolated static func archiveDayDateString(for dayDir: URL) -> String? {
        let components = dayDir.standardizedFileURL.pathComponents
        guard components.count >= 4,
              components[components.count - 4] == "archive" else {
            return nil
        }
        let year = components[components.count - 3]
        let month = components[components.count - 2]
        let day = components[components.count - 1]
        guard year.count == 4, month.count == 2, day.count == 2,
              Int(year) != nil, Int(month) != nil, Int(day) != nil else {
            return nil
        }
        return "\(year)-\(month)-\(day)"
    }

    @discardableResult
    func writeImportedMeetingMarkdown(meetingID: UUID, startedAt: Date, markdown: String) async -> String? {
        let parts = DateParts(startedAt, calendar: activeCalendar)
        let baseName = baseName(for: startedAt, id: meetingID)
        let dayDir = parts.dayDirectory(under: archiveRoot)
        let target = PendingSummaryTarget(dayDir: dayDir, dateString: parts.dateString)
        let result = await Self.writeArchiveFilesOffMain(
            archiveRoot: archiveRoot,
            dayDir: dayDir,
            dayRelativePath: parts.relativePath,
            baseName: baseName,
            markdown: markdown,
            recordingURL: nil,
            label: "meeting"
        )
        guard let markdownRelativePath = result.markdownRelativePath else { return nil }
        _ = await ensureImmutableOriginalTranscript(
            markdownPath: markdownRelativePath,
            originalMarkdown: markdown
        )
        scheduleDailySummaryUpdate(for: target)
        return markdownRelativePath
    }

    struct StagedSyncMarkdown: Sendable {
        let temporaryURL: URL
        let relativePath: String
        fileprivate let dateString: String
    }

    /// The temporary file has no archive entry name and is on the destination volume.
    func stageSyncMarkdown(meetingID: UUID, startedAt: Date, markdown: String) async throws -> StagedSyncMarkdown {
        let parts = DateParts(startedAt, calendar: activeCalendar)
        let day = parts.dayDirectory(under: archiveRoot)
        let name = baseName(for: startedAt, id: meetingID) + ".md"
        let staged = StagedSyncMarkdown(
            temporaryURL: day.appendingPathComponent(".sync-" + UUID().uuidString),
            relativePath: parts.relativePath + "/" + name,
            dateString: parts.dateString
        )
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
            try markdown.write(to: staged.temporaryURL, atomically: true, encoding: .utf8)
        }.value
        return staged
    }

    /// Called synchronously after the revision check. Keep the prior file until the row is durable.
    func commitSyncMarkdown(
        _ staged: StagedSyncMarkdown,
        overwriteOriginal: Bool = false,
        saveRow: () throws -> Void
    ) throws {
        let destination = resolveAppSupportPath(staged.relativePath)
        let day = destination.deletingLastPathComponent()
        let original = resolveAppSupportPath(Self.originalTranscriptRelativePath(for: staged.relativePath))
        let backup = day.appendingPathComponent(".sync-backup-" + UUID().uuidString)
        let originalBackup = day.appendingPathComponent(".sync-original-backup-" + UUID().uuidString)
        try Self.dayMutationLock.withLock {
            let hadPrevious = fm.fileExists(atPath: destination.path)
            if hadPrevious {
                try fm.linkItem(at: destination, to: backup)
            }
            guard rename(staged.temporaryURL.path, destination.path) == 0 else {
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                if hadPrevious { try? fm.removeItem(at: backup) }
                throw error
            }
            let originalExistedBeforeCommit = fm.fileExists(atPath: original.path)
            var backedUpOriginal = false
            var replacedOrCreatedOriginal = false
            do {
                if overwriteOriginal && originalExistedBeforeCommit {
                    Self.restoreWritePermissionsIfNeeded(at: original)
                    try fm.linkItem(at: original, to: originalBackup)
                    backedUpOriginal = true
                    try fm.removeItem(at: original)
                }
                if !fm.fileExists(atPath: original.path) {
                    try fm.copyItem(at: destination, to: original)
                    replacedOrCreatedOriginal = true
                }
                try saveRow()
            } catch {
                if hadPrevious {
                    guard rename(backup.path, destination.path) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                } else {
                    try fm.removeItem(at: destination)
                }
                if backedUpOriginal {
                    Self.restoreWritePermissionsIfNeeded(at: original)
                    _ = rename(originalBackup.path, original.path)
                    Self.lockImmutableFile(at: original)
                } else if replacedOrCreatedOriginal {
                    Self.restoreWritePermissionsIfNeeded(at: original)
                    try? fm.removeItem(at: original)
                } else if originalExistedBeforeCommit, fm.fileExists(atPath: original.path) {
                    Self.lockImmutableFile(at: original)
                }
                throw error
            }
            Self.lockImmutableFile(at: original)
            if hadPrevious { try? fm.removeItem(at: backup) }
            if backedUpOriginal { try? fm.removeItem(at: originalBackup) }
        }
        scheduleDailySummaryUpdate(for: PendingSummaryTarget(dayDir: day, dateString: staged.dateString))
    }

    // MARK: - Immutable original & refined meeting transcripts

    nonisolated static let originalTranscriptSuffix = ".original.md"
    nonisolated static let refinedTranscriptSuffix = ".refined.md"

    struct RefinedOverlayStem: Hashable, Sendable {
        let directoryURL: URL
        let exactStem: String
    }

    nonisolated static func resolveAppSupportPath(
        _ path: String,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("file://"), let fileURL = URL(string: trimmed), fileURL.isFileURL {
            return fileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        return appSupportRoot.appendingPathComponent(trimmed)
    }

    /// Strictly validates a UUID overlay version token (`<stem>.<uuid>.refined.md`),
    /// rejecting any dots, path separators, or whitespace in addition to requiring
    /// `UUID(uuidString:) != nil`.
    nonisolated static func isValidRefinedOverlayUUIDToken(_ token: String) -> Bool {
        guard !token.isEmpty,
              !token.contains("."),
              !token.contains("/"),
              !token.contains("\\"),
              token.trimmingCharacters(in: .whitespacesAndNewlines) == token
        else {
            return false
        }
        return UUID(uuidString: token) != nil
    }

    /// Extracts the exact meeting filename stem (without directory) from a meeting archive
    /// filename (`.md`, `.original.md`, or bare stem) or from a refined overlay filename
    /// (`<stem>.refined.md` or `<stem>.<UUID>.refined.md`, stripping `.<UUID>` ONLY when
    /// the middle token strictly parses via `UUID(uuidString:)`).
    nonisolated static func exactMeetingStem(fromFileName fileName: String) -> String {
        if fileName.hasSuffix(refinedTranscriptSuffix) {
            let withoutSuffix = String(fileName.dropLast(refinedTranscriptSuffix.count))
            if let lastDot = withoutSuffix.lastIndex(of: ".") {
                let candidateToken = String(withoutSuffix[withoutSuffix.index(after: lastDot)...])
                let candidateStem = String(withoutSuffix[..<lastDot])
                if !candidateStem.isEmpty, isValidRefinedOverlayUUIDToken(candidateToken) {
                    return candidateStem
                }
            }
            return withoutSuffix
        }
        if fileName.hasSuffix(originalTranscriptSuffix) {
            return String(fileName.dropLast(originalTranscriptSuffix.count))
        }
        if fileName.hasSuffix(".md") {
            return String(fileName.dropLast(".md".count))
        }
        return fileName
    }

    /// Strips `.original.md`, `.<UUID>.refined.md`, `.refined.md`, or `.md` from a relative
    /// or absolute path while preserving its directory prefix verbatim.
    private nonisolated static func exactMeetingPathStem(for path: String) -> String {
        if path.hasSuffix(refinedTranscriptSuffix) {
            let withoutSuffix = String(path.dropLast(refinedTranscriptSuffix.count))
            let lastSlash = withoutSuffix.lastIndex(of: "/")
            let fileNameStart = lastSlash.map { withoutSuffix.index(after: $0) } ?? withoutSuffix.startIndex
            let fileNamePart = withoutSuffix[fileNameStart...]
            if let lastDot = fileNamePart.lastIndex(of: ".") {
                let candidateToken = String(fileNamePart[fileNamePart.index(after: lastDot)...])
                let candidateStem = fileNamePart[..<lastDot]
                if !candidateStem.isEmpty, isValidRefinedOverlayUUIDToken(candidateToken) {
                    return String(withoutSuffix[..<lastDot])
                }
            }
            return withoutSuffix
        }
        if path.hasSuffix(originalTranscriptSuffix) {
            return String(path.dropLast(originalTranscriptSuffix.count))
        }
        if path.hasSuffix(".md") {
            return String(path.dropLast(".md".count))
        }
        return path
    }

    nonisolated static func originalTranscriptRelativePath(for markdownPath: String) -> String {
        "\(exactMeetingPathStem(for: markdownPath))\(originalTranscriptSuffix)"
    }

    nonisolated static func refinedTranscriptRelativePath(for markdownPath: String) -> String {
        "\(exactMeetingPathStem(for: markdownPath))\(refinedTranscriptSuffix)"
    }

    /// Generates a unique refined transcript overlay path (`<stem>.<uuid>.refined.md`)
    /// so repeat refinements never clobber a previously committed refined overlay in place
    /// before SwiftData commits the updated pointer.
    nonisolated static func uniqueRefinedTranscriptRelativePath(
        for markdownPath: String,
        id: UUID = UUID()
    ) -> String {
        "\(exactMeetingPathStem(for: markdownPath)).\(id.uuidString.lowercased())\(refinedTranscriptSuffix)"
    }

    /// Resolves the directory and exact meeting stem used to match refined overlays on disk.
    /// Prefers `archivePath` (`MeetingEntry.markdownPath`), falling back to `refinedTranscriptPath`
    /// when `archivePath` is nil or empty (stripping `.<UUID>.refined.md` only when the middle
    /// token strictly parses via `UUID(uuidString:)`, or `.refined.md`), and finally to
    /// `originalTranscriptPath` if both are nil/empty.
    nonisolated static func exactRefinedOverlayStem(
        archivePath: String?,
        refinedTranscriptPath: String?,
        originalTranscriptPath: String? = nil,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> RefinedOverlayStem? {
        if let trimmedArchive = archivePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedArchive.isEmpty {
            let url = resolveAppSupportPath(trimmedArchive, appSupportRoot: appSupportRoot)
            let stem = exactMeetingStem(fromFileName: url.lastPathComponent)
            if !stem.isEmpty {
                return RefinedOverlayStem(
                    directoryURL: url.deletingLastPathComponent(),
                    exactStem: stem
                )
            }
        }
        if let trimmedRefined = refinedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedRefined.isEmpty,
           trimmedRefined.hasSuffix(refinedTranscriptSuffix) {
            let url = resolveAppSupportPath(trimmedRefined, appSupportRoot: appSupportRoot)
            let stem = exactMeetingStem(fromFileName: url.lastPathComponent)
            if !stem.isEmpty {
                return RefinedOverlayStem(
                    directoryURL: url.deletingLastPathComponent(),
                    exactStem: stem
                )
            }
        }
        if let trimmedOriginal = originalTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedOriginal.isEmpty {
            let url = resolveAppSupportPath(trimmedOriginal, appSupportRoot: appSupportRoot)
            let stem = exactMeetingStem(fromFileName: url.lastPathComponent)
            if !stem.isEmpty {
                return RefinedOverlayStem(
                    directoryURL: url.deletingLastPathComponent(),
                    exactStem: stem
                )
            }
        }
        return nil
    }

    /// Returns `true` iff `fileName` is a refined overlay belonging to `exactStem`:
    /// - Legacy: `<exactStem>.refined.md`
    /// - UUID-versioned: `<exactStem>.<uuid>.refined.md` where `<uuid>` strictly parses via
    ///   `UUID(uuidString:)` and contains no dots or path separators.
    nonisolated static func matchesRefinedOverlayFileName(
        _ fileName: String,
        forExactStem exactStem: String
    ) -> Bool {
        guard !exactStem.isEmpty else { return false }
        if fileName == "\(exactStem)\(refinedTranscriptSuffix)" {
            return true
        }
        let prefix = "\(exactStem)."
        guard fileName.hasPrefix(prefix), fileName.hasSuffix(refinedTranscriptSuffix) else {
            return false
        }
        let middleStart = fileName.index(fileName.startIndex, offsetBy: prefix.count)
        let middleEnd = fileName.index(fileName.endIndex, offsetBy: -refinedTranscriptSuffix.count)
        guard middleStart < middleEnd else { return false }
        let middle = String(fileName[middleStart..<middleEnd])
        return isValidRefinedOverlayUUIDToken(middle)
    }

    nonisolated static func isFileNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isFileNotFoundError(underlying)
        }
        return false
    }

    /// Lists all refined transcript overlays on disk belonging to this exact meeting stem,
    /// plus any explicit `refinedTranscriptPath` (in case it resides outside the derived
    /// archive directory). Missing directories (`ENOENT` / `NSFileReadNoSuchFileError`)
    /// are treated as clean; any other directory-listing error throws.
    ///
    /// To prevent filename ambiguity when a sibling meeting literally has a stem ending in
    /// `.<UUID>` (e.g. `a.<UUID>.md` with legacy overlay `a.<UUID>.refined.md`), any
    /// `<exactStem>.<UUID>.refined.md` candidate is skipped if a sibling archive
    /// `<exactStem>.<UUID>.md` or `<exactStem>.<UUID>.original.md` exists in the directory,
    /// or if its resolved path matches another surviving meeting's active `refinedTranscriptPath`.
    nonisolated static func refinedOverlayURLs(
        archivePath: String?,
        refinedTranscriptPath: String?,
        originalTranscriptPath: String? = nil,
        survivingRefinedPaths: Set<String> = [],
        protectedFiles: ProtectedFileSet? = nil,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default
    ) throws -> [URL] {
        var urlsByStandardizedPath: [String: URL] = [:]
        let protectedStandardizedPaths = Set(
            survivingRefinedPaths.compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot).standardizedFileURL.path
            }
        )

        if let stem = exactRefinedOverlayStem(
            archivePath: archivePath,
            refinedTranscriptPath: refinedTranscriptPath,
            originalTranscriptPath: originalTranscriptPath,
            appSupportRoot: appSupportRoot
        ) {
            do {
                let entries = try fileManager.contentsOfDirectory(
                    at: stem.directoryURL,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                let siblingFileNames = Set(entries.map(\.lastPathComponent))
                let legacyExactFileName = "\(stem.exactStem)\(refinedTranscriptSuffix)"
                for entryURL in entries {
                    let fileName = entryURL.lastPathComponent
                    guard matchesRefinedOverlayFileName(fileName, forExactStem: stem.exactStem) else {
                        continue
                    }
                    let standardizedPath = entryURL.standardizedFileURL.path
                    if protectedStandardizedPaths.contains(standardizedPath)
                        || protectedFiles?.contains(entryURL) == true {
                        continue
                    }
                    if fileName != legacyExactFileName {
                        let candidateLiteralStem = String(fileName.dropLast(refinedTranscriptSuffix.count))
                        if siblingFileNames.contains("\(candidateLiteralStem).md")
                            || siblingFileNames.contains("\(candidateLiteralStem)\(originalTranscriptSuffix)") {
                            continue
                        }
                    }
                    urlsByStandardizedPath[standardizedPath] = entryURL
                }
            } catch {
                if !isFileNotFoundError(error) {
                    throw error
                }
            }
        }

        if let trimmedRefined = refinedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedRefined.isEmpty,
           trimmedRefined.hasSuffix(refinedTranscriptSuffix) {
            let explicitURL = resolveAppSupportPath(trimmedRefined, appSupportRoot: appSupportRoot)
            let standardizedPath = explicitURL.standardizedFileURL.path
            if !protectedStandardizedPaths.contains(standardizedPath)
                && protectedFiles?.contains(explicitURL) != true {
                urlsByStandardizedPath[standardizedPath] = explicitURL
            }
        }

        return urlsByStandardizedPath.values.sorted { $0.path < $1.path }
    }

    /// Removes all refined transcript overlays belonging to this exact meeting stem (active,
    /// legacy, superseded UUID, and staged UUID overlays) plus any explicit `refinedTranscriptPath`
    /// outside the derived archive directory. Never touches `.original.md` or `<stem>.md`.
    /// Missing files/directories (`ENOENT`) are treated as already clean; any other listing or
    /// removal error throws.
    nonisolated static func removeRefinedOverlays(
        archivePath: String?,
        refinedTranscriptPath: String?,
        originalTranscriptPath: String? = nil,
        excludingPath: String? = nil,
        survivingRefinedPaths: Set<String> = [],
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default,
        beforeRemoveItem: (@Sendable (URL) throws -> Void)? = nil
    ) throws {
        let excludedStandardizedPath: String? = {
            guard let trimmed = excludingPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot).standardizedFileURL.path
        }()

        let overlayURLs = try refinedOverlayURLs(
            archivePath: archivePath,
            refinedTranscriptPath: refinedTranscriptPath,
            originalTranscriptPath: originalTranscriptPath,
            survivingRefinedPaths: survivingRefinedPaths,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        )

        for url in overlayURLs {
            if let excludedStandardizedPath,
               url.standardizedFileURL.path == excludedStandardizedPath {
                continue
            }
            guard url.lastPathComponent.hasSuffix(refinedTranscriptSuffix) else { continue }
            try beforeRemoveItem?(url)
            restoreWritePermissionsIfNeeded(at: url)
            do {
                try fileManager.removeItem(at: url)
            } catch {
                if !isFileNotFoundError(error) {
                    throw error
                }
            }
        }
    }

    /// Writes the immutable `.original.md` vault snapshot once and locks it
    /// with both read-only POSIX permissions (`0o444`) and the macOS user
    /// immutable flag (`UF_IMMUTABLE`). If `.original.md` already exists, it is
    /// NEVER overwritten.
    @discardableResult
    func ensureImmutableOriginalTranscript(
        markdownPath: String,
        originalMarkdown: String? = nil,
        overwriteExisting: Bool = false,
        shouldProceed: (@Sendable () -> Bool)? = nil
    ) async -> String? {
        await ensureImmutableOriginalTranscriptDetailed(
            markdownPath: markdownPath,
            originalMarkdown: originalMarkdown,
            overwriteExisting: overwriteExisting,
            shouldProceed: shouldProceed
        ).path
    }

    private func ensureImmutableOriginalTranscriptDetailed(
        markdownPath: String,
        originalMarkdown: String? = nil,
        overwriteExisting: Bool = false,
        shouldProceed: (@Sendable () -> Bool)? = nil
    ) async -> (path: String?, createdNewFile: Bool) {
        if let shouldProceed, !shouldProceed() {
            return (nil, false)
        }
        let originalRelativePath = Self.originalTranscriptRelativePath(for: markdownPath)
        let originalURL = resolveAppSupportPath(originalRelativePath)
        let sourceURL = resolveAppSupportPath(markdownPath)

        return await Task.detached(priority: .utility) { () -> (path: String?, createdNewFile: Bool) in
            Self.dayMutationLock.withLock {
                if let shouldProceed, !shouldProceed() {
                    return (nil, false)
                }
                let fm = FileManager.default
                let existedBeforeWrite = fm.fileExists(atPath: originalURL.path)
                if existedBeforeWrite && !overwriteExisting {
                    Self.lockImmutableFile(at: originalURL)
                    return (originalRelativePath, false)
                }

                let content: String?
                if let originalMarkdown {
                    content = originalMarkdown
                } else {
                    content = try? String(contentsOf: sourceURL, encoding: .utf8)
                }
                guard let content, !content.isEmpty else { return (nil, false) }

                do {
                    try fm.createDirectory(
                        at: originalURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                } catch {
                    Logger.resonant("ArchiveWriter")
                        .error("Failed to create immutable original transcript directory: \(error.localizedDescription, privacy: .public)")
                    return (nil, false)
                }

                if existedBeforeWrite {
                    Self.restoreWritePermissionsIfNeeded(at: originalURL)
                }
                var shouldLockOnExit = true
                defer {
                    if shouldLockOnExit && fm.fileExists(atPath: originalURL.path) {
                        Self.lockImmutableFile(at: originalURL)
                    }
                }

                do {
                    try content.write(to: originalURL, atomically: true, encoding: .utf8)
                    if let shouldProceed, !shouldProceed() {
                        if !existedBeforeWrite {
                            Self.restoreWritePermissionsIfNeeded(at: originalURL)
                            _ = Self.removeFileIfPresent(originalURL, fileManager: fm)
                        }
                        shouldLockOnExit = false
                        return (nil, false)
                    }
                    return (originalRelativePath, !existedBeforeWrite)
                } catch {
                    if existedBeforeWrite && overwriteExisting {
                        try? fm.removeItem(at: originalURL)
                    }
                    Logger.resonant("ArchiveWriter")
                        .error("Failed to write immutable original transcript: \(error.localizedDescription, privacy: .public)")
                    return (nil, false)
                }
            }
        }.value
    }

    /// Writes a refined meeting transcript overlay (`<stem>.<uuid>.refined.md` by default,
    /// or `<stem>.refined.md` when `useUniquePath` is `false`) while guaranteeing that
    /// `<stem>.original.md` is preserved immutably and any previously committed refined
    /// overlay remains intact until SwiftData commits the new path.
    func writeRefinedMeetingTranscript(
        markdownPath: String,
        existingOriginalPath: String? = nil,
        refinedTranscriptBody: String,
        modelLabel: String,
        useUniquePath: Bool = true
    ) async -> MeetingRefinementWriteResult {
        let normalizedBody = Self.normalizedRefinedTranscriptBody(refinedTranscriptBody)
        guard !normalizedBody.isEmpty else {
            return MeetingRefinementWriteResult(
                originalRelativePath: existingOriginalPath,
                refinedRelativePath: nil
            )
        }

        let resolvedOriginalPath: String?
        if let existing = existingOriginalPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty,
           fm.fileExists(atPath: resolveAppSupportPath(existing).path) {
            resolvedOriginalPath = existing
        } else {
            resolvedOriginalPath = await ensureImmutableOriginalTranscript(
                markdownPath: markdownPath,
                originalMarkdown: nil
            )
        }

        let refinedRelativePath = useUniquePath
            ? Self.uniqueRefinedTranscriptRelativePath(for: markdownPath)
            : Self.refinedTranscriptRelativePath(for: markdownPath)
        let refinedURL = resolveAppSupportPath(refinedRelativePath)
        let trimmedModel = modelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? "Local AI" : trimmedModel
        let timestamp = Self.iso8601Formatter.string(from: Date())
        let escapedModel = effectiveModel.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedOriginal = (resolvedOriginalPath ?? markdownPath).replacingOccurrences(of: "\"", with: "\\\"")

        let markdown = """
        ---
        type: meeting_refinement
        refined_by: "\(escapedModel)"
        refined_at: \(timestamp)
        original_transcript: "\(escapedOriginal)"
        ---

        ## Transcript

        \(normalizedBody)
        """

        let didWrite = await Task.detached(priority: .utility) { () -> Bool in
            let fm = FileManager.default
            do {
                try fm.createDirectory(
                    at: refinedURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try markdown.write(to: refinedURL, atomically: true, encoding: .utf8)
                return true
            } catch {
                Logger.resonant("ArchiveWriter")
                    .error("Failed to write refined transcript: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }.value

        return MeetingRefinementWriteResult(
            originalRelativePath: resolvedOriginalPath,
            refinedRelativePath: didWrite ? refinedRelativePath : nil
        )
    }

    /// Deletes only a `.refined.md` overlay file. Refuses to delete `.original.md`.
    @discardableResult
    func removeRefinedMeetingTranscript(refinedPath: String) async -> Bool {
        let trimmed = refinedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(Self.refinedTranscriptSuffix) else { return false }
        let url = resolveAppSupportPath(trimmed)
        return await Task.detached(priority: .utility) { () -> Bool in
            let fm = FileManager.default
            Self.restoreWritePermissionsIfNeeded(at: url)
            do {
                try fm.removeItem(at: url)
                return true
            } catch {
                if Self.isFileNotFoundError(error) {
                    return true
                }
                Logger.resonant("ArchiveWriter")
                    .error("Failed to remove refined transcript: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }.value
    }

    /// Deletes all `.refined.md` overlays belonging to the exact meeting stem (active,
    /// legacy, superseded UUID, and staged UUID overlays) plus any explicit `refinedPath`
    /// outside the derived archive directory. Never touches `.original.md` or `<stem>.md`.
    @discardableResult
    func removeAllRefinedMeetingTranscripts(
        archivePath: String?,
        refinedPath: String?,
        originalTranscriptPath: String? = nil,
        excludingPath: String? = nil
    ) async -> Bool {
        let root = appSupportRoot
        return await Task.detached(priority: .utility) { () -> Bool in
            do {
                try Self.removeRefinedOverlays(
                    archivePath: archivePath,
                    refinedTranscriptPath: refinedPath,
                    originalTranscriptPath: originalTranscriptPath,
                    excludingPath: excludingPath,
                    appSupportRoot: root
                )
                return true
            } catch {
                Logger.resonant("ArchiveWriter")
                    .error("Failed to remove refined transcript overlays: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }.value
    }

    nonisolated static func restoreWritePermissionsIfNeeded(at url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        try? fm.setAttributes([.immutable: false], ofItemAtPath: url.path)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    private nonisolated static func lockImmutableFile(at url: URL) {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        try? fm.setAttributes([.immutable: true], ofItemAtPath: url.path)
    }

    private nonisolated static func normalizedRefinedTranscriptBody(_ body: String) -> String {
        var trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("## Transcript") {
            let remainder = trimmed.dropFirst("## Transcript".count)
            trimmed = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    @discardableResult
    func rewriteMeetingSummary(
        markdownPath: String,
        newSummary: String,
        shouldProceed: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        let url = resolveAppSupportPath(markdownPath)
        let normalizedSummary = newSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSummary.isEmpty else { return false }

        let result = await Self.fileCoordinator.runAsync(for: url) { () -> (didWrite: Bool, meetingDate: Date?, cancelled: Bool) in
            if let shouldProceed, !(await shouldProceed()) {
                return (false, nil, true)
            }
            guard var markdown = try? String(contentsOf: url, encoding: .utf8) else {
                return (false, nil, false)
            }
            let frontmatter = Self.parseFrontmatterStatic(markdown)
            let meetingDate = frontmatter["date"].flatMap {
                ISO8601DateFormatter().date(from: $0)
            }
            markdown = Self.updatedMeetingMarkdown(markdown: markdown, newSummary: normalizedSummary)
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                return (true, meetingDate, false)
            } catch {
                return (false, meetingDate, false)
            }
        }

        if result.cancelled {
            return false
        }
        guard result.didWrite else {
            log.error("Failed to rewrite meeting summary at \(markdownPath, privacy: .public)")
            return false
        }
        // The day folder the file sits in, not its date in today's zone.
        scheduleDailySummaryUpdate(forFileAt: url, meetingDate: result.meetingDate ?? Date())
        return true
    }

    private func scheduleDailySummaryUpdate(forFileAt url: URL, meetingDate: Date) {
        if let day = archiveDay(containing: url) {
            scheduleDailySummaryUpdate(for: PendingSummaryTarget(dayDir: day.dayDir, dateString: day.dateString))
        } else {
            scheduleDailySummaryUpdate(for: meetingDate)
        }
    }

    @discardableResult
    func removeMeetingSummary(
        markdownPath: String,
        shouldProceed: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        let url = resolveAppSupportPath(markdownPath)
        let result = await Self.fileCoordinator.runAsync(for: url) { () -> (didWrite: Bool, meetingDate: Date?, cancelled: Bool) in
            if let shouldProceed, !(await shouldProceed()) { return (false, nil, true) }
            guard let markdown = try? String(contentsOf: url, encoding: .utf8) else { return (false, nil, false) }
            let updated = Self.removingSummarySection(from: markdown)
            guard updated != markdown else { return (true, nil, false) }
            let meetingDate = Self.parseFrontmatterStatic(markdown)["date"].flatMap { ISO8601DateFormatter().date(from: $0) }
            do { try updated.write(to: url, atomically: true, encoding: .utf8); return (true, meetingDate, false) }
            catch { return (false, meetingDate, false) }
        }
        guard !result.cancelled, result.didWrite else { return false }
        _ = result.meetingDate.map { scheduleDailySummaryUpdate(forFileAt: url, meetingDate: $0) }
        return true
    }

    @discardableResult
    func rewriteMeetingSection(
        markdownPath: String,
        heading: String,
        body: String,
        standaloneActionItems: [MeetingActionItem]? = nil,
        standaloneBookmarks: [MeetingBookmark]? = nil,
        shouldProceed: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        let url = resolveAppSupportPath(markdownPath)
        let normalized = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let outcome = await Self.fileCoordinator.runAsync(for: url) { () -> (didWrite: Bool, cancelled: Bool) in
            if let shouldProceed, !(await shouldProceed()) {
                return (false, true)
            }
            guard var markdown = try? String(contentsOf: url, encoding: .utf8) else {
                return (false, false)
            }
            markdown = Self.updatedMeetingSection(
                markdown: markdown,
                heading: heading,
                body: normalized,
                standaloneActionItems: standaloneActionItems,
                standaloneBookmarks: standaloneBookmarks
            )
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                return (true, false)
            } catch {
                return (false, false)
            }
        }
        if !outcome.didWrite && !outcome.cancelled {
            log.error("Failed to rewrite meeting section '\(heading, privacy: .public)' at \(markdownPath, privacy: .public)")
        }
        return outcome.didWrite
    }

    @discardableResult
    func patchMeetingArchive(
        markdownPath: String,
        effectiveTitle: String,
        headingTitle: String,
        userNotes: String,
        postMeetingNotes: String,
        oldSpeakerAliases: MeetingSpeakerAliasMap,
        newSpeakerAliases: MeetingSpeakerAliasMap
    ) async -> Bool {
        let url = resolveAppSupportPath(markdownPath)
        let normalizedOld = MeetingSpeakerAliasResolver.normalized(oldSpeakerAliases)
        let normalizedNew = MeetingSpeakerAliasResolver.normalized(newSpeakerAliases)

        let didWrite = await Self.fileCoordinator.run(for: url) { () -> Bool in
            guard var content = try? String(contentsOf: url, encoding: .utf8) else {
                return false
            }
            content = Self.patchedMeetingArchiveContent(
                content,
                effectiveTitle: effectiveTitle,
                headingTitle: headingTitle,
                userNotes: userNotes,
                postMeetingNotes: postMeetingNotes,
                oldSpeakerAliases: normalizedOld,
                newSpeakerAliases: normalizedNew
            )
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
                return true
            } catch {
                return false
            }
        }
        if !didWrite {
            log.error("Failed to patch meeting archive at \(markdownPath, privacy: .public)")
        }
        return didWrite
    }

    // MARK: - Retention

    func purgeOldArchive(olderThan days: Int) async {
        guard days > 0, days < 36500 else { return }
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let archiveRoot = archiveRoot
        await Task.detached(priority: .utility) {
            Self.dayMutationLock.withLock {
                Self.purgeOldArchiveOffMain(archiveRoot: archiveRoot, cutoff: cutoff)
            }
        }.value
    }

    func clearWorkspaceData() async {
        let summaryTask = summaryDebounceTask
        summaryTask?.cancel()
        summaryDebounceTask = nil
        pendingSummaryTargets.removeAll()
        await summaryTask?.value
        // A render already past its debounce must finish before the archive
        // goes, or it could recreate a summary in it.
        while !inFlightSummaryRenderTasks.isEmpty {
            for task in Array(inFlightSummaryRenderTasks.values) {
                await task.value
            }
        }

        let archiveRoot = archiveRoot
        await Task.detached(priority: .utility) {
            Self.dayMutationLock.withLock {
                let fm = FileManager.default
                if fm.fileExists(atPath: archiveRoot.path) {
                    Self.makeImmutableFilesWritable(under: archiveRoot)
                    try? fm.removeItem(at: archiveRoot)
                }
                try? fm.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
            }
        }.value
    }

    /// Removes everything `writeDictation` wrote for one entry (its Markdown,
    /// archived audio and any other file under its base name), for an entry
    /// rolled back before its commit finished. Returns false when a file
    /// could not be removed or the day's summary could not be refreshed, so
    /// the caller keeps its cleanup retry.
    @discardableResult
    func removeDictation(id: UUID, date: Date, audioRelativePath: String?) async -> Bool {
        let calendar = activeCalendar
        let baseName = baseName(for: date, id: id)
        let idToken = "-\(id.uuidString.lowercased())."
        let audioURL = audioRelativePath.map(resolveAppSupportPath(_:))
        // The entry may sit in a neighbouring day folder if the time zone
        // changed since it was written (UTC-12 to UTC+14 spans two days
        // either way). The entry's own day comes first.
        var candidates: [(dayDir: URL, dateString: String)] = []
        var seenDayPaths = Set<String>()
        for offset in [0, -1, 1, -2, 2] {
            guard let shifted = calendar.date(byAdding: .day, value: offset, to: date) else { continue }
            let parts = DateParts(shifted, calendar: calendar)
            let dayDir = parts.dayDirectory(under: archiveRoot)
            if seenDayPaths.insert(dayDir.standardizedFileURL.path).inserted {
                candidates.append((dayDir, parts.dateString))
            }
        }
        if let audioURL, let audioDay = archiveDay(containing: audioURL),
           seenDayPaths.insert(audioDay.dayDir.standardizedFileURL.path).inserted {
            candidates.append(audioDay)
        }
        // Summaries are refreshed below, in the same lock hold as the removal.
        // A pending refresh for a candidate day (the day it was scheduled
        // for, whatever the time zone is now) is taken over there, so it is
        // run even when that day held nothing of this entry.
        var takenOverDayPaths = Set<String>()
        for dayPath in seenDayPaths where pendingSummaryTargets.removeValue(forKey: dayPath) != nil {
            takenOverDayPaths.insert(dayPath)
        }
        if !takenOverDayPaths.isEmpty {
            // Unrelated days stay owed and keep their debounce.
            rescheduleDailySummaryDebounce()
        }
        let dayCandidates = candidates
        let cancelledPendingDayPaths = takenOverDayPaths
        return await Task.detached(priority: .utility) {
            Self.dayMutationLock.withLock {
                Self.removeDictationOffMain(
                    candidates: dayCandidates,
                    baseName: baseName,
                    idToken: idToken,
                    audioURL: audioURL,
                    cancelledPendingDayPaths: cancelledPendingDayPaths
                )
            }
        }.value
    }

    /// The archive day folder (`archive/YYYY/MM/DD`) holding `fileURL`, if
    /// it is one.
    private func archiveDay(containing fileURL: URL) -> (dayDir: URL, dateString: String)? {
        let dayDir = fileURL.deletingLastPathComponent().standardizedFileURL
        let rootPath = archiveRoot.standardizedFileURL.path
        let dayPath = dayDir.path
        guard dayPath.hasPrefix(rootPath + "/") else { return nil }
        let components = dayPath.dropFirst(rootPath.count + 1).split(separator: "/").map(String.init)
        guard components.count == 3,
              components[0].count == 4, components[1].count == 2, components[2].count == 2,
              components.allSatisfy({ $0.allSatisfy(\.isASCII) && Int($0) != nil }) else {
            return nil
        }
        return (dayDir, "\(components[0])-\(components[1])-\(components[2])")
    }

    /// Removes the entry's files from every candidate day and refreshes the
    /// summary of its own day, of any day it was found in, of any day that
    /// already has a summary (a retry after the files went but the summary
    /// did not), and of the day whose pending refresh was taken over. Call
    /// only while holding `dayMutationLock`.
    private nonisolated static func removeDictationOffMain(
        candidates: [(dayDir: URL, dateString: String)],
        baseName: String,
        idToken: String,
        audioURL: URL?,
        cancelledPendingDayPaths: Set<String>
    ) -> Bool {
        let fm = FileManager.default
        var allRemoved = true
        var summariesUpdated = true
        if let audioURL {
            allRemoved = removeFileIfPresent(audioURL, fileManager: fm)
        }
        for (index, candidate) in candidates.enumerated() {
            var removedAnyInDay = false
            if fm.fileExists(atPath: candidate.dayDir.path) {
                do {
                    let files = try fm.contentsOfDirectory(at: candidate.dayDir, includingPropertiesForKeys: nil)
                    for url in files
                    where url.lastPathComponent.hasPrefix("\(baseName).")
                        || url.lastPathComponent.lowercased().contains(idToken) {
                        removedAnyInDay = true
                        allRemoved = removeFileIfPresent(url, fileManager: fm) && allRemoved
                    }
                } catch {
                    allRemoved = false
                    continue
                }
            }
            let hasExistingSummary = fm.fileExists(
                atPath: candidate.dayDir.appendingPathComponent("_daily-summary.md").path
            )
            if index == 0 || removedAnyInDay || hasExistingSummary
                || cancelledPendingDayPaths.contains(candidate.dayDir.standardizedFileURL.path) {
                summariesUpdated = generateDailySummaryLocked(
                    dayDir: candidate.dayDir,
                    dateString: candidate.dateString
                ) && summariesUpdated
            }
        }
        return allRemoved && summariesUpdated
    }

    /// True when the file is gone afterwards (absent, or removed now).
    private nonisolated static func removeFileIfPresent(_ url: URL, fileManager fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: url.path) else { return true }
        do {
            try fm.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Daily summary

    /// Schedules a refresh of the summary of `date`'s day in the current
    /// zone. Writes resolve their folder before writing and use the target
    /// form instead.
    private func scheduleDailySummaryUpdate(for date: Date) {
        let parts = DateParts(date, calendar: activeCalendar)
        scheduleDailySummaryUpdate(for: PendingSummaryTarget(
            dayDir: parts.dayDirectory(under: archiveRoot),
            dateString: parts.dateString
        ))
    }

    private func scheduleDailySummaryUpdate(for target: PendingSummaryTarget) {
        nextSummaryGeneration &+= 1
        pendingSummaryTargets[target.dayKey] = (target, nextSummaryGeneration)
        rescheduleDailySummaryDebounce()
    }

    /// Restarts the debounce for every owed day (or stops it when none is).
    private func rescheduleDailySummaryDebounce() {
        summaryDebounceTask?.cancel()
        guard !pendingSummaryTargets.isEmpty else {
            summaryDebounceTask = nil
            return
        }
        summaryDebounceTaskToken &+= 1
        let token = summaryDebounceTaskToken
        let delay = summaryDebounceDelayForTesting ?? .seconds(5)
        summaryDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingDailySummaries()
            if self.summaryDebounceTaskToken == token {
                self.summaryDebounceTask = nil
            }
        }
    }

    /// Renders every owed day. A day scheduled again while it rendered keeps
    /// its newer generation and is rendered again.
    private func flushPendingDailySummaries() async {
        while !Task.isCancelled {
            let snapshot = pendingSummaryTargets.sorted { $0.value.target.dateString < $1.value.target.dateString }
            guard !snapshot.isEmpty else { break }
            for (dayKey, entry) in snapshot {
                guard !Task.isCancelled else { return }
                guard pendingSummaryTargets[dayKey]?.generation == entry.generation else { continue }
                await generateDailySummary(dayDir: entry.target.dayDir, dateString: entry.target.dateString)
                if pendingSummaryTargets[dayKey]?.generation == entry.generation {
                    pendingSummaryTargets.removeValue(forKey: dayKey)
                }
            }
        }
    }

    /// Rewrites the day's `_daily-summary.md` from its entries now.
    func generateDailySummary(for date: Date) async {
        let parts = DateParts(date, calendar: activeCalendar)
        await generateDailySummary(dayDir: parts.dayDirectory(under: archiveRoot), dateString: parts.dateString)
    }

    private func generateDailySummary(dayDir: URL, dateString: String) async {
        let beforeGenerate = beforeDailySummaryGenerationForTesting
        let afterRender = afterDailySummaryLockedRenderForTesting
        let renderID = UUID()
        let task = Task.detached(priority: .utility) {
            if let beforeGenerate { await beforeGenerate() }
            _ = Self.dayMutationLock.withLock {
                Self.generateDailySummaryLocked(dayDir: dayDir, dateString: dateString)
            }
            if let afterRender { await afterRender() }
        }
        inFlightSummaryRenderTasks[renderID] = task
        await task.value
        inFlightSummaryRenderTasks.removeValue(forKey: renderID)
    }

    // MARK: - Markdown generation

    private func dictationMarkdown(
        entry: DictationEntry,
        rawTranscript: String?,
        deliveredText: String?,
        audioFileNameOverride: String? = nil
    ) -> String {
        let audioFileName = audioFileNameOverride
            ?? entry.audioPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        let context = entry.capturedContext
        let archiveSnippets = LocalContextPersistencePolicy.archiveVisibleTextSnippets(from: context)

        var yaml: [(String, String)] = [
            ("type", "dictation"),
            ("id", entry.id.uuidString),
            ("date", Self.iso8601Formatter.string(from: entry.date)),
            ("duration_seconds", String(format: "%.1f", entry.duration)),
            ("word_count", "\(entry.wordCount)"),
            ("app", entry.appName),
            ("bundle_id", entry.bundleId),
        ]
        yamlAppendOptional(&yaml, "window_title", context.windowTitle)
        yamlAppendOptional(&yaml, "browser_url", context.browserURL)
        yamlAppendOptional(&yaml, "code_file", context.codeFileName)
        yamlAppendOptional(&yaml, "slack_recipient", context.slackRecipient)
        yamlAppendOptional(&yaml, "selected_text_preview", LocalContextPersistencePolicy.archiveSelectedTextPreview(from: context))
        yamlAppendOptional(&yaml, "focused_field_preview", LocalContextPersistencePolicy.archiveFocusedFieldPreview(from: context))
        if !archiveSnippets.isEmpty {
            yaml.append(("visible_text_snippet_count", "\(context.visibleTextSnippets.count)"))
        }
        yaml.append(("mode", entry.mode))
        yamlAppendOptional(&yaml, "audio", audioFileName)

        var md = "---\n"
        for (key, value) in yaml {
            let formattedValue: String
            switch key {
            case "duration_seconds", "word_count", "visible_text_snippet_count":
                formattedValue = value
            default:
                formattedValue = MeetingMarkdownExporter.yamlScalar(value)
            }
            md += "\(key): \(formattedValue)\n"
        }
        md += "delivery:\n"
        md += "  auto_pasted: \(entry.autoPasted ?? false)\n"
        md += "  auto_sent: \(entry.autoSent ?? false)\n"
        md += "  copied_to_clipboard: \(entry.copiedToClipboard ?? false)\n"
        if let verification = entry.deliveryVerification {
            md += "  verification: \(MeetingMarkdownExporter.yamlScalar(verification))\n"
        }
        md += "---\n\n"

        md += "# Dictation\n\n"

        let displayText = deliveredText ?? entry.text
        md += displayText + "\n"

        if let raw = rawTranscript, !raw.isEmpty,
           raw.trimmed != displayText.trimmed {
            appendSection(&md, heading: "Raw Transcript", blockquote: raw)
        }

        if let audit = entry.vocabularyBoostAuditSummary,
           !audit.decisions.isEmpty {
            md += "\n---\n\n## Vocabulary Boost\n\n"
            for decision in audit.decisions {
                md += "- \(decision.diagnosticLine)\n"
            }
        }

        if let selected = context.selectedText, !selected.trimmed.isEmpty {
            appendSection(&md, heading: "Selected Text", blockquote: selected)
        }

        if let focused = context.focusedFieldContent, !focused.trimmed.isEmpty {
            md += "\n---\n\n## Focused Field Content\n\n"
            md += "```\n" + focused + "\n```\n"
        }

        if !archiveSnippets.isEmpty {
            md += "\n---\n\n## Visible Text Context\n\n"
            for snippet in archiveSnippets {
                md += "- " + snippet.replacingOccurrences(of: "\n", with: " ") + "\n"
            }
        }

        return md
    }

    private func memoMarkdown(memo: MemoEntry, audioFileName: String?) -> String {
        var yaml: [(String, String)] = [
            ("type", "memo"),
            ("id", memo.id.uuidString),
            ("date", Self.iso8601Formatter.string(from: memo.date)),
            ("title", memo.displayTitle),
            ("duration_seconds", String(format: "%.1f", memo.duration)),
            ("word_count", "\(memo.text.split(separator: " ").count)"),
        ]
        yamlAppendOptional(&yaml, "audio", audioFileName)
        var md = "---\n"
        for (key, value) in yaml {
            let formattedValue: String
            switch key {
            case "duration_seconds", "word_count":
                formattedValue = value
            default:
                formattedValue = MeetingMarkdownExporter.yamlScalar(value)
            }
            md += "\(key): \(formattedValue)\n"
        }
        md += "---\n\n"

        md += "# \(memo.displayTitle)\n\n"
        md += memo.text + "\n"

        if let distilled = memo.distilledText,
           !distilled.trimmed.isEmpty {
            md += "\n---\n\n## Distilled\n\n"
            md += distilled + "\n"
        }

        return md
    }

    // MARK: - Helpers

    /// Extracts and caches year/month/day components from a date for path construction.
    private struct DateParts {
        let year: Int
        let month: Int
        let day: Int

        init(_ date: Date, calendar: Calendar = .current) {
            year = calendar.component(.year, from: date)
            month = calendar.component(.month, from: date)
            day = calendar.component(.day, from: date)
        }

        func dayDirectory(under root: URL) -> URL {
            root.appendingPathComponent(String(format: "%04d", year), isDirectory: true)
                .appendingPathComponent(String(format: "%02d", month), isDirectory: true)
                .appendingPathComponent(String(format: "%02d", day), isDirectory: true)
        }

        /// Relative path under App Support: `archive/YYYY/MM/DD`
        var relativePath: String {
            String(format: "archive/%04d/%02d/%02d", year, month, day)
        }

        var dateString: String {
            String(format: "%04d-%02d-%02d", year, month, day)
        }
    }

    /// File base name: `HH-mm-ss-{full UUID}`. The full identity prevents a
    /// same-second 16-bit prefix collision from overwriting retained audio.
    private func baseName(for date: Date, id: UUID) -> String {
        let calendar = activeCalendar
        let h = calendar.component(.hour, from: date)
        let m = calendar.component(.minute, from: date)
        let s = calendar.component(.second, from: date)
        return String(
            format: "%02d-%02d-%02d-%@",
            h,
            m,
            s,
            id.uuidString.lowercased()
        )
    }

    /// Copies an audio file into `dayDir`, returning the destination file name on success.
    @discardableResult
    private func copyAudio(from sourceURL: URL, to dayDir: URL, baseName: String, label: String) -> String? {
        guard fm.fileExists(atPath: sourceURL.path) else { return nil }
        let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension.lowercased()
        let audioFileName = "\(baseName).\(ext)"
        let dest = dayDir.appendingPathComponent(audioFileName)
        do {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: sourceURL, to: dest)
            return audioFileName
        } catch {
            log.error("Failed to copy \(label, privacy: .public) audio: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func ensureDirectory(_ url: URL) {
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func resolveAppSupportPath(_ relativePath: String) -> URL {
        Self.resolveAppSupportPath(relativePath, appSupportRoot: appSupportRoot)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        let m = total / 60
        let s = total % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    private func appendSection(_ md: inout String, heading: String, blockquote text: String) {
        md += "\n---\n\n## \(heading)\n\n"
        md += "> " + text.replacingOccurrences(of: "\n", with: "\n> ") + "\n"
    }

    private func yamlAppendOptional(_ pairs: inout [(String, String)], _ key: String, _ value: String?) {
        if let value, !value.trimmed.isEmpty {
            pairs.append((key, value))
        }
    }

    /// Parses simple YAML frontmatter from `---` delimited markdown.
    private func parseFrontmatter(_ content: String) -> [String: String] {
        let lines = content.components(separatedBy: .newlines)
        guard lines.first == "---" else { return [:] }

        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "---" { break }
            if line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colonIndex]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    private nonisolated static func writeArchiveFilesOffMain(
        archiveRoot: URL,
        dayDir: URL,
        dayRelativePath: String,
        baseName: String,
        markdown: String,
        markdownWhenAudioCopied: String? = nil,
        recordingURL: URL?,
        label: String,
        shouldProceed: (@Sendable () -> Bool)? = nil
    ) async -> FileWriteResult {
        await Task.detached(priority: .utility) {
            Self.beforeWriteArchiveDayLockHookForTesting.withLock { $0 }?()
            // Under the day lock, so no summary render interleaves.
            let writeResult = Self.dayMutationLock.withLock {
                if let shouldProceed, !shouldProceed() {
                    return FileWriteResult(
                        audioRelativePath: nil,
                        markdownRelativePath: nil,
                        didCopyRecordingToArchive: false,
                        createdAudioRelativePath: nil,
                        createdMarkdownRelativePath: nil
                    )
                }
                let fm = FileManager.default
                try? fm.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
                try? fm.createDirectory(at: dayDir, withIntermediateDirectories: true)

                var audioRelativePath: String?
                var createdAudioRelativePath: String?
                var copiedAudioURL: URL?
                var didCopyRecordingToArchive = false

                if let recordingURL, fm.fileExists(atPath: recordingURL.path) {
                    let ext = recordingURL.pathExtension.isEmpty ? "m4a" : recordingURL.pathExtension.lowercased()
                    let audioFileName = "\(baseName).\(ext)"
                    let destinationURL = dayDir.appendingPathComponent(audioFileName)
                    let audioExistedBeforeWrite = fm.fileExists(atPath: destinationURL.path)
                    let stagedURL = dayDir.appendingPathComponent(".\(audioFileName).\(UUID().uuidString.lowercased()).tmp")
                    do {
                        try fm.copyItem(at: recordingURL, to: stagedURL)
                        if audioExistedBeforeWrite {
                            _ = try fm.replaceItemAt(destinationURL, withItemAt: stagedURL)
                        } else {
                            try fm.moveItem(at: stagedURL, to: destinationURL)
                        }
                        let relativeAudio = "\(dayRelativePath)/\(audioFileName)"
                        audioRelativePath = relativeAudio
                        didCopyRecordingToArchive = true
                        if !audioExistedBeforeWrite {
                            createdAudioRelativePath = relativeAudio
                            copiedAudioURL = destinationURL
                        }
                    } catch {
                        try? fm.removeItem(at: stagedURL)
                        Logger.resonant("ArchiveWriter")
                            .error("Failed to copy \(label, privacy: .public) audio: \(error.localizedDescription, privacy: .public)")
                    }
                }

                let resolvedMarkdown = didCopyRecordingToArchive
                    ? (markdownWhenAudioCopied ?? markdown)
                    : markdown
                let markdownFileName = "\(baseName).md"
                let markdownURL = dayDir.appendingPathComponent(markdownFileName)
                let markdownExistedBeforeWrite = fm.fileExists(atPath: markdownURL.path)
                do {
                    try resolvedMarkdown.write(to: markdownURL, atomically: true, encoding: .utf8)
                } catch {
                    print("[ArchiveWriter] Failed to write markdown: \(error)")
                    return FileWriteResult(
                        audioRelativePath: audioRelativePath,
                        markdownRelativePath: nil,
                        didCopyRecordingToArchive: didCopyRecordingToArchive,
                        createdAudioRelativePath: createdAudioRelativePath,
                        createdMarkdownRelativePath: nil
                    )
                }

                let markdownRelativePath = "\(dayRelativePath)/\(markdownFileName)"
                let createdMarkdownRelativePath = markdownExistedBeforeWrite ? nil : markdownRelativePath

                if let shouldProceed, !shouldProceed() {
                    if !markdownExistedBeforeWrite {
                        _ = Self.removeFileIfPresent(markdownURL, fileManager: fm)
                    }
                    if let copiedAudioURL {
                        _ = Self.removeFileIfPresent(copiedAudioURL, fileManager: fm)
                    }
                    return FileWriteResult(
                        audioRelativePath: nil,
                        markdownRelativePath: nil,
                        didCopyRecordingToArchive: false,
                        createdAudioRelativePath: nil,
                        createdMarkdownRelativePath: nil
                    )
                }

                return FileWriteResult(
                    audioRelativePath: audioRelativePath,
                    markdownRelativePath: markdownRelativePath,
                    didCopyRecordingToArchive: didCopyRecordingToArchive,
                    createdAudioRelativePath: createdAudioRelativePath,
                    createdMarkdownRelativePath: createdMarkdownRelativePath
                )
            }
            if writeResult.createdMarkdownRelativePath != nil || writeResult.createdAudioRelativePath != nil {
                Self.afterWriteArchiveFilesBeforePostCheckHookForTesting.withLock { $0 }?()
            }
            return writeResult
        }.value
    }

    private nonisolated static func purgeOldArchiveOffMain(archiveRoot: URL, cutoff: Date) {
        let fm = FileManager.default
        let calendar = Calendar.current

        guard let yearDirs = try? fm.contentsOfDirectory(
            at: archiveRoot, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return }

        for yearDir in yearDirs {
            guard let year = Int(yearDir.lastPathComponent) else { continue }

            guard let monthDirs = try? fm.contentsOfDirectory(
                at: yearDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            ) else { continue }

            for monthDir in monthDirs {
                guard let month = Int(monthDir.lastPathComponent) else { continue }

                guard let dayDirs = try? fm.contentsOfDirectory(
                    at: monthDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                ) else { continue }

                for dayDir in dayDirs {
                    guard let day = Int(dayDir.lastPathComponent) else { continue }
                    var comps = DateComponents()
                    comps.year = year
                    comps.month = month
                    comps.day = day
                    guard let dirDate = calendar.date(from: comps), dirDate < cutoff else { continue }
                    makeImmutableFilesWritable(under: dayDir)
                    try? fm.removeItem(at: dayDir)
                }

                if (try? fm.contentsOfDirectory(atPath: monthDir.path))?.isEmpty == true {
                    try? fm.removeItem(at: monthDir)
                }
            }

            if (try? fm.contentsOfDirectory(atPath: yearDir.path))?.isEmpty == true {
                try? fm.removeItem(at: yearDir)
            }
        }
    }

    /// Renders (or removes) the day's summary. Call only while holding
    /// `dayMutationLock`. Returns false when the summary could not be
    /// written or removed.
    private nonisolated static func readFrontmatterPrefix(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096) else {
            return nil
        }
        let prefix = String(decoding: data, as: UTF8.self)
        let lines = prefix.components(separatedBy: .newlines)
        if lines.first == "---", lines.dropFirst().contains(where: { $0 == "---" }) {
            return prefix
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    @discardableResult
    private nonisolated static func generateDailySummaryLocked(dayDir: URL, dateString: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dayDir.path) else { return true }

        guard let files = try? fm.contentsOfDirectory(
            at: dayDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return false }

        let mdFiles = files
            .filter {
                $0.pathExtension == "md"
                    && !$0.lastPathComponent.hasPrefix("_")
                    && !$0.lastPathComponent.hasSuffix(".original.md")
                    && !$0.lastPathComponent.hasSuffix(".refined.md")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        // A day with no entries left loses its summary.
        guard !mdFiles.isEmpty else {
            return removeFileIfPresent(dayDir.appendingPathComponent("_daily-summary.md"), fileManager: fm)
        }

        struct TimelineEntry {
            let time: String
            let label: String
            let fileName: String
            let wordCount: Int
        }

        var dictationCount = 0
        var memoCount = 0
        var meetingCount = 0
        var totalWords = 0
        var totalDuration: Double = 0
        var timeline: [TimelineEntry] = []

        for file in mdFiles {
            guard let content = readFrontmatterPrefix(from: file) else { continue }
            let frontmatter = parseFrontmatterStatic(content)

            let type = frontmatter["type"] ?? ""
            let words = Int(frontmatter["word_count"] ?? "") ?? 0
            let duration = Double(frontmatter["duration_seconds"] ?? "") ?? 0

            totalWords += words
            totalDuration += duration

            let fileName = file.lastPathComponent
            let stem = file.deletingPathExtension().lastPathComponent
            let timePart = String(stem.prefix(5)).replacingOccurrences(of: "-", with: ":")

            switch type {
            case "dictation":
                dictationCount += 1
                let app = frontmatter["app"] ?? "Unknown"
                timeline.append(TimelineEntry(time: timePart, label: "Dictation in \(app)", fileName: fileName, wordCount: words))
            case "memo":
                memoCount += 1
                let title = frontmatter["title"] ?? "Untitled memo"
                timeline.append(TimelineEntry(time: timePart, label: "Memo: \(title)", fileName: fileName, wordCount: words))
            case "meeting":
                meetingCount += 1
                let title = frontmatter["title"] ?? "Meeting"
                let app = frontmatter["app"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedApp = (app?.isEmpty == false) ? app : nil
                let label = resolvedApp.map { "\(title) (\($0))" } ?? title
                timeline.append(TimelineEntry(time: timePart, label: "Meeting: \(label)", fileName: fileName, wordCount: words))
            default:
                break
            }
        }

        let durationFormatted = formatDurationStatic(totalDuration)
        let wordCountFormatter = NumberFormatter()
        wordCountFormatter.numberStyle = .decimal
        let formattedWordCount = wordCountFormatter.string(from: NSNumber(value: totalWords)) ?? "\(totalWords)"
        var md = """
        ---
        type: daily_summary
        date: \(dateString)
        dictation_count: \(dictationCount)
        memo_count: \(memoCount)
        total_words: \(totalWords)
        total_duration_seconds: \(totalDuration)
        ---

        # Daily Summary \u{2014} \(dateString)

        **\(dictationCount)** dictations \u{00B7} **\(memoCount)** memos \u{00B7} **\(meetingCount)** meetings \u{00B7} **\(formattedWordCount)** words \u{00B7} **\(durationFormatted)**

        ## Timeline\n\n
        """

        for entry in timeline {
            md += "- `\(entry.time)` \u{2014} [\(entry.label)](./\(entry.fileName)) \u{2014} \(entry.wordCount) words\n"
        }

        let summaryURL = dayDir.appendingPathComponent("_daily-summary.md")
        do {
            try md.write(to: summaryURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    private nonisolated static func formatDurationStatic(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        let m = total / 60
        let s = total % 60
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    private nonisolated static func parseFrontmatterStatic(_ content: String) -> [String: String] {
        let lines = content.components(separatedBy: .newlines)
        guard lines.first == "---" else { return [:] }

        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "---" { break }
            if line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colonIndex]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    private nonisolated static let summaryBoundaryMarkers: [String] = [
        "\n## Enhanced Notes\n",
        "\n## Action Items\n\n",
        "\n## Bookmarked Moments\n\n",
        "\n## Transcript\n",
        "\n## Notes\n",
        "\n## Post-Meeting Notes\n",
    ]

    private nonisolated static func normalizedSummaryMarkdown(_ summary: String) -> String {
        summary
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { line in
                if line.hasPrefix("## ") {
                    return "### " + line.dropFirst(3)
                }
                return line
            }
            .joined(separator: "\n")
    }

    nonisolated static func updatedMeetingMarkdown(markdown: String, newSummary: String) -> String {
        let normalizedSummary = normalizedSummaryMarkdown(newSummary)
        guard !normalizedSummary.isEmpty else { return markdown }

        var updated = markdown
        let summaryMarker = "\n## Summary\n"

        if let summaryRange = updated.range(of: summaryMarker) {
            let searchStart = updated.index(before: summaryRange.upperBound)
            let summaryEnd = nextTopLevelSectionBound(
                in: updated,
                after: searchStart,
                markers: summaryBoundaryMarkers
            )
            updated.replaceSubrange(
                summaryRange.lowerBound..<summaryEnd,
                with: "\n## Summary\n\n\(normalizedSummary)\n"
            )
            return updated
        }

        if let transcriptRange = updated.range(of: "\n## Transcript\n") {
            updated.insert(contentsOf: "\n## Summary\n\n\(normalizedSummary)\n", at: transcriptRange.lowerBound)
            return updated
        }

        if !updated.hasSuffix("\n") {
            updated += "\n"
        }
        updated += "\n## Summary\n\n\(normalizedSummary)\n"
        return updated
    }

    nonisolated static func removingSummarySection(from markdown: String) -> String {
        let summaryMarker = "\n## Summary\n"
        guard let summaryRange = markdown.range(of: summaryMarker) else {
            return markdown
        }
        let searchStart = markdown.index(before: summaryRange.upperBound)
        let summaryEnd = nextTopLevelSectionBound(
            in: markdown,
            after: searchStart,
            markers: summaryBoundaryMarkers
        )
        var updated = markdown
        updated.removeSubrange(summaryRange.lowerBound..<summaryEnd)
        return updated
    }

    private nonisolated static func makeImmutableFilesWritable(under directory: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for case let fileURL as URL in enumerator where fileURL.lastPathComponent.hasSuffix(".original.md") {
            restoreWritePermissionsIfNeeded(at: fileURL)
        }
    }

    private nonisolated static let knownTopLevelSectionMarkers: [String] = [
        "\n## Summary\n",
        "\n## Enhanced Notes\n",
        "\n## Action Items\n",
        "\n## Bookmarked Moments\n",
        "\n## Transcript\n",
        "\n## Notes\n",
        "\n## Post-Meeting Notes\n",
    ]

    /// Legacy unmarked Enhanced Notes contain synthesizer-generated subsections
    /// such as `## Action Items` and `## Bookmarked Moments` before Transcript/Notes.
    private nonisolated static let legacyEnhancedNotesBoundaryMarkers: [String] = [
        "\n## Transcript\n",
        "\n## Notes\n",
        "\n## Post-Meeting Notes\n",
    ]

    private nonisolated static func nextTopLevelSectionBound(
        in markdown: String,
        after start: String.Index,
        markers: [String] = knownTopLevelSectionMarkers
    ) -> String.Index {
        var earliest = markdown.endIndex
        for marker in markers {
            if let match = markdown.range(of: marker, range: start..<markdown.endIndex),
               match.lowerBound < earliest {
                earliest = match.lowerBound
            }
        }
        return earliest
    }

    nonisolated static func updatedMeetingSection(
        markdown: String,
        heading: String,
        body: String,
        standaloneActionItems: [MeetingActionItem]? = nil,
        standaloneBookmarks: [MeetingBookmark]? = nil
    ) -> String {
        let normalized = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return markdown }

        let isEnhanced = heading == "Enhanced Notes"
        let normalizedEnhancedBody = isEnhanced
            ? MeetingMarkdownExporter.normalizedEnhancedNotesBody(normalized)
            : nil
        let formattedSection: String = {
            if let normalizedEnhancedBody {
                return "\n## Enhanced Notes\n\n\(MeetingMarkdownExporter.enhancedNotesStartMarker)\n\(normalizedEnhancedBody)\n\(MeetingMarkdownExporter.enhancedNotesEndMarker)\n"
            }
            return "\n## \(heading)\n\n\(normalized)\n"
        }()

        var updated = markdown
        let marker = "\n## \(heading)\n"

        if let range = updated.range(of: marker) {
            var boundaryMarkers = isEnhanced ? legacyEnhancedNotesBoundaryMarkers : knownTopLevelSectionMarkers
            if isEnhanced {
                // Keep standalone exported sections (`\n## ...\n\n`) intact initially so
                // each can be reconciled independently below, while sweeping single-newline
                // synthesizer subheadings.
                boundaryMarkers.append(contentsOf: ["\n## Action Items\n\n", "\n## Bookmarked Moments\n\n"])
            }
            let sectionSearchStart = updated.index(before: range.upperBound)
            let sectionBound = nextTopLevelSectionBound(
                in: updated,
                after: sectionSearchStart,
                markers: boundaryMarkers
            )
            let end: String.Index
            if isEnhanced,
               let endMarkerRange = updated.range(
                   of: MeetingMarkdownExporter.enhancedNotesEndMarker,
                   range: sectionSearchStart..<sectionBound
               ) {
                if endMarkerRange.upperBound < updated.endIndex && updated[endMarkerRange.upperBound] == "\n" {
                    end = updated.index(after: endMarkerRange.upperBound)
                } else {
                    end = endMarkerRange.upperBound
                }
            } else {
                end = sectionBound
            }
            updated.replaceSubrange(
                range.lowerBound..<end,
                with: formattedSection
            )
            if let normalizedEnhancedBody {
                let postEnhancedStart = updated.index(range.lowerBound, offsetBy: formattedSection.count)
                reconcileStandalonePostEnhancedSections(
                    in: &updated,
                    from: postEnhancedStart,
                    enhancedNotesBody: normalizedEnhancedBody,
                    standaloneActionItems: standaloneActionItems,
                    standaloneBookmarks: standaloneBookmarks
                )
            }
            return updated
        }

        if let normalizedEnhancedBody {
            var earliestAnchor: String.Index?
            for anchor in ["\n## Action Items\n", "\n## Bookmarked Moments\n", "\n## Transcript\n"] {
                if let anchorRange = updated.range(of: anchor) {
                    if let current = earliestAnchor {
                        if anchorRange.lowerBound < current {
                            earliestAnchor = anchorRange.lowerBound
                        }
                    } else {
                        earliestAnchor = anchorRange.lowerBound
                    }
                }
            }
            if let insertAt = earliestAnchor {
                updated.insert(contentsOf: formattedSection, at: insertAt)
                let postEnhancedStart = updated.index(insertAt, offsetBy: formattedSection.count)
                reconcileStandalonePostEnhancedSections(
                    in: &updated,
                    from: postEnhancedStart,
                    enhancedNotesBody: normalizedEnhancedBody,
                    standaloneActionItems: standaloneActionItems,
                    standaloneBookmarks: standaloneBookmarks
                )
                return updated
            }
        } else if let transcriptRange = updated.range(of: "\n## Transcript\n") {
            updated.insert(contentsOf: formattedSection, at: transcriptRange.lowerBound)
            return updated
        }

        if !updated.hasSuffix("\n") {
            updated += "\n"
        }
        let insertAt = updated.endIndex
        updated += formattedSection
        if let normalizedEnhancedBody {
            let postEnhancedStart = updated.index(insertAt, offsetBy: formattedSection.count)
            reconcileStandalonePostEnhancedSections(
                in: &updated,
                from: postEnhancedStart,
                enhancedNotesBody: normalizedEnhancedBody,
                standaloneActionItems: standaloneActionItems,
                standaloneBookmarks: standaloneBookmarks
            )
        }
        return updated
    }

    private nonisolated static func reconcileStandalonePostEnhancedSections(
        in markdown: inout String,
        from searchStart: String.Index,
        enhancedNotesBody: String,
        standaloneActionItems: [MeetingActionItem]?,
        standaloneBookmarks: [MeetingBookmark]?
    ) {
        let searchUTF8Offset = markdown.utf8.distance(from: markdown.startIndex, to: searchStart)
        let shouldStripActionItems = MeetingMarkdownExporter.containsChecklistItems(enhancedNotesBody)
            || standaloneActionItems?.isEmpty == true
        let shouldStripBookmarks = MeetingMarkdownExporter.containsBookmarkedMomentsHeading(enhancedNotesBody)
            || standaloneBookmarks?.isEmpty == true

        if shouldStripActionItems {
            removeStandaloneSection(
                heading: "Action Items",
                in: &markdown,
                fromUTF8Offset: searchUTF8Offset
            )
        } else if let standaloneActionItems, !standaloneActionItems.isEmpty {
            let body = MeetingMarkdownExporter.formattedActionItemsBody(standaloneActionItems)
            upsertStandaloneSection(
                heading: "Action Items",
                body: body,
                insertAtFront: true,
                in: &markdown,
                fromUTF8Offset: searchUTF8Offset
            )
        }

        if shouldStripBookmarks {
            removeStandaloneSection(
                heading: "Bookmarked Moments",
                in: &markdown,
                fromUTF8Offset: searchUTF8Offset
            )
        } else if let standaloneBookmarks, !standaloneBookmarks.isEmpty {
            let body = MeetingMarkdownExporter.formattedBookmarksBody(standaloneBookmarks)
            upsertStandaloneSection(
                heading: "Bookmarked Moments",
                body: body,
                insertAtFront: false,
                in: &markdown,
                fromUTF8Offset: searchUTF8Offset
            )
        }
    }

    private nonisolated static func standaloneSectionRange(
        heading: String,
        in markdown: String,
        searchStart: String.Index,
        regionEnd: String.Index
    ) -> Range<String.Index>? {
        guard searchStart < regionEnd else { return nil }
        // Include a single terminating newline at regionEnd so an empty heading directly
        // preceding `## Transcript` is still matched while stopping its body search at `\n`.
        let headingSearchEnd = (regionEnd < markdown.endIndex && markdown[regionEnd] == "\n")
            ? markdown.index(after: regionEnd)
            : regionEnd
        let newlineMarker = "\n## \(heading)\n"
        if let match = markdown.range(of: newlineMarker, range: searchStart..<headingSearchEnd) {
            let boundSearchStart = markdown.index(before: match.upperBound)
            let sectionEnd = nextTopLevelSectionBound(in: markdown, after: boundSearchStart)
            return match.lowerBound..<sectionEnd
        }
        let bareMarker = "## \(heading)\n"
        if markdown[searchStart..<headingSearchEnd].hasPrefix(bareMarker) {
            let contentStart = markdown.index(searchStart, offsetBy: bareMarker.count)
            let boundSearchStart = markdown.index(before: contentStart)
            let sectionEnd = nextTopLevelSectionBound(in: markdown, after: boundSearchStart)
            return searchStart..<sectionEnd
        }
        return nil
    }

    private nonisolated static func upsertStandaloneSection(
        heading: String,
        body: String,
        insertAtFront: Bool,
        in markdown: inout String,
        fromUTF8Offset searchUTF8Offset: Int
    ) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let searchStart = markdown.utf8.index(
            markdown.startIndex,
            offsetBy: min(searchUTF8Offset, markdown.utf8.count)
        )
        let formatted = "\n## \(heading)\n\n\(trimmed)\n"
        let regionEnd = nextTopLevelSectionBound(
            in: markdown,
            after: searchStart,
            markers: legacyEnhancedNotesBoundaryMarkers
        )
        if let sectionRange = standaloneSectionRange(
            heading: heading,
            in: markdown,
            searchStart: searchStart,
            regionEnd: regionEnd
        ) {
            markdown.replaceSubrange(sectionRange, with: formatted)
        } else {
            let insertAt = insertAtFront ? searchStart : regionEnd
            markdown.insert(contentsOf: formatted, at: insertAt)
        }
    }

    private nonisolated static func removeStandaloneSection(
        heading: String,
        in markdown: inout String,
        fromUTF8Offset searchUTF8Offset: Int
    ) {
        let searchStart = markdown.utf8.index(
            markdown.startIndex,
            offsetBy: min(searchUTF8Offset, markdown.utf8.count)
        )
        let regionEnd = nextTopLevelSectionBound(
            in: markdown,
            after: searchStart,
            markers: legacyEnhancedNotesBoundaryMarkers
        )
        guard let sectionRange = standaloneSectionRange(
            heading: heading,
            in: markdown,
            searchStart: searchStart,
            regionEnd: regionEnd
        ) else {
            return
        }
        markdown.removeSubrange(sectionRange)
    }

    nonisolated static func patchedMeetingArchiveContent(
        _ content: String,
        effectiveTitle: String,
        headingTitle: String,
        userNotes: String,
        postMeetingNotes: String,
        oldSpeakerAliases: MeetingSpeakerAliasMap,
        newSpeakerAliases: MeetingSpeakerAliasMap
    ) -> String {
        var result = content
        result = patchMarkdownTopLevelSection(result, heading: "Notes", body: userNotes)
        result = patchMarkdownTopLevelSection(result, heading: "Post-Meeting Notes", body: postMeetingNotes)
        if oldSpeakerAliases != newSpeakerAliases {
            result = patchMarkdownTranscriptSpeakers(result, old: oldSpeakerAliases, new: newSpeakerAliases)
        }
        result = patchMarkdownTitle(result, effectiveTitle: effectiveTitle, headingTitle: headingTitle)
        return result
    }

    private nonisolated static func patchMarkdownTopLevelSection(
        _ content: String,
        heading: String,
        body: String
    ) -> String {
        var result = content
        let marker = "\n## \(heading)\n"
        if let range = result.range(of: marker) {
            let end = nextTopLevelSectionBound(in: result, after: range.upperBound)
            result.removeSubrange(range.lowerBound..<end)
            if !result.hasSuffix("\n") { result += "\n" }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if !result.hasSuffix("\n") { result += "\n" }
            result += "\n## \(heading)\n\n\(trimmed)\n"
        }
        return result
    }

    private nonisolated static func patchMarkdownTranscriptSpeakers(
        _ content: String,
        old: MeetingSpeakerAliasMap,
        new: MeetingSpeakerAliasMap
    ) -> String {
        var inTranscript = false
        let lines = content.components(separatedBy: "\n").map { line -> String in
            if line.hasPrefix("## Transcript") { inTranscript = true; return line }
            if inTranscript && line.hasPrefix("## ") { inTranscript = false }
            if inTranscript, let header = MeetingTranscriptSupport.parseHeaderLine(line, speakerAliases: old) {
                return MeetingTranscriptSupport.headerLine(
                    speakerKey: header.speakerKey,
                    timestamp: header.timestamp,
                    speakerAliases: new
                )
            }
            return line
        }
        return lines.joined(separator: "\n")
    }

    private nonisolated static func patchMarkdownTitle(
        _ content: String,
        effectiveTitle: String,
        headingTitle: String
    ) -> String {
        var lines = content.components(separatedBy: "\n")
        if lines.first == "---", let closing = lines[1...].firstIndex(of: "---") {
            let titleLine = "title: \(MeetingMarkdownExporter.yamlScalar(effectiveTitle))"
            if let idx = lines[1..<closing].firstIndex(where: { $0.hasPrefix("title:") }) {
                lines[idx] = titleLine
            }
        }
        if let hIdx = lines.firstIndex(where: { $0.hasPrefix("# ") }) {
            lines[hIdx] = "# \(headingTitle)"
        }
        return lines.joined(separator: "\n")
    }
}

extension Notification.Name {
    static let meetingRefinementDidSave = Notification.Name("Resonant.meetingRefinementDidSave")
}

private extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
