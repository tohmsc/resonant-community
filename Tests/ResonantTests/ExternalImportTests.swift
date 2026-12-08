import Foundation
import SQLite3
import XCTest
@testable import Resonant

final class WisprFlowReaderTests: XCTestCase {
    private func makeDB(_ rows: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("flow-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE History (transcriptEntityId VARCHAR(36) PRIMARY KEY, asrText TEXT, formattedText TEXT, editedText TEXT,
          timestamp DATETIME, app VARCHAR(255), url VARCHAR(255), duration FLOAT, numWords INTEGER, status VARCHAR(255), isArchived TINYINT(1));
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        for row in rows { XCTAssertEqual(sqlite3_exec(db, "INSERT INTO History VALUES (\(row));", nil, nil, nil), SQLITE_OK) }
        return url
    }

    func testReadsWhatTheUserEndedUpWithAndSkipsEmptyRows() throws {
        let url = try makeDB([
            "'a', 'raw a', 'Formatted a.', 'Edited a.', '2025-08-31 20:24:09.257 +00:00', 'com.tinyspeck.slackmacgap', NULL, 3.5, 2, 'formatted', 0",
            "'b', 'raw b', 'Formatted b.', NULL, '2025-09-01 08:00:00.000 +00:00', 'com.apple.Safari', 'https://x.com', 2, NULL, 'formatted', 0",
            "'c', NULL, NULL, NULL, '2025-09-01 09:00:00.000 +00:00', NULL, NULL, 1, 0, 'empty', 0",
            "'d', 'raw d', 'D.', NULL, '2025-09-01 10:00:00.000 +00:00', NULL, NULL, 1, 1, 'dismissed', 0",
            "'e', 'raw e', 'E.', NULL, '2025-09-01 11:00:00.000 +00:00', NULL, NULL, 1, 1, 'formatted', 1",
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(WisprFlowReader.count(at: url), 5)
        let rows = try WisprFlowReader.read(at: url)
        XCTAssertEqual(rows.map(\.id), ["a", "b"], "empty, dismissed and archived rows are skipped")
        XCTAssertEqual(rows[0].text, "Edited a.", "the user's edit wins")
        XCTAssertEqual(rows[1].text, "Formatted b.")
        XCTAssertEqual(rows[1].words, 2, "word count falls back to counting")
        XCTAssertEqual(rows[0].date, Date(timeIntervalSince1970: 1_756_671_849.257), accuracy: 0.001)
        XCTAssertEqual(rows[1].url, "https://x.com")
    }

    func testMissingDatabaseIsNotInstalled() {
        XCTAssertThrowsError(try WisprFlowReader.read(at: URL(fileURLWithPath: "/nonexistent/flow.sqlite"))) {
            XCTAssertEqual($0 as? ExternalImportError, .notInstalled("Wispr Flow"))
        }
    }

    /// Opt-in check against a real copy of the database (counts only).
    func testRealDatabaseCopyParses() throws {
        guard let path = ProcessInfo.processInfo.environment["WISPR_DB_COPY"] else { throw XCTSkip("set WISPR_DB_COPY") }
        let rows = try WisprFlowReader.read(at: URL(fileURLWithPath: path))
        print("wispr rows parsed: \(rows.count) of \(WisprFlowReader.count(at: URL(fileURLWithPath: path)) ?? -1)")
        XCTAssertGreaterThan(rows.count, 0)
    }
}

private func XCTAssertEqual(_ a: Date, _ b: Date, accuracy: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.timeIntervalSince1970, b.timeIntervalSince1970, accuracy: accuracy, file: file, line: line)
}

final class FirefliesImportTests: XCTestCase {
    func testStableIDsAndTranscriptMarkdown() throws {
        XCTAssertEqual(stableImportUUID("fireflies:abc"), stableImportUUID("fireflies:abc"))
        XCTAssertNotEqual(stableImportUUID("fireflies:abc"), stableImportUUID("fireflies:abd"))

        let json = """
        {"id":"x1","title":"Pricing call","date":1764151200000,"duration":31.5,"organizer_email":"ana@acme.com",
         "meeting_attendees":[{"displayName":"Ana","email":"ana@acme.com"}],
         "sentences":[{"text":"Hi all.","speaker_name":"Ana","start_time":0},{"text":"Let's start.","speaker_name":"Ana","start_time":2},
                      {"text":"Sounds good.","speaker_name":"Ben","start_time":65}],
         "summary":{"overview":"Agreed on pricing.","action_items":"Ana sends the deck"}}
        """
        let t = try JSONDecoder().decode(FirefliesClient.Transcript.self, from: Data(json.utf8))
        let md = FirefliesClient.markdown(for: t, startedAt: Date())
        XCTAssertTrue(md.hasPrefix("# Pricing call\n"))
        XCTAssertTrue(md.contains("## Summary\n\nAgreed on pricing."))
        XCTAssertTrue(md.contains("**Ana** (0:00)\nHi all. Let's start.\n\n**Ben** (1:05)\nSounds good."), md)
        // Resonant's own transcript parser reads it back.
        let transcript = String(md[md.range(of: "## Transcript")!.upperBound...])
        let lines = MeetingTranscriptLine.parseLines(fromMarkdownTranscript: transcript)
        XCTAssertEqual(lines.map(\.speakerLabel), ["Ana", "Ben"])
        XCTAssertEqual(lines.last?.offsetSeconds, 65)
    }

