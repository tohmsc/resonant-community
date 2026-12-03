import Darwin
import XCTest
@testable import Resonant

/// Workspace sync re-reads only ambient history files that changed for a
/// reason other than the app's own appends. Before, every snapshot made it
/// decode the whole ambient history again.
@MainActor
final class WorkspaceAmbientIncrementalSyncTests: XCTestCase {
    private var rootURL: URL!

    override func setUp() {
        super.setUp()
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceAmbientIncrementalSyncTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: ambientDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: rootURL)
        rootURL = nil
        super.tearDown()
    }

    private var ambientDirectory: URL {
        rootURL.appendingPathComponent("stream/ambient", isDirectory: true)
    }

    private var settingsURL: URL { rootURL.appendingPathComponent("settings.json") }
    private func ambientFile(_ day: String) -> URL { ambientDirectory.appendingPathComponent("\(day).jsonl") }
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func plan(
        current: [URL: Date],
        tracked: [URL: Date],
        force: Bool = false,
        ownWrites: [URL: Date] = [:]
    ) -> WorkspaceSyncEngine.MirrorChangePlan {
        WorkspaceSyncEngine.mirrorChangePlan(
            currentDates: current,
            trackedDates: tracked,
            force: force,
            isOwnAmbientWrite: { url, date in ownWrites[url] == date }
        )
    }

    // MARK: - Change plan

    func testOwnAppendTriggersNoWork() {
        let today = ambientFile("2026-10-28")
        let result = plan(
            current: [settingsURL: date(1), today: date(20)],
            tracked: [settingsURL: date(1), today: date(10)],
            ownWrites: [today: date(20)]
        )
        XCTAssertFalse(result.hasWork)
    }

    func testExternalAmbientChangeReadsOnlyThatFile() {
        let today = ambientFile("2026-10-28")
        let yesterday = ambientFile("2026-10-27")
        let result = plan(
            current: [settingsURL: date(1), yesterday: date(5), today: date(20)],
            tracked: [settingsURL: date(1), yesterday: date(5), today: date(10)]
        )
        XCTAssertEqual(result, .init(needsWorkspaceImport: false, ambientFiles: [today]))
    }

    func testSettingsChangeImportsWorkspaceWithoutAmbientReads() {
        let today = ambientFile("2026-10-28")
        let result = plan(
            current: [settingsURL: date(2), today: date(10)],
            tracked: [settingsURL: date(1), today: date(10)]
        )
        XCTAssertEqual(result, .init(needsWorkspaceImport: true, ambientFiles: []))
    }

    func testLaunchReadsEveryAmbientFileOnce() {
        let today = ambientFile("2026-10-28")
        let yesterday = ambientFile("2026-10-27")
        let result = plan(current: [settingsURL: date(1), yesterday: date(5), today: date(10)], tracked: [:], force: true)
        XCTAssertEqual(result, .init(needsWorkspaceImport: true, ambientFiles: [yesterday, today]))
    }

    func testWakeImportsWorkspaceButRereadsNoUnchangedAmbientFile() {
        let today = ambientFile("2026-10-28")
        let dates = [settingsURL: date(1), today: date(10)]
        let result = plan(current: dates, tracked: dates, force: true)
        XCTAssertEqual(result, .init(needsWorkspaceImport: true, ambientFiles: []))
    }

    func testPurgedAmbientFileIsNotWorkButMissingSettingsIs() {
        let old = ambientFile("2026-07-01")
        XCTAssertFalse(plan(current: [settingsURL: date(1)], tracked: [settingsURL: date(1), old: date(5)]).hasWork)
        XCTAssertTrue(plan(current: [:], tracked: [settingsURL: date(1)]).needsWorkspaceImport)
    }

    func testOnlyJSONLInsideTheAmbientFolderIsAmbientHistory() {
        XCTAssertTrue(WorkspaceSyncEngine.isAmbientHistoryFile(ambientFile("2026-10-28")))
        XCTAssertFalse(WorkspaceSyncEngine.isAmbientHistoryFile(ambientDirectory.appendingPathComponent("current.json")))
        XCTAssertFalse(WorkspaceSyncEngine.isAmbientHistoryFile(rootURL.appendingPathComponent("stream/events/2026-10-28.jsonl")))
        XCTAssertFalse(WorkspaceSyncEngine.isAmbientHistoryFile(settingsURL))
    }

    // MARK: - Files

    func testTrackedFilesSkipCurrentSnapshotAndTheFolderItself() throws {
        try Data("{}".utf8).write(to: settingsURL)
        try Data("{}".utf8).write(to: ambientDirectory.appendingPathComponent("current.json"))
        try Data("{}\n".utf8).write(to: ambientFile("2026-10-28"))

        let tracked = Set(WorkspaceSyncEngine.workspaceFilesOffMain(directories: [rootURL]).map(\.lastPathComponent))

        XCTAssertTrue(tracked.contains("settings.json"))
        XCTAssertTrue(tracked.contains("2026-10-28.jsonl"))
        XCTAssertFalse(tracked.contains("current.json"))
        XCTAssertFalse(tracked.contains("ambient"))
    }

    func testLoadsOnlyTheRequestedAmbientFiles() throws {
        try line(id: "yesterday", timestamp: "2026-10-27T10:00:00.000Z").write(to: ambientFile("2026-10-27"))
        try line(id: "today", timestamp: "2026-10-28T10:00:00.000Z").write(to: ambientFile("2026-10-28"))

        let events = WorkspaceSyncEngine.loadAmbientHistoryOffMain(files: [ambientFile("2026-10-28")])

        XCTAssertEqual(events.map(\.id), ["today"])
    }

    private func line(id: String, timestamp: String) -> Data {
        Data(#"{"id":"\#(id)","timestamp":"\#(timestamp)","appName":"Notes","bundleId":"com.apple.Notes"}"#.utf8 + [0x0A])
    }

    // MARK: - Own writes

    func testLedgerRecognizesOwnWriteUntilSomeoneElseWrites() throws {
        let ledger = AmbientStreamWriteLedger()
        let file = ambientFile("2026-10-28")
        try Data("a\n".utf8).write(to: file)
        ledger.recordWrite(to: file)
        let ownDate = try XCTUnwrap(FileModificationDate.read(file))

        XCTAssertTrue(ledger.isOwnWrite(file, modificationDate: ownDate))
        // Same file under a differently cased path, as sync may build it.
        let upperCased = URL(fileURLWithPath: file.path.replacingOccurrences(of: "stream/ambient", with: "stream/AMBIENT"))
        XCTAssertTrue(ledger.isOwnWrite(upperCased, modificationDate: ownDate))

        let laterDate = ownDate.addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: laterDate], ofItemAtPath: file.path)
        let externalDate = try XCTUnwrap(FileModificationDate.read(file))
        XCTAssertFalse(ledger.isOwnWrite(file, modificationDate: externalDate))
    }

    func testWriterRecordsItsOwnAmbientAppend() async throws {
        let ledger = AmbientStreamWriteLedger()
        let writer = ActivityStreamWriter(fileManager: .default, supportRoot: rootURL, ambientWriteLedger: ledger)
        let timestamp = Date()
        let event = AmbientStreamEvent(
            id: UUID().uuidString, timestamp: "2026-10-28T10:00:00.000Z", appName: "Notes", bundleId: "com.apple.Notes",
            windowTitle: nil, browserURL: nil, codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil,
            visibleTextSnippets: nil, dwellDurationSeconds: nil, clipboardText: nil, browserTabs: nil,
            notificationAppName: nil, notificationBundleId: nil, notificationTitle: nil, notificationBody: nil,
            notificationURL: nil, notificationReceivedAt: nil
        )

        await writer.writeAmbientEvent(event, timestamp: timestamp)

        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        let file = ambientFile(day.string(from: timestamp))
        let modificationDate = try XCTUnwrap(FileModificationDate.read(file))
        XCTAssertTrue(ledger.isOwnWrite(file, modificationDate: modificationDate))
        XCTAssertTrue(WorkspaceSyncEngine.isAmbientHistoryFile(file.standardizedFileURL))
    }

    func testPrecomputedLedgerRecordMatchesStatRead() throws {
        let ledger = AmbientStreamWriteLedger()
        let file = ambientFile("2026-10-29")
        try Data("precomputed\n".utf8).write(to: file)

        var st = stat()
        XCTAssertEqual(stat(file.path, &st), 0)
        let statDate = FileModificationDate.from(
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
        let readDate = try XCTUnwrap(FileModificationDate.read(file))
        XCTAssertEqual(statDate, readDate)

        let precomputedKey = file.standardizedFileURL.path.lowercased()
        ledger.recordWrite(precomputedKey: precomputedKey, modificationDate: statDate)
        XCTAssertTrue(ledger.isOwnWrite(file, modificationDate: readDate))
        let upperCased = URL(fileURLWithPath: file.path.replacingOccurrences(of: "stream/ambient", with: "stream/AMBIENT"))
        XCTAssertTrue(ledger.isOwnWrite(upperCased, modificationDate: readDate))
    }
}
