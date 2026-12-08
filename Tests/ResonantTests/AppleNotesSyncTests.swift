import Defaults
import Foundation
import XCTest
@testable import Resonant

final class AppleNotesFormatterTests: XCTestCase {

    private func sampleSnapshot(
        id: UUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
        title: String = "Weekly Product Sync <Q4 & Beyond>",
        summary: String? = "Agreed to ship Apple Notes backup before release.",
        enhancedNotes: String? = "## Decisions\n- Ship **Apple Notes** backup\n- Keep *dark mode* readable\n\n## Links\nSee [Spec](https://example.com/spec) and `syncAllMeetings()`.",
        userNotes: String? = "Ask Sara about folder naming.",
        postMeetingNotes: String? = "Follow up Friday.",
        transcript: String? = "**You** (0:05) <!-- speaker:you -->\nLet's back up every meeting to Apple Notes.\n\n**Sara** (0:18) <!-- speaker:them -->\nMake sure we never duplicate notes."
    ) -> MeetingAppleNotesSnapshot {
        MeetingAppleNotesSnapshot(
            id: id,
            title: title,
            startedAt: Date(timeIntervalSince1970: 1_764_500_000),
            endedAt: Date(timeIntervalSince1970: 1_764_501_800),
            durationSeconds: 1800,
            wordCount: 1240,
            detectedApp: "Zoom",
            folderName: "Product & Eng",
            organizerName: "Sara",
            attendeeNames: ["Sara", "Nik"],
            conferencingURL: "https://zoom.us/j/123456789",
            summary: summary,
            enhancedNotes: enhancedNotes,
            userNotes: userNotes,
            postMeetingNotes: postMeetingNotes,
            actionItems: [
                MeetingActionItem(text: "Ship Apple Notes sync", owner: "You", dueDate: "Friday", isCompleted: false),
                MeetingActionItem(text: "Verify entitlements", owner: "Nik", dueDate: nil, isCompleted: true),
            ],
            bookmarks: [
                MeetingBookmark(timestampSeconds: 95, label: "Backup decision")
            ],
            transcript: transcript
        )
    }