    func testRejectedKeyIsReportedPlainly() async {
        final class Stub: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let r = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("{}".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        let client = FirefliesClient(apiKey: "bad", session: URLSession(configuration: config))
        do { _ = try await client.fetch(limit: 1, skip: 0); XCTFail("should throw") }
        catch { XCTAssertEqual(error as? ExternalImportError, .rejectedKey("Fireflies")) }
    }
}

final class GranolaImportTests: XCTestCase {
    final class Stub: URLProtocol {
        nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
        nonisolated(unsafe) static var requests: [URLRequest] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.requests.append(request)
            let key = request.url!.path + (request.url!.query.map { "?" + $0 } ?? "")
            let (status, body) = Self.routes[key] ?? (404, "{}")
            let r = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func client() -> GranolaClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        var c = GranolaClient(apiKey: "grn_test", session: URLSession(configuration: config))
        c.pause = .zero
        return c
    }

    func testPagesNotesSkipsImportedAndMapsTranscript() async throws {
        Stub.requests = []
        Stub.routes = [
            "/v1/notes?page_size=30": (200, #"{"notes":[{"id":"not_a"},{"id":"not_old"}],"hasMore":true,"cursor":"c2"}"#),
            "/v1/notes?page_size=30&cursor=c2": (200, #"{"notes":[{"id":"not_b"}],"hasMore":false,"cursor":null}"#),
            "/v1/notes/not_a?include=transcript": (200, """
            {"id":"not_a","title":"Pricing call","created_at":"2026-11-20T10:00:00Z",
             "calendar_event":{"event_title":"Pricing","organiser":"ana@acme.com","calendar_event_id":"ev1",
               "scheduled_start_time":"2026-11-20T10:00:00Z","scheduled_end_time":"2026-11-20T10:30:00Z"},
             "attendees":[{"name":"Ana Ruiz","email":"ana@acme.com"}],
             "summary_text":"Agreed on pricing.","summary_markdown":"- Agreed on pricing",
             "private_notes_text":"ask about Q1","private_notes_markdown":"ask about Q1",
             "transcript":[
               {"speaker":{"source":"microphone","attribution":"me"},"text":"Hi Ana.","start_time":"2026-11-20T10:00:05Z","end_time":"2026-11-20T10:00:07Z"},
               {"speaker":{"source":"speaker","diarization_label":"Speaker A","name":"Ana"},"text":"Hello!","start_time":"2026-11-20T10:01:10Z","end_time":"2026-11-20T10:25:05Z"}]}
            """),
            "/v1/notes/not_b?include=transcript": (413, #"{"error":"TRANSCRIPT_TOO_LARGE"}"#),
            "/v1/notes/not_b": (200, #"{"id":"not_b","title":null,"calendar_event":{"event_title":"Standup"},"created_at":"2026-11-21T09:00:00Z"}"#),
        ]
        let result = try await client().fetchAll(skipping: { $0 == "not_old" })
        XCTAssertEqual(result.notes.map(\.id), ["not_a", "not_b"])
        XCTAssertEqual(result.skipped, 1, "already-imported notes aren't fetched again")
        XCTAssertEqual(Stub.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer grn_test")

        let a = GranolaClient.imported(result.notes[0])
        XCTAssertEqual(a.key, "granola:not_a")
        XCTAssertEqual(a.title, "Pricing call")
        XCTAssertEqual(a.summary, "Agreed on pricing.")
        XCTAssertEqual(a.userNotes, "ask about Q1")
        XCTAssertEqual(a.attendeeEmails, ["ana@acme.com"])
        XCTAssertEqual(a.seconds, 25 * 60, accuracy: 1)
        XCTAssertTrue(a.markdown.contains("**You** (0:00)\nHi Ana."), a.markdown)
        XCTAssertTrue(a.markdown.contains("**Ana** (1:05)\nHello!"), a.markdown)
        let transcript = String(a.markdown[a.markdown.range(of: "## Transcript")!.upperBound...])
        XCTAssertEqual(MeetingTranscriptLine.parseLines(fromMarkdownTranscript: transcript).map(\.speakerLabel), ["You", "Ana"])

        let b = GranolaClient.imported(result.notes[1])
        XCTAssertEqual(b.title, "Standup", "falls back to the calendar title")
        XCTAssertTrue(b.markdown.contains("*No transcript.*"))
    }

    func testRejectedKey() async {
        Stub.routes = ["/v1/notes?page_size=30": (401, "{}")]
        do { _ = try await client().fetchAll(); XCTFail("should throw") }
        catch { XCTAssertEqual(error as? ExternalImportError, .rejectedKey("Granola")) }
    }
}

/// Imported meetings reach users' tools: the same WorkspaceTools that back the
/// MCP server (`Resonant --mcp`) and the local HTTP API return them with their
/// full transcript.
@MainActor
final class ImportedMeetingsReachToolsTests: XCTestCase {
    private func json(_ value: JSONValue) -> String {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func testImportedGranolaMeetingIsListedAndReturnsItsTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(storeURLOverride: root.appendingPathComponent("t.store"))
        await store.setup()
        let archive = ArchiveWriter(appSupportRoot: root)

        let iso = ISO8601DateFormatter()
        let base = Date().addingTimeInterval(-3600)
        let t0 = iso.string(from: base)
        let s1 = iso.string(from: base.addingTimeInterval(5))
        let e1 = iso.string(from: base.addingTimeInterval(7))
        let s2 = iso.string(from: base.addingTimeInterval(20))
        let e2 = iso.string(from: base.addingTimeInterval(22))
        let note = try JSONDecoder().decode(GranolaClient.Note.self, from: Data("""
        {"id":"not_x","title":"Pricing call","created_at":"\(t0)","attendees":[{"name":"Ana","email":"ana@acme.com"}],
         "summary_text":"Agreed on pricing.","summary_markdown":"## Pricing\\n- **Seat price**: 40","transcript":[
          {"speaker":{"source":"microphone","attribution":"me"},"text":"What price works?","start_time":"\(s1)","end_time":"\(e1)"},
          {"speaker":{"source":"speaker","attribution":"them"},"text":"Forty per seat.","start_time":"\(s2)","end_time":"\(e2)"}]}
        """.utf8))
        let result = await ExternalImporter.importMeetings([GranolaClient.imported(note)], dataStore: store, archiveWriter: archive)
        XCTAssertEqual(result.imported, 1)
        // The app resolves archive paths against its own support folder; point this one at the temp archive.
        let id = stableImportUUID("granola:not_x")
        let entry = try XCTUnwrap(store.meetingEntry(id: id))
        entry.markdownPath = root.appendingPathComponent(try XCTUnwrap(entry.markdownPath)).path
        _ = store.saveChanges()

        let list = await WorkspaceTools.handle(tool: "list_meetings", arguments: [:], dataStore: store)
        XCTAssertFalse(list.isError)
        XCTAssertTrue(json(list.payload).contains("Pricing call"))

        let got = await WorkspaceTools.handle(tool: "get_meeting", arguments: ["id": .string(id.uuidString)], dataStore: store)
        XCTAssertFalse(got.isError, got.errorMessage ?? "")
        let body = json(got.payload)
        XCTAssertTrue(body.contains("Forty per seat."), body)
        XCTAssertTrue(body.contains("Agreed on pricing."), body)
    }
}

final class ZoomLocalRecordingsTests: XCTestCase {
    func testScansZoomFoldersForAudioWithDateAndTopic() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zoom-\(UUID().uuidString)")
        let fm = FileManager.default
        for (folder, files) in [
            ("2023-04-14 17.27.26 Knowd Daily Huddle", ["audio1254645421.m4a", "video1254645421.mp4", "recording.conf"]),
            ("2024-01-02 09.00.00 Board", ["audio_only.m4a", "audio999.m4a"]),
            ("2024-01-03 10.00.00 Video only", ["zoom_0.mp4"]),
            ("Not a recording", ["x.m4a"]),
        ] {
            let dir = root.appendingPathComponent(folder)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for f in files { fm.createFile(atPath: dir.appendingPathComponent(f).path, contents: Data()) }
        }
        defer { try? fm.removeItem(at: root) }
        let recordings = ZoomLocalRecordings.scan(folder: root)
        XCTAssertEqual(recordings.map(\.topic), ["Knowd Daily Huddle", "Board"])
        XCTAssertEqual(recordings[1].audioURL.lastPathComponent, "audio_only.m4a", "the newer client's file wins")
        XCTAssertEqual(recordings[0].key, "zoom-local:2023-04-14 17.27.26 Knowd Daily Huddle")

        let ledger = ImportLedger(url: root.appendingPathComponent("ledger.json"))
        ledger.add(recordings[0].key)
        XCTAssertEqual(ledger.keys(), [recordings[0].key])
    }

    @MainActor
    func testExternalImporterStatusesReturnsSourcesAsynchronously() async {
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            )
        )
        let statuses = await appState.externalImporter.statuses()
        XCTAssertEqual(statuses.count, ExternalImportSource.allCases.count)
        XCTAssertEqual(Set(statuses.map(\.id)), Set(ExternalImportSource.allCases.map(\.rawValue)))
        XCTAssertEqual(statuses.first?.id, ExternalImportSource.zoomLocal.rawValue)
    }
}

final class AquaVoiceImportTests: XCTestCase {
    func testPagesSessionsAndFetchesMissingTranscripts() async throws {
        typealias Stub = GranolaImportTests.Stub
        Stub.requests = []
        Stub.routes = [
            "/v1/sessions?limit=100&expand=transcript": (200, #"{"object":"list","data":[{"id":"ses_1","created_at":"2026-08-11T17:03:00Z","app":"Slack","duration_seconds":4.5,"word_count":3,"transcript":{"final_text":"Ship it today.","raw_text":"ship it today"}},{"id":"ses_2","created_at":"2026-08-12T09:00:00Z","app":null,"preview":"Hel"}],"has_more":true,"next_cursor":"n2"}"#),
            "/v1/sessions?limit=100&expand=transcript&cursor=n2": (200, #"{"object":"list","data":[],"has_more":false,"next_cursor":null}"#),
            "/v1/sessions/ses_2/transcript": (200, #"{"final_text":"Hello there.","raw_text":"hello there"}"#),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        var client = AquaVoiceClient(apiKey: "k", session: URLSession(configuration: config))
        client.pause = .zero
        let sessions = try await client.fetchAll()
        XCTAssertEqual(sessions.map(\.id), ["ses_1", "ses_2"])
        let t2 = try await client.transcript(for: "ses_2")
        let rows = [AquaVoiceClient.row(sessions[0], transcript: nil), AquaVoiceClient.row(sessions[1], transcript: t2)].compactMap { $0 }
        XCTAssertEqual(rows.map(\.text), ["Ship it today.", "Hello there."])
        XCTAssertEqual(rows[0].app, "Slack")
        XCTAssertEqual(rows[1].words, 2)
    }
}

@MainActor
final class ImportWriteGateTests: XCTestCase {
    /// After Clear Workspace starts, an import that was still downloading
    /// writes nothing, and every admitted write is reported so the clear can wait.
    func testClosedGateWritesNothingAndOpenGateCountsWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(storeURLOverride: root.appendingPathComponent("g.store"))
        await store.setup()
        let archive = ArchiveWriter(appSupportRoot: root)
        let meeting = ImportedMeeting(key: "granola:not_gate", app: "Granola", startedAt: Date(), seconds: 60, words: 2, markdown: "# T\n")

        let closed = ImportWriteGate(canWrite: { false })
        let blocked = await ExternalImporter.importMeetings([meeting], dataStore: store, archiveWriter: archive, gate: closed)
        XCTAssertEqual(blocked.imported, 0)
        XCTAssertNil(store.meetingEntry(id: stableImportUUID(meeting.key)))
        let rows = [WisprFlowReader.Row(id: "w1", text: "hi there", rawText: nil, app: nil, url: nil, date: Date(), duration: 1, words: 2)]
        let blockedDictations = await ExternalImporter.importDictations(rows, into: store, gate: closed)
        XCTAssertEqual(blockedDictations.imported, 0)

        var inFlight = 0, peak = 0
        let open = ImportWriteGate(canWrite: { true }, begin: { inFlight += 1; peak = max(peak, inFlight) }, end: { inFlight -= 1 })
        let done = await ExternalImporter.importMeetings([meeting], dataStore: store, archiveWriter: archive, gate: open)
        XCTAssertEqual(done.imported, 1)
        XCTAssertEqual(peak, 1)
        XCTAssertEqual(inFlight, 0, "every admitted write ends")
    }
}

@MainActor
final class ImportedMeetingFolderTests: XCTestCase {
    /// Imported Granola meetings land in a "Granola" folder; meetings you
    /// already filed, and meetings from other apps, stay where they are.
    func testFilesUnfiledImportsIntoSourceFolderOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-folders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(storeURLOverride: root.appendingPathComponent("f.store"))
        await store.setup()
        let archive = ArchiveWriter(appSupportRoot: root)
        let folders = MeetingFolderStore(storageURL: root.appendingPathComponent("folders.json"))
        let meetings = [
            ImportedMeeting(key: "granola:a", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_000), seconds: 60, words: 2, markdown: "# A\n"),
            ImportedMeeting(key: "granola:b", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_100), seconds: 60, words: 2, markdown: "# B\n"),
            ImportedMeeting(key: "fireflies:c", app: "Fireflies", startedAt: Date(timeIntervalSince1970: 1_700_000_200), seconds: 60, words: 2, markdown: "# C\n"),
        ]
        _ = await ExternalImporter.importMeetings(meetings, dataStore: store, archiveWriter: archive)
        let a = try XCTUnwrap(store.meetingEntry(id: stableImportUUID("granola:a")))
        let b = try XCTUnwrap(store.meetingEntry(id: stableImportUUID("granola:b")))
        let c = try XCTUnwrap(store.meetingEntry(id: stableImportUUID("fireflies:c")))
        b.folderID = "customers"
        _ = store.saveChanges()

        let filed = ExternalImporter.fileImportedMeetings(app: "Granola", dataStore: store, folders: folders)
        XCTAssertEqual(filed, 1)
        XCTAssertEqual(a.folderID, "import_granola")
        XCTAssertEqual(b.folderID, "customers", "your own filing is kept")
        XCTAssertNil(c.folderID, "other apps are left alone")
        XCTAssertEqual(folders.folder(for: "import_granola")?.name, "Granola")

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "import-folders-\(UUID().uuidString)"))
        ExternalImporter.fileEarlierImportsOnce(dataStore: store, folders: folders, defaults: defaults)
        XCTAssertEqual(c.folderID, "import_fireflies")
        c.folderID = nil
        _ = store.saveChanges()
        ExternalImporter.fileEarlierImportsOnce(dataStore: store, folders: folders, defaults: defaults)
        XCTAssertNil(c.folderID, "the catch-up pass runs once, so taking a meeting out of a folder sticks")
        XCTAssertEqual(folders.folders.filter { $0.name == "Granola" }.count, 1)
    }