    func testFormattedHTMLStartsWithEscapedH1AndHasNoDarkModeBreakingColors() {
        let options = MeetingAppleNotesFormatter.Options(
            folderName: "Resonant Meetings",
            accountName: "iCloud",
            includeTranscript: true,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let formatted = MeetingAppleNotesFormatter.format(sampleSnapshot(), options: options)

        XCTAssertTrue(
            formatted.htmlBody.hasPrefix("<h1>Weekly Product Sync &lt;Q4 &amp; Beyond&gt;</h1>"),
            "First element must be <h1> so Apple Notes derives the note title cleanly without duplication"
        )
        XCTAssertFalse(formatted.htmlBody.contains("#1d1d1f"), "Must not hardcode dark text colors")
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Summary</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("<h3>Decisions</h3>"))
        XCTAssertTrue(formatted.htmlBody.contains("<b>Apple Notes</b>"))
        XCTAssertTrue(formatted.htmlBody.contains("<i>dark mode</i>"))
        XCTAssertTrue(formatted.htmlBody.contains("<code>syncAllMeetings()</code>"))
        XCTAssertTrue(formatted.htmlBody.contains("<a href=\"https://example.com/spec\">Spec</a>"))
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Action Items</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("&#9744; Ship Apple Notes sync"))
        XCTAssertTrue(formatted.htmlBody.contains("&#9745; Verify entitlements"))
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Your Notes</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("Ask Sara about folder naming."))
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Follow-Up Notes</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Key Moments</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("[1:35]"))
        XCTAssertTrue(formatted.htmlBody.contains("<h2>Transcript</h2>"))
        XCTAssertTrue(formatted.htmlBody.contains("<b>You</b>"))
        XCTAssertTrue(formatted.htmlBody.contains("<b>Sara</b>"))
        XCTAssertTrue(formatted.htmlBody.contains("Resonant ID: 11111111-2222-3333-4444-555555555555"))
    }

    func testIncludeTranscriptFalseOmitsTranscriptAndChangesContentHash() {
        let snapshot = sampleSnapshot()
        let withTranscript = MeetingAppleNotesFormatter.format(
            snapshot,
            options: MeetingAppleNotesFormatter.Options(includeTranscript: true)
        )
        let withoutTranscript = MeetingAppleNotesFormatter.format(
            snapshot,
            options: MeetingAppleNotesFormatter.Options(includeTranscript: false)
        )

        XCTAssertTrue(withTranscript.htmlBody.contains("<h2>Transcript</h2>"))
        XCTAssertFalse(withoutTranscript.htmlBody.contains("<h2>Transcript</h2>"))
        XCTAssertNotEqual(withTranscript.contentHash, withoutTranscript.contentHash)
    }

    func testFolderNameSanitizationBlocksEmptyAndRecentlyDeleted() {
        XCTAssertEqual(
            MeetingAppleNotesFormatter.Options.sanitizedFolderName("   \n  "),
            SettingsManager.defaultAppleNotesFolderName
        )
        XCTAssertEqual(
            MeetingAppleNotesFormatter.Options.sanitizedFolderName("Recently Deleted"),
            SettingsManager.defaultAppleNotesFolderName
        )
        XCTAssertEqual(
            MeetingAppleNotesFormatter.Options.sanitizedFolderName("Work\nMeetings"),
            "Work Meetings"
        )
    }

    func testMarkdownBlocksUnsafeJavascriptLinks() {
        let snapshot = sampleSnapshot(
            enhancedNotes: "Click [bad](javascript:alert(1)) or [ok](https://onresonant.com)."
        )
        let formatted = MeetingAppleNotesFormatter.format(snapshot)
        XCTAssertFalse(formatted.htmlBody.contains("href=\"javascript:"))
        XCTAssertTrue(formatted.htmlBody.contains("<a href=\"https://onresonant.com\">ok</a>"))
    }

    func testAppleScriptGenerationKeepsFileReadOutsideTellBlockAndNeverActivatesOnSync() {
        let script = LiveAppleNotesAutomationClient.upsertNoteScript(
            bodyFilePath: "/tmp/note \"quoted\".html",
            folderName: "Resonant \"Meetings\"",
            accountName: "iCloud",
            existingNoteID: "x-coredata://note/1",
            markerToken: "Resonant ID: ABC"
        )

        let readIndex = script.range(of: "read (POSIX file")?.lowerBound
        let tellIndex = script.range(of: "tell application id \"com.apple.Notes\"")?.lowerBound
        XCTAssertNotNil(readIndex)
        XCTAssertNotNil(tellIndex)
        if let readIndex, let tellIndex {
            XCTAssertLessThan(readIndex, tellIndex, "StandardAdditions read must appear outside tell application block")
        }
        XCTAssertFalse(script.contains("\nactivate\n"), "Background sync script must not activate Notes")
        XCTAssertFalse(script.contains("name:noteTitle"), "Must only pass {body:noteBody} to avoid duplicate titles")
        XCTAssertTrue(script.contains("Resonant \\\"Meetings\\\""))
    }

    func testParseUpsertOutputParsesActionsAndRejectsMalformedOutput() throws {
        let created = try LiveAppleNotesAutomationClient.parseUpsertOutput("created\tx-coredata://1/ICNote/p10\n")
        XCTAssertEqual(created.action, .created)
        XCTAssertEqual(created.noteID, "x-coredata://1/ICNote/p10")

        let updated = try LiveAppleNotesAutomationClient.parseUpsertOutput("updated\tx-coredata://1/ICNote/p10")
        XCTAssertEqual(updated.action, .updated)

        let relinked = try LiveAppleNotesAutomationClient.parseUpsertOutput("relinked\tx-coredata://1/ICNote/p99")
        XCTAssertEqual(relinked.action, .relinked)
        XCTAssertEqual(relinked.noteID, "x-coredata://1/ICNote/p99")

        XCTAssertThrowsError(try LiveAppleNotesAutomationClient.parseUpsertOutput("invalid"))
    }
}

final class AppleNotesSyncStoreTests: XCTestCase {

    func testStorePersistsUpsertsAndResetsCleanly() async {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-notes-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_764_500_000)
        let store = AppleNotesSyncStore(fileURL: tempURL)
        let record = AppleNotesSyncStore.Record(
            meetingID: id,
            appleNoteID: "x-coredata://1/ICNote/p42",
            folderName: "Resonant Meetings",
            accountName: "iCloud",
            contentHash: "abcdef1234",
            syncedAt: now
        )

        await store.upsert(record)
        await store.setLastFullSyncAt(now)

        let reloaded = AppleNotesSyncStore(fileURL: tempURL)
        let snapshot = await reloaded.snapshot()
        XCTAssertEqual(snapshot.records[id], record)
        XCTAssertEqual(snapshot.lastFullSyncAt, now)

        await reloaded.reset()
        let cleared = AppleNotesSyncStore(fileURL: tempURL)
        let clearedSnapshot = await cleared.snapshot()
        XCTAssertTrue(clearedSnapshot.records.isEmpty)
        XCTAssertNil(clearedSnapshot.lastFullSyncAt)
    }
}

@MainActor
final class AppleNotesSyncManagerTests: XCTestCase {

    private final class MockAppleNotesTransport: AppleNotesTransport, @unchecked Sendable {
        struct UpsertCall: Equatable {
            let meetingID: UUID
            let folderName: String
            let accountName: String?
            let existingNoteID: String?
            let htmlBody: String
        }

        private let lock = NSLock()
        var permission: AppleNotesPermissionStatus = .authorized
        var accounts: [String] = ["iCloud", "On My Mac"]
        var nextError: Error?
        var openNoteErrorsRemaining: [Error] = []
        var forceRelinkOnMissingID = false
        private(set) var upsertCalls: [UpsertCall] = []
        private(set) var openNoteCalls: [(noteID: String?, meetingID: UUID)] = []
        private(set) var openFolderCalls: [String] = []
        private(set) var syncPermissionChecks = 0
        private(set) var asyncPermissionChecks = 0
        private var counter = 0

        func checkPermission() -> AppleNotesPermissionStatus {
            lock.withLock {
                syncPermissionChecks += 1
                return permission
            }
        }

        func checkPermissionAsync() async -> AppleNotesPermissionStatus {
            lock.withLock {
                asyncPermissionChecks += 1
                return permission
            }
        }

        func listAccounts() async throws -> [String] {
            try lock.withLock {
                if let error = nextError { throw error }
                return accounts
            }
        }

        func upsertNote(
            meetingID: UUID,
            folderName: String,
            accountName: String?,
            existingNoteID: String?,
            htmlBody: String
        ) async throws -> AppleNotesUpsertResult {
            try lock.withLock {
                if let error = nextError { throw error }
                upsertCalls.append(UpsertCall(
                    meetingID: meetingID,
                    folderName: folderName,
                    accountName: accountName,
                    existingNoteID: existingNoteID,
                    htmlBody: htmlBody
                ))
                if let existingNoteID, !existingNoteID.isEmpty {
                    return AppleNotesUpsertResult(noteID: existingNoteID, action: .updated)
                }
                if forceRelinkOnMissingID {
                    return AppleNotesUpsertResult(noteID: "x-coredata://relinked/\(meetingID.uuidString)", action: .relinked)
                }
                counter += 1
                return AppleNotesUpsertResult(noteID: "x-coredata://note/\(counter)", action: .created)
            }
        }

        func openNote(noteID: String?, meetingID: UUID, folderName: String, accountName: String?) async throws {
            try lock.withLock {
                openNoteCalls.append((noteID: noteID, meetingID: meetingID))
                if !openNoteErrorsRemaining.isEmpty {
                    throw openNoteErrorsRemaining.removeFirst()
                }
                if let error = nextError { throw error }
            }
        }

        func openFolder(folderName: String, accountName: String?) async throws {
            try lock.withLock {
                if let error = nextError { throw error }
                openFolderCalls.append(folderName)
            }
        }
    }

    private func withRestoredAppleNotesSettings(_ body: (SettingsManager) async throws -> Void) async rethrows {
        let settings = SettingsManager.shared
        let prevEnabled = settings.appleNotesSyncEnabled
        let prevFolder = settings.appleNotesFolderName
        let prevAccount = settings.appleNotesAccountName
        let prevTranscript = settings.appleNotesIncludeTranscript
        defer {
            settings.appleNotesSyncEnabled = prevEnabled
            settings.appleNotesFolderName = prevFolder
            settings.appleNotesAccountName = prevAccount
            settings.appleNotesIncludeTranscript = prevTranscript
        }
        settings.appleNotesSyncEnabled = true
        settings.appleNotesFolderName = "Resonant Meetings"
        settings.appleNotesAccountName = ""
        settings.appleNotesIncludeTranscript = true
        try await body(settings)
    }

    func testSettingsKeysAreRegisteredAndPersisted() {
        let settings = SettingsManager.shared
        let prevEnabled = settings.appleNotesSyncEnabled
        let prevFolder = settings.appleNotesFolderName
        let prevAccount = settings.appleNotesAccountName
        let prevTranscript = settings.appleNotesIncludeTranscript
        defer {
            settings.appleNotesSyncEnabled = prevEnabled
            settings.appleNotesFolderName = prevFolder
            settings.appleNotesAccountName = prevAccount
            settings.appleNotesIncludeTranscript = prevTranscript
        }

        XCTAssertFalse(Defaults.Keys.appleNotesSyncEnabled.defaultValue)
        XCTAssertEqual(Defaults.Keys.appleNotesFolderName.defaultValue, "Resonant Meetings")
        XCTAssertTrue(Defaults.Keys.appleNotesIncludeTranscript.defaultValue)

        for key in ["appleNotesSyncEnabled", "appleNotesFolderName", "appleNotesAccountName", "appleNotesIncludeTranscript"] {
            XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains(key), "Missing \(key) in defaultsBackedKeys")
            XCTAssertTrue(AppDefaults.managedKeys.contains(key), "Missing \(key) in AppDefaults.managedKeys")
        }