    func testReusesAFolderYouAlreadyNamedAfterTheApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-folders-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = MeetingFolderStore(storageURL: root.appendingPathComponent("folders.json"))
        let mine = folders.addFolder(name: "granola")
        XCTAssertEqual(try folders.ensureFolder(id: "import_granola", name: "Granola").id, mine.id)
    }

    func testFailedImportFolderPersistenceLeavesMeetingsUnfiledAndRetriesOnceWritable() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let rootDir = baseTemp.appendingPathComponent("import-fail-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("import-fail-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: rootDir)
        }

        var store: DataStore? = DataStore(storeURLOverride: rootDir.appendingPathComponent("f.store"))
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let archive = ArchiveWriter(appSupportRoot: rootDir)
        let imported = await ExternalImporter.importMeetings(
            [ImportedMeeting(key: "granola:fail", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_000), seconds: 60, words: 2, markdown: "# Fail\n")],
            dataStore: store!,
            archiveWriter: archive
        )
        XCTAssertEqual(imported.imported, 1)
        let meeting = try XCTUnwrap(store?.meetingEntry(id: stableImportUUID("granola:fail")))
        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let folders = MeetingFolderStore(storageURL: foldersURL)
        let suiteName = "import-fail-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: foldersDir.path)

        XCTAssertThrowsError(try ExternalImporter.fileImportedMeetingsOrThrow(app: "Granola", dataStore: store!, folders: folders)) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(ExternalImporter.fileImportedMeetings(app: "Granola", dataStore: store!, folders: folders), 0)
        XCTAssertNil(meeting.folderID)

        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: "importedMeetingsFiledIntoFolders.v1"))
        XCTAssertNil(meeting.folderID)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)
        XCTAssertEqual(meeting.folderID, "import_granola")
        XCTAssertEqual(MeetingFolderStore(storageURL: foldersURL).folder(for: "import_granola")?.name, "Granola")
        XCTAssertTrue(defaults.bool(forKey: "importedMeetingsFiledIntoFolders.v1"))

        store = nil
    }

    func testLiveImportFilingFailureAfterInitialCatchUpQueuesAndRetriesOnlyFailedIDs() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let rootDir = baseTemp.appendingPathComponent("import-live-retry-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("import-live-retry-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        let suiteName = "import-live-retry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: rootDir)
        }

        var store: DataStore? = DataStore(storeURLOverride: rootDir.appendingPathComponent("f.store"))
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let archive = ArchiveWriter(appSupportRoot: rootDir)
        let imported = await ExternalImporter.importMeetings(
            [
                ImportedMeeting(key: "granola:old-unfiled", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_000), seconds: 60, words: 2, markdown: "# Old\n"),
                ImportedMeeting(key: "granola:live-new", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_100), seconds: 60, words: 2, markdown: "# Live\n"),
            ],
            dataStore: store!,
            archiveWriter: archive
        )
        XCTAssertEqual(imported.imported, 2)

        let oldUnfiled = try XCTUnwrap(store?.meetingEntry(id: stableImportUUID("granola:old-unfiled")))
        let liveID = stableImportUUID("granola:live-new")
        let liveMeeting = try XCTUnwrap(store?.meetingEntry(id: liveID))

        // Catch-up pass already completed earlier; user intentionally left old-unfiled unfiled.
        defaults.set(true, forKey: "importedMeetingsFiledIntoFolders.v1")

        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let folders = MeetingFolderStore(storageURL: foldersURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: foldersDir.path)

        let filedWhileLocked = ExternalImporter.fileImportedMeetingsRecordingRetry(
            app: "Granola",
            ids: [liveID],
            dataStore: store!,
            folders: folders,
            defaults: defaults
        )
        XCTAssertEqual(filedWhileLocked, 0)
        XCTAssertNil(liveMeeting.folderID)
        let queued = try XCTUnwrap(defaults.dictionary(forKey: ExternalImporter.pendingImportFilingDefaultsKey)?["Granola"] as? [String])
        XCTAssertEqual(queued, [liveID.uuidString])

        // On next launch, folder dir is writable and startup catch-up drains only the queued live import IDs.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)

        XCTAssertEqual(liveMeeting.folderID, "import_granola")
        XCTAssertNil(oldUnfiled.folderID, "previously unfiled import must stay unfiled when retrying live import failures")
        XCTAssertEqual(MeetingFolderStore(storageURL: foldersURL).folder(for: "import_granola")?.name, "Granola")
        XCTAssertNil(defaults.object(forKey: ExternalImporter.pendingImportFilingDefaultsKey))

        store = nil
    }

    func testReimportingSkippedMeetingDoesNotRefileOrQueueManuallyUnfiledOldMeeting() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let rootDir = baseTemp.appendingPathComponent("import-skip-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("import-skip-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        let suiteName = "import-skip-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: rootDir)
        }

        var store: DataStore? = DataStore(storeURLOverride: rootDir.appendingPathComponent("f.store"))
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let archive = ArchiveWriter(appSupportRoot: rootDir)
        let oldImport = ImportedMeeting(
            key: "fireflies:old", app: "Fireflies",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), seconds: 60, words: 2, markdown: "# Old\n"
        )
        let newImport = ImportedMeeting(
            key: "fireflies:new", app: "Fireflies",
            startedAt: Date(timeIntervalSince1970: 1_700_000_100), seconds: 60, words: 2, markdown: "# New\n"
        )

        let seed = await ExternalImporter.importMeetings([oldImport], dataStore: store!, archiveWriter: archive)
        XCTAssertEqual(seed.imported, 1)
        let oldID = stableImportUUID("fireflies:old")
        let newID = stableImportUUID("fireflies:new")
        let oldMeeting = try XCTUnwrap(store?.meetingEntry(id: oldID))
        defaults.set(true, forKey: "importedMeetingsFiledIntoFolders.v1")

        let batch = await ExternalImporter.importMeetingsWithInsertedIDs(
            [oldImport, newImport],
            dataStore: store!,
            archiveWriter: archive
        )
        XCTAssertEqual(batch.result, ExternalImportResult(imported: 1, skipped: 1))
        XCTAssertEqual(batch.insertedIDs, [newID])
        let newMeeting = try XCTUnwrap(store?.meetingEntry(id: newID))

        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let folders = MeetingFolderStore(storageURL: foldersURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: foldersDir.path)

        let filedWhileLocked = ExternalImporter.fileImportedMeetingsRecordingRetry(
            app: "Fireflies",
            ids: batch.insertedIDs,
            dataStore: store!,
            folders: folders,
            defaults: defaults
        )
        XCTAssertEqual(filedWhileLocked, 0)
        XCTAssertEqual(
            defaults.dictionary(forKey: ExternalImporter.pendingImportFilingDefaultsKey)?["Fireflies"] as? [String],
            [newID.uuidString]
        )

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)

        XCTAssertEqual(newMeeting.folderID, "import_fireflies")
        XCTAssertNil(oldMeeting.folderID, "skipped older Fireflies import must never be re-filed or queued")
        XCTAssertEqual(MeetingFolderStore(storageURL: foldersURL).folder(for: "import_fireflies")?.name, "Fireflies")
        XCTAssertNil(defaults.object(forKey: ExternalImporter.pendingImportFilingDefaultsKey))

        store = nil
    }
}