        settings.appleNotesFolderName = "   "
        XCTAssertEqual(settings.resolvedAppleNotesFolderName, "Resonant Meetings")
    }

    func testFullSyncCreatesOnceSkipsUnchangedAndUpdatesInPlaceOnEdit() async {
        await withRestoredAppleNotesSettings { settings in
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("apple-notes-mgr-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let id1 = UUID()
            let id2 = UUID()
            final class SnapshotBox {
                var items: [MeetingAppleNotesSnapshot]
                init(_ items: [MeetingAppleNotesSnapshot]) { self.items = items }
            }
            let box = SnapshotBox([
                MeetingAppleNotesSnapshot(
                    id: id1,
                    title: "Design Review",
                    startedAt: Date(timeIntervalSince1970: 1_764_500_000),
                    summary: "Initial summary",
                    transcript: "**You** (0:01)\nHello world"
                ),
                MeetingAppleNotesSnapshot(
                    id: id2,
                    title: "1:1 with Nik",
                    startedAt: Date(timeIntervalSince1970: 1_764_510_000),
                    userNotes: "Check launch readiness"
                ),
            ])

            let store = AppleNotesSyncStore(fileURL: tempURL)
            let transport = MockAppleNotesTransport()
            let manager = AppleNotesSyncManager(
                settingsManager: settings,
                store: store,
                transport: transport,
                loadAllSnapshots: { _ in box.items },
                loadSingleSnapshot: { id, _ in box.items.first { $0.id == id } }
            )

            // 1. Initial sync creates both notes.
            let first = await manager.syncAllMeetings()
            XCTAssertEqual(first.created, 2)
            XCTAssertEqual(first.updated, 0)
            XCTAssertEqual(first.skipped, 0)
            XCTAssertEqual(first.failed, 0)
            XCTAssertEqual(transport.upsertCalls.count, 2)
            XCTAssertEqual(manager.syncedMeetingCount, 2)
            XCTAssertEqual(manager.totalEligibleMeetingCount, 2)
            XCTAssertTrue(manager.isMeetingSynced(id1))
            XCTAssertTrue(manager.isMeetingSynced(id2))

            // 2. Immediate second sync skips everything with zero AppleScript calls.
            let second = await manager.syncAllMeetings()
            XCTAssertEqual(second.created, 0)
            XCTAssertEqual(second.updated, 0)
            XCTAssertEqual(second.skipped, 2)
            XCTAssertEqual(transport.upsertCalls.count, 2)

            // 3. Editing one meeting updates ONLY that note in place with its existingNoteID.
            box.items[0] = MeetingAppleNotesSnapshot(
                id: id1,
                title: "Design Review (Updated)",
                startedAt: Date(timeIntervalSince1970: 1_764_500_000),
                summary: "Updated summary after AI enhancement",
                transcript: "**You** (0:01)\nHello world"
            )
            let third = await manager.syncAllMeetings()
            XCTAssertEqual(third.created, 0)
            XCTAssertEqual(third.updated, 1)
            XCTAssertEqual(third.skipped, 1)
            XCTAssertEqual(transport.upsertCalls.count, 3)
            XCTAssertEqual(transport.upsertCalls.last?.meetingID, id1)
            XCTAssertEqual(transport.upsertCalls.last?.existingNoteID, "x-coredata://note/1")

            // 4. Toggling includeTranscript invalidates hashes and updates notes cleanly.
            settings.appleNotesIncludeTranscript = false
            let fourth = await manager.syncAllMeetings()
            XCTAssertEqual(fourth.updated, 1, "Only meeting with transcript changes HTML when includeTranscript flips")
            XCTAssertEqual(fourth.skipped, 1)
        }
    }

    func testPermissionDeniedAbortsBatchImmediatelyAndSetsStatus() async {
        await withRestoredAppleNotesSettings { settings in
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("apple-notes-perm-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let meetings = [
                MeetingAppleNotesSnapshot(id: UUID(), title: "Call 1", startedAt: Date()),
                MeetingAppleNotesSnapshot(id: UUID(), title: "Call 2", startedAt: Date()),
                MeetingAppleNotesSnapshot(id: UUID(), title: "Call 3", startedAt: Date()),
            ]
            let store = AppleNotesSyncStore(fileURL: tempURL)
            let transport = MockAppleNotesTransport()
            transport.nextError = AppleNotesError.permissionDenied

            let manager = AppleNotesSyncManager(
                settingsManager: settings,
                store: store,
                transport: transport,
                loadAllSnapshots: { _ in meetings },
                loadSingleSnapshot: { id, _ in meetings.first { $0.id == id } }
            )

            let report = await manager.syncAllMeetings()
            XCTAssertTrue(report.permissionDenied)
            XCTAssertEqual(report.failed, 1, "Should stop batch immediately on -1743 permission denied")
            XCTAssertEqual(manager.permissionStatus, .denied)
            XCTAssertNotNil(manager.lastError)
        }
    }

    func testOpenNoteRecreatesDeletedNoteAndOpensIt() async throws {
        try await withRestoredAppleNotesSettings { settings in
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("apple-notes-open-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let id = UUID()
            let meeting = MeetingAppleNotesSnapshot(
                id: id,
                title: "Customer Kickoff",
                startedAt: Date(timeIntervalSince1970: 1_764_500_000),
                summary: "Kickoff notes"
            )
            let store = AppleNotesSyncStore(fileURL: tempURL)
            let transport = MockAppleNotesTransport()
            let manager = AppleNotesSyncManager(
                settingsManager: settings,
                store: store,
                transport: transport,
                loadAllSnapshots: { _ in [meeting] },
                loadSingleSnapshot: { targetID, _ in targetID == id ? meeting : nil }
            )

            // Sync once so it's in the store.
            _ = await manager.syncMeeting(id: id)
            XCTAssertEqual(transport.upsertCalls.count, 1)

            // Simulate user having deleted the note in Apple Notes before clicking Open.
            transport.openNoteErrorsRemaining = [AppleNotesError.noteNotFound]
            try await manager.openMeetingInAppleNotes(id: id)

            XCTAssertEqual(transport.upsertCalls.count, 2, "Should recreate missing note before reopening")
            XCTAssertEqual(transport.openNoteCalls.count, 2)
        }
    }

    func testRelinkRecoversExistingNoteWithoutDuplicationAfterWorkspaceClear() async {
        await withRestoredAppleNotesSettings { settings in
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("apple-notes-relink-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let id = UUID()
            let meeting = MeetingAppleNotesSnapshot(
                id: id,
                title: "Board Sync",
                startedAt: Date(timeIntervalSince1970: 1_764_500_000),
                summary: "Board notes"
            )
            let store = AppleNotesSyncStore(fileURL: tempURL)
            let transport = MockAppleNotesTransport()
            transport.forceRelinkOnMissingID = true

            let manager = AppleNotesSyncManager(
                settingsManager: settings,
                store: store,
                transport: transport,
                loadAllSnapshots: { _ in [meeting] },
                loadSingleSnapshot: { targetID, _ in targetID == id ? meeting : nil }
            )

            let report = await manager.syncAllMeetings()
            XCTAssertEqual(report.relinked, 1)
            XCTAssertEqual(report.created, 0)
            let saved = await store.record(for: id)
            XCTAssertEqual(saved?.appleNoteID, "x-coredata://relinked/\(id.uuidString)")
        }
    }

    func testRefreshAndSyncUseAsyncPermissionCheckOffMainActor() async {
        await withRestoredAppleNotesSettings { settings in
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("apple-notes-async-perm-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let store = AppleNotesSyncStore(fileURL: tempURL)
            let transport = MockAppleNotesTransport()
            transport.permission = .authorized
            let manager = AppleNotesSyncManager(
                settingsManager: settings,
                store: store,
                transport: transport,
                loadAllSnapshots: { _ in [] },
                loadSingleSnapshot: { _, _ in nil }
            )

            await manager.refreshStatus(queryAccountsIfAuthorized: true)
            _ = await manager.syncAllMeetings()

            XCTAssertEqual(transport.syncPermissionChecks, 0)
            XCTAssertEqual(transport.asyncPermissionChecks, 3)

            let liveStatus = await LiveAppleNotesAutomationClient().checkPermissionAsync()
            let validStatuses: [AppleNotesPermissionStatus] = [.authorized, .notDetermined, .denied, .notesNotRunning]
            XCTAssertTrue(validStatuses.contains(liveStatus))
        }
    }
}
