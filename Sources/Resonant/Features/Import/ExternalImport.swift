import AppKit
import CryptoKit
import Foundation
import os
import SQLite3
import SwiftData

/// "Import from…": brings history from other dictation and meeting apps into
/// Resonant, so switching doesn't mean starting from zero.
///
/// - Wispr Flow: its local database (`flow.sqlite`), read-only. Dictations.
/// - Fireflies: its API, with the user's own key. Meetings with transcripts.
/// - Granola: its local cache is encrypted, so there is nothing we can read
///   without its key; shown as unavailable rather than half-working.
///
/// Every import is idempotent: dictations carry `externalID = "wispr:<id>"`,
/// meetings get a stable UUID derived from `"fireflies:<id>"`, and anything
/// already imported is skipped.
enum ExternalImportSource: String, CaseIterable, Sendable {
    case wisprFlow, fireflies, granola, zoomLocal, aquaVoice
}

struct ExternalImportSourceStatus: Encodable, Equatable, Sendable {
    let id: String
    let name: String
    /// "dictations" | "meetings"
    let kind: String
    let available: Bool
    let detail: String
    let needsKey: Bool
    let bundleId: String?
}

/// Where an import is, for the dialog: "Fetching 42 of 174".
struct ExternalImportProgress: Encodable, Equatable, Sendable {
    let source: String
    /// "reading" | "listing" | "fetching" | "transcribing" | "saving"
    let phase: String
    let done: Int
    /// nil while the total isn't known yet (listing pages).
    let total: Int?
}

typealias ExternalImportProgressHandler = @MainActor @Sendable (ExternalImportProgress) -> Void

struct ExternalImportResult: Encodable, Equatable, Sendable {
    let imported: Int
    let skipped: Int
}

enum ExternalImportError: LocalizedError, Equatable {
    case notInstalled(String)
    case unreadable(String)
    case missingKey(String)
    case rejectedKey(String)
    case network(String, String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled(let app): "\(app) isn’t on this Mac."
        case .unreadable(let app): "Couldn’t read \(app)’s history. Quit \(app) and try again."
        case .missingKey(let service): "Paste your \(service) API key."
        case .rejectedKey(let service): "\(service) didn’t accept that key. Check it and try again."
        case .network(let service, let detail): "Couldn’t reach \(service). \(detail)"
        case .unavailable(let detail): detail
        }
    }
}

// MARK: - Wispr Flow

/// Reads Wispr Flow's dictation history from its SQLite database without
/// touching it: opened read-only and immutable, so a running Flow is unaffected.
enum WisprFlowReader {
    struct Row: Equatable, Sendable {
        let id: String
        let text: String
        let rawText: String?
        let app: String?
        let url: String?
        let date: Date
        let duration: Double
        let words: Int
    }

    static let bundleId = "com.electron.wispr-flow"

    static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")
    }

    /// Statuses that never produced words worth keeping.
    static let skippedStatuses: Set<String> = ["empty", "dismissed", "no_audio", "processing"]

    static func count(at url: URL = defaultDatabaseURL) -> Int? {
        try? withDatabase(at: url) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM History", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : nil
        } ?? nil
    }

    static func read(at url: URL = defaultDatabaseURL) throws -> [Row] {
        try withDatabase(at: url) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT * FROM History", -1, &stmt, nil) == SQLITE_OK else {
                throw ExternalImportError.unreadable("Wispr Flow")
            }
            defer { sqlite3_finalize(stmt) }

            // Map by column name so added or reordered columns don't matter.
            var columns: [String: Int32] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                if let name = sqlite3_column_name(stmt, i) { columns[String(cString: name)] = i }
            }
            func text(_ name: String) -> String? {
                guard let i = columns[name], sqlite3_column_type(stmt, i) != SQLITE_NULL,
                      let c = sqlite3_column_text(stmt, i) else { return nil }
                let s = String(cString: c).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.isEmpty ? nil : s
            }
            func double(_ name: String) -> Double? {
                guard let i = columns[name], sqlite3_column_type(stmt, i) != SQLITE_NULL else { return nil }
                return sqlite3_column_double(stmt, i)
            }

            var rows: [Row] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = text("transcriptEntityId") ?? text("id") else { continue }
                if let status = text("status"), skippedStatuses.contains(status) { continue }
                if (double("isArchived") ?? 0) != 0 { continue }
                // What the user ended up with: their edit, else Flow's formatting, else raw ASR.
                guard let body = text("editedText") ?? text("formattedText") ?? text("asrText"),
                      let raw = text("timestamp"), let date = parseTimestamp(raw)
                else { continue }
                let words = double("numWords").map { Int($0) } ?? body.split(whereSeparator: \.isWhitespace).count
                rows.append(Row(
                    id: id, text: body, rawText: text("asrText"), app: text("app"), url: text("url"),
                    date: date, duration: max(0, double("duration") ?? 0), words: max(0, words)
                ))
            }
            return rows
        }
    }

    private static func withDatabase<T>(at url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ExternalImportError.notInstalled("Wispr Flow") }
        var components = URLComponents()
        components.scheme = "file"
        components.path = url.path
        components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        var db: OpaquePointer?
        guard let uri = components.string,
              sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db
        else {
            sqlite3_close(db)
            throw ExternalImportError.unreadable("Wispr Flow")
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    /// Sequelize writes "2025-08-31 20:24:09.257 +00:00".
    static func parseTimestamp(_ raw: String) -> Date? {
        for format in ["yyyy-MM-dd HH:mm:ss.SSS ZZZZZ", "yyyy-MM-dd HH:mm:ss ZZZZZ", "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss"] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = format
            if let d = f.date(from: raw) { return d }
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}

// MARK: - Fireflies

/// Fireflies' GraphQL API, with the user's own key. Nothing is stored.
struct FirefliesClient {
    struct Transcript: Decodable, Equatable, Sendable {
        struct Attendee: Decodable, Equatable, Sendable { let displayName: String?; let email: String? }
        struct Sentence: Decodable, Equatable, Sendable { let text: String?; let speaker_name: String?; let start_time: Double? }
        struct Summary: Decodable, Equatable, Sendable { let overview: String?; let action_items: String? }
        let id: String
        let title: String?
        let date: Double?
        let duration: Double?
        let organizer_email: String?
        let meeting_attendees: [Attendee]?
        let sentences: [Sentence]?
        let summary: Summary?
    }

    let apiKey: String
    var session: URLSession = .shared
    var endpoint = URL(string: "https://api.fireflies.ai/graphql")!

    static let query = """
    query Transcripts($limit: Int, $skip: Int) {
      transcripts(limit: $limit, skip: $skip) {
        id title date duration organizer_email
        meeting_attendees { displayName email }
        sentences { text speaker_name start_time }
        summary { overview action_items }
      }
    }
    """

    func fetchAll(pageSize: Int = 25, maxPages: Int = 200, progress: @MainActor (Int) -> Void = { _ in }) async throws -> [Transcript] {
        var all: [Transcript] = []
        for page in 0..<maxPages {
            let batch = try await fetch(limit: pageSize, skip: page * pageSize)
            all += batch
            await progress(all.count)
            if batch.count < pageSize { break }
        }
        return all
    }

    func fetch(limit: Int, skip: Int) async throws -> [Transcript] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": Self.query, "variables": ["limit": limit, "skip": skip],
        ])
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw ExternalImportError.network("Fireflies", error.localizedDescription) }
        if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
            throw ExternalImportError.rejectedKey("Fireflies")
        }
        struct Envelope: Decodable {
            struct DataField: Decodable { let transcripts: [Transcript]? }
            struct GQLError: Decodable { let message: String?; let code: String? }
            let data: DataField?
            let errors: [GQLError]?
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw ExternalImportError.network("Fireflies", "Unexpected response.")
        }
        if let errors = envelope.errors, !errors.isEmpty {
            let message = errors.compactMap(\.message).joined(separator: " ")
            if message.localizedCaseInsensitiveContains("auth") || message.localizedCaseInsensitiveContains("api key")
                || errors.contains(where: { $0.code == "invalid_api_key" || $0.code == "unauthenticated" }) {
                throw ExternalImportError.rejectedKey("Fireflies")
            }
            throw ExternalImportError.network("Fireflies", message)
        }
        return envelope.data?.transcripts ?? []
    }

    /// The meeting's transcript in Resonant's archive markdown, so the
    /// Meetings view, Ask and search read it like a recorded one.
    static func markdown(for t: Transcript, startedAt: Date) -> String {
        var md = "# \(t.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil ?? "Fireflies meeting")\n\n"
        md += "_Imported from Fireflies_\n\n"
        if let overview = t.summary?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
            md += "## Summary\n\n\(overview)\n\n"
        }
        if let actions = t.summary?.action_items?.trimmingCharacters(in: .whitespacesAndNewlines), !actions.isEmpty {
            md += "## Action Items\n\n\(actions)\n\n"
        }
        let sentences = (t.sentences ?? []).filter { !($0.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        guard !sentences.isEmpty else { return md + "## Transcript\n\n*No transcript.*\n" }
        md += "## Transcript\n\n"
        // One block per speaker turn.
        var currentSpeaker: String?
        var buffer: [String] = []
        var turnStart: Double = 0
        func flush() {
            guard let speaker = currentSpeaker, !buffer.isEmpty else { return }
            let total = max(0, Int(turnStart))
            md += "**\(speaker)** (\(total / 60):\(String(format: "%02d", total % 60)))\n\(buffer.joined(separator: " "))\n\n"
            buffer.removeAll()
        }
        for s in sentences {
            let speaker = s.speaker_name?.trimmingCharacters(in: .whitespaces).nonEmptyOrNil ?? "Speaker"
            if speaker != currentSpeaker {
                flush()
                currentSpeaker = speaker
                turnStart = s.start_time ?? 0
            }
            buffer.append(s.text!.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        flush()
        return md
    }
}

/// Admits each import write only while the workspace it started in still
/// exists, and tells AppState a write is under way so Clear Workspace waits.
@MainActor
final class ImportWriteGate {
    private let canWrite: () -> Bool
    private let begin: () -> Void
    private let end: () -> Void
    init(canWrite: @escaping () -> Bool = { true }, begin: @escaping () -> Void = {}, end: @escaping () -> Void = {}) {
        self.canWrite = canWrite; self.begin = begin; self.end = end
    }
    /// Runs `write` if admitted; returns nil when the workspace is gone.
    func write<T>(_ write: () async -> T) async -> T? {
        guard canWrite() else { return nil }
        begin()
        defer { end() }
        return await write()
    }
}

/// One meeting from another app, ready to store.
struct ImportedMeeting: Sendable, Equatable {
    /// "fireflies:<id>" / "granola:<id>", hashed into the meeting's UUID.
    let key: String
    let app: String
    let startedAt: Date
    let seconds: Double
    var title: String?
    var summary: String?
    var userNotes: String?
    var organizer: String?
    var attendeeNames: [String] = []
    var attendeeEmails: [String] = []
    var calendarEventID: String?
    var scheduledStart: Date?
    var scheduledEnd: Date?
    let words: Int
    let markdown: String
}

extension FirefliesClient {
    static func imported(_ t: Transcript) -> ImportedMeeting {
        let startedAt = t.date.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        let attendees = t.meeting_attendees ?? []
        return ImportedMeeting(
            key: "fireflies:\(t.id)", app: "Fireflies", startedAt: startedAt,
            seconds: (t.duration ?? 0) * 60, // Fireflies reports minutes
            title: t.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil,
            summary: t.summary?.overview?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil,
            organizer: t.organizer_email,
            attendeeNames: attendees.compactMap { $0.displayName?.nonEmptyOrNil },
            attendeeEmails: attendees.compactMap { $0.email?.nonEmptyOrNil },
            words: (t.sentences ?? []).reduce(0) { $0 + ($1.text ?? "").split(whereSeparator: \.isWhitespace).count },
            markdown: markdown(for: t, startedAt: startedAt)
        )
    }
}

/// A stable UUID per external meeting, so re-importing finds it again.
func stableImportUUID(_ key: String) -> UUID {
    var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5-style
    bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}

// MARK: - Running imports

@MainActor
final class ExternalImporter {
    private unowned let appState: AppState
    private(set) var running: ExternalImportSource?
    private var isRunningBackgroundGranolaSync = false
    var readGranolaKeyResult: () -> KeychainHelper.ReadResult = {
        KeychainHelper.readResult(key: ExternalImporter.granolaKeychainKey)
    }

    init(appState: AppState) { self.appState = appState }

    func statuses() async -> [ExternalImportSourceStatus] {
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let wisprCount = WisprFlowReader.count()
            let granolaInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.granola.app") != nil
                || fm.fileExists(atPath: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Granola").path)
            let zoom = ZoomLocalRecordings.scan()
            let done = ImportLedger().keys()
            let zoomNew = zoom.filter { !done.contains($0.key) }.count
            return [
                ExternalImportSourceStatus(
                    id: ExternalImportSource.zoomLocal.rawValue, name: "Zoom recordings", kind: "meetings",
                    available: !zoom.isEmpty,
                    detail: zoom.isEmpty ? "No local recordings found"
                        : "\(zoom.count) on this Mac\(zoomNew < zoom.count ? ", \(zoomNew) new" : ""), transcribed here",
                    needsKey: false, bundleId: "us.zoom.xos"
                ),
                ExternalImportSourceStatus(
                    id: ExternalImportSource.wisprFlow.rawValue, name: "Wispr Flow", kind: "dictations",
                    available: wisprCount != nil,
                    detail: wisprCount.map { "\($0.formatted()) dictations on this Mac" } ?? "Not found on this Mac",
                    needsKey: false, bundleId: WisprFlowReader.bundleId
                ),
                ExternalImportSourceStatus(
                    id: ExternalImportSource.aquaVoice.rawValue, name: "Aqua Voice", kind: "dictations",
                    available: true, detail: "Dictation history",
                    needsKey: true, bundleId: nil
                ),
                ExternalImportSourceStatus(
                    id: ExternalImportSource.fireflies.rawValue, name: "Fireflies", kind: "meetings",
                    available: true, detail: "Meetings and transcripts",
                    needsKey: true, bundleId: nil
                ),
                ExternalImportSourceStatus(
                    id: ExternalImportSource.granola.rawValue, name: "Granola", kind: "meetings",
                    available: true,
                    detail: "Notes, summaries and transcripts",
                    needsKey: true, bundleId: granolaInstalled ? "com.granola.app" : nil
                ),
            ]
        }.value
    }

    func run(_ source: ExternalImportSource, apiKey: String?, progress: @escaping ExternalImportProgressHandler = { _ in }) async throws -> ExternalImportResult {
        guard running == nil else { throw ExternalImportError.unavailable("An import is already running.") }
        guard !appState.isClearingWorkspace else { throw ExternalImportError.unavailable("Resonant is clearing your workspace. Try again when it’s done.") }
        running = source
        defer { running = nil }
        // Nothing downloaded before a Clear Workspace may be saved after it.
        let clearCount = appState.workspaceClearCount
        let stillSameWorkspace: @MainActor () -> Bool = { [appState] in
            !appState.isClearingWorkspace && appState.workspaceClearCount == clearCount
        }
        let gate = ImportWriteGate(
            canWrite: stillSameWorkspace,
            begin: { [appState] in appState.beginImportWrite() },
            end: { [appState] in appState.endImportWrite() }
        )
        let result: ExternalImportResult
        switch source {
        case .wisprFlow:
            progress(.init(source: source.rawValue, phase: "reading", done: 0, total: nil))
            let rows = try await Task.detached(priority: .userInitiated) { try WisprFlowReader.read() }.value
            result = await Self.importDictations(rows, into: appState.dataStore, gate: gate) { done, total in
                progress(.init(source: source.rawValue, phase: "saving", done: done, total: total))
            }
        case .fireflies:
            guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { throw ExternalImportError.missingKey("Fireflies") }
            progress(.init(source: source.rawValue, phase: "listing", done: 0, total: nil))
            let transcripts = try await FirefliesClient(apiKey: key).fetchAll { fetched in
                progress(.init(source: source.rawValue, phase: "listing", done: fetched, total: nil))
            }
            let importedBatch = await Self.importMeetingsWithInsertedIDs(transcripts.map(FirefliesClient.imported), dataStore: appState.dataStore, archiveWriter: appState.archiveWriter, gate: gate) { done, total in
                progress(.init(source: source.rawValue, phase: "saving", done: done, total: total))
            }
            result = importedBatch.result
            if stillSameWorkspace() {
                Self.fileImportedMeetingsRecordingRetry(
                    app: "Fireflies", ids: importedBatch.insertedIDs,
                    dataStore: appState.dataStore, folders: appState.meetingFolderStore
                )
            }
        case .granola:
            // Granola's local cache is encrypted with a key only Granola's signed
            // app can read, so this goes through its official API instead.
            guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { throw ExternalImportError.missingKey("Granola") }
            let client = GranolaClient(apiKey: key)
            let existing = Set(await appState.dataStore.fetchMappedInBackground(FetchDescriptor<MeetingEntry>(), map: { $0.id }))
            progress(.init(source: source.rawValue, phase: "listing", done: 0, total: nil))
            let notes = try await client.fetchAll(skipping: { existing.contains(stableImportUUID("granola:\($0)")) }) { phase, done, total in
                progress(.init(source: source.rawValue, phase: phase, done: done, total: total))
            }
            let importedBatch = await Self.importMeetingsWithInsertedIDs(notes.notes.map(GranolaClient.imported), dataStore: appState.dataStore, archiveWriter: appState.archiveWriter, gate: gate) { done, total in
                progress(.init(source: source.rawValue, phase: "saving", done: done, total: total))
            }
            var r = importedBatch.result
            r = ExternalImportResult(imported: r.imported, skipped: r.skipped + notes.skipped)
            result = r
            // Granola accepted the key, so keep it for background sync.
            if stillSameWorkspace() {
                KeychainHelper.save(key: Self.granolaKeychainKey, value: key)
                UserDefaults.standard.set(true, forKey: Self.granolaConfiguredDefaultsKey)
                if !isRunningBackgroundGranolaSync {
                    appState.restartGranolaSync(initialDelay: Self.granolaSyncInterval)
                }
                Self.fileImportedMeetingsRecordingRetry(
                    app: "Granola", ids: importedBatch.insertedIDs,
                    dataStore: appState.dataStore, folders: appState.meetingFolderStore
                )
            }
        case .zoomLocal:
            result = try await importZoomRecordings(progress: progress, gate: gate)
        case .aquaVoice:
            guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { throw ExternalImportError.missingKey("Aqua Voice") }
            let client = AquaVoiceClient(apiKey: key)
            progress(.init(source: source.rawValue, phase: "listing", done: 0, total: nil))
            let sessions = try await client.fetchAll { found in
                progress(.init(source: source.rawValue, phase: "listing", done: found, total: nil))
            }
            var rows: [WisprFlowReader.Row] = []
            let missing = sessions.filter { $0.transcript?.final_text == nil }
            var fetched: [String: AquaVoiceClient.Transcript] = [:]
            for (index, s) in missing.enumerated() {
                progress(.init(source: source.rawValue, phase: "fetching", done: index, total: missing.count))
                fetched[s.id] = try? await client.transcript(for: s.id)
                try await Task.sleep(for: client.pause)
            }
            rows = sessions.compactMap { AquaVoiceClient.row($0, transcript: fetched[$0.id]) }
            result = await Self.importDictations(rows, into: appState.dataStore, prefix: "aqua:", fallbackApp: "Aqua Voice", gate: gate) { done, total in
                progress(.init(source: source.rawValue, phase: "saving", done: done, total: total))
            }
        }
        guard stillSameWorkspace() else {
            throw ExternalImportError.unavailable("Import stopped because the workspace was cleared.")
        }
        appState.analyticsManager.capture("external_import_completed", properties: [
            "source": source.rawValue, "imported": result.imported, "skipped": result.skipped,
        ])
        await appState.feedManager.reload()
        if result.imported > 0 && (source == .fireflies || source == .granola || source == .zoomLocal) {
            appState.appleNotesSyncManager.scheduleAutoSyncAll()
        }
        return result
    }

    /// Transcribes each new Zoom local recording through the meeting pipeline,
    /// one at a time, with its date and topic from the folder name.
    private func importZoomRecordings(progress: @escaping ExternalImportProgressHandler, gate: ImportWriteGate) async throws -> ExternalImportResult {
        guard let manager = appState.meetingRecorderManager else {
            throw ExternalImportError.unavailable("Meetings aren’t ready yet. Try again in a moment.")
        }
        // Transcribing a file goes through the meeting recorder; never hand it a
        // file while it's recording (that path reports an error on the live meeting).
        let recordingNow = { manager.isRecording || self.appState.meetingCompanionState.phase == .starting }
        if recordingNow() {
            throw ExternalImportError.unavailable("Finish the meeting you’re recording, then import your Zoom recordings.")
        }
        let ledger = ImportLedger()
        let (all, done) = await Task.detached(priority: .userInitiated) {
            (ZoomLocalRecordings.scan(), ledger.keys())
        }.value
        let fresh = all.filter { !done.contains($0.key) }
        var imported = 0, failed = 0
        for (index, recording) in fresh.enumerated() {
            try Task.checkCancellation()
            if recordingNow() {
                throw ExternalImportError.unavailable("A meeting started, so the Zoom import paused after \(imported) of \(fresh.count). Run it again when the meeting ends.")
            }
            progress(.init(source: ExternalImportSource.zoomLocal.rawValue, phase: "transcribing", done: index, total: fresh.count))
            let context = MeetingCaptureContext(
                calendarEventID: nil, scheduledStartAt: recording.startedAt, scheduledEndAt: nil,
                organizerName: nil, attendeeNames: [], attendeeEmails: [], conferencingURL: nil, calendarName: nil,
                title: recording.topic, recordingOrigin: .importedAudio
            )
            guard let ok = await gate.write({ await manager.importAudioFile(url: recording.audioURL, captureContext: context) }) else { break }
            if ok {
                let key = recording.key
                await Task.detached(priority: .utility) {
                    ledger.add(key)
                }.value
                imported += 1
            } else {
                failed += 1
            }
        }
        if imported == 0, failed > 0 {
            throw ExternalImportError.unavailable("Couldn’t transcribe the Zoom recordings. Check that the meeting transcription model is downloaded in Settings › Meetings.")
        }
        return ExternalImportResult(imported: imported, skipped: all.count - fresh.count)
    }

    /// Inserts dictations not already imported (by `externalID`), in batches.
    static func importDictations(
        _ rows: [WisprFlowReader.Row], into dataStore: DataStore,
        prefix: String = "wispr:", fallbackApp: String = "Wispr Flow",
        gate passedGate: ImportWriteGate? = nil,
        progress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async -> ExternalImportResult {
        let gate = passedGate ?? ImportWriteGate()
        let existing = Set(await dataStore.fetchMappedInBackground(
            FetchDescriptor<DictationEntry>(predicate: #Predicate { $0.externalID != nil }),
            map: { $0.externalID ?? "" }
        ).filter { $0.hasPrefix(prefix) })
        let fresh = rows.filter { !existing.contains(prefix + $0.id) }
        let bundleIDs = Set(fresh.compactMap(\.app))
        let names = await Task.detached(priority: .utility) {
            Self.appNames(for: bundleIDs)
        }.value
        var imported = 0
        for chunk in stride(from: 0, to: fresh.count, by: 500).map({ Array(fresh[$0..<min($0 + 500, fresh.count)]) }) {
            guard let inserted = await gate.write({ await dataStore.performBackgroundWrite { context in
                for row in chunk {
                    let bundle = row.app ?? ""
                    context.insert(DictationEntry(
                        id: UUID(), text: row.text,
                        appName: names[bundle] ?? (bundle.isEmpty ? fallbackApp : bundle),
                        bundleId: bundle, browserURL: row.url,
                        wordCount: row.words, duration: row.duration, mode: .dictation, date: row.date,
                        rawTranscript: row.rawText, externalID: prefix + row.id
                    ))
                }
                return chunk.count
            } }) else { break }
            imported += inserted ?? 0
            progress(imported, fresh.count)
        }
        return ExternalImportResult(imported: imported, skipped: rows.count - fresh.count)
    }

    static func importMeetings(
        _ meetings: [ImportedMeeting], dataStore: DataStore, archiveWriter: ArchiveWriter,
        gate passedGate: ImportWriteGate? = nil,
        progress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async -> ExternalImportResult {
        await importMeetingsWithInsertedIDs(
            meetings,
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            gate: passedGate,
            progress: progress
        ).result
    }

    static func importMeetingsWithInsertedIDs(
        _ meetings: [ImportedMeeting], dataStore: DataStore, archiveWriter: ArchiveWriter,
        gate passedGate: ImportWriteGate? = nil,
        progress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async -> (result: ExternalImportResult, insertedIDs: [UUID]) {
        let gate = passedGate ?? ImportWriteGate()
        var imported = 0, skipped = 0
        var insertedIDs: [UUID] = []
        for (index, m) in meetings.enumerated() {
            progress(index, meetings.count)
            let id = stableImportUUID(m.key)
            if dataStore.meetingEntry(id: id) != nil { skipped += 1; continue }
            guard let ok = await gate.write({ () async -> Bool? in
            let path = await archiveWriter.writeImportedMeetingMarkdown(meetingID: id, startedAt: m.startedAt, markdown: m.markdown)
            return await dataStore.performBackgroundWrite { context in
                context.insert(MeetingEntry(
                    id: id, startedAt: m.startedAt, endedAt: m.startedAt.addingTimeInterval(m.seconds),
                    detectedApp: m.app, customTitle: m.title,
                    durationSeconds: m.seconds, wordCount: m.words, markdownPath: path,
                    userNotes: m.userNotes, summary: m.summary,
                    calendarEventID: m.calendarEventID,
                    scheduledStartAt: m.scheduledStart, scheduledEndAt: m.scheduledEnd,
                    organizerName: m.organizer,
                    attendeeNamesJSON: encodeJSONStringArray(m.attendeeNames),
                    attendeeEmailsJSON: encodeJSONStringArray(m.attendeeEmails),
                    recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue
                ))
                return true
            }
            }) else { break }
            if ok == true {
                imported += 1
                insertedIDs.append(id)
            }
        }
        progress(meetings.count, meetings.count)
        return (ExternalImportResult(imported: imported, skipped: skipped), insertedIDs)
    }

    /// Apps whose imported meetings get their own folder.
    static let foldersByImportApp: [String: (id: String, name: String)] = [
        "Granola": ("import_granola", "Granola"),
        "Fireflies": ("import_fireflies", "Fireflies"),
    ]

    /// Files imported meetings from `app` into a folder named after it. Only
    /// meetings without a folder move, so your own filing is kept. Pass `ids`
    /// to file one import's meetings; nil files every unfiled one from `app`.
    @discardableResult
    static func fileImportedMeetings(app: String, ids: [UUID]? = nil, dataStore: DataStore, folders: MeetingFolderStore) -> Int {
        (try? fileImportedMeetingsOrThrow(app: app, ids: ids, dataStore: dataStore, folders: folders)) ?? 0
    }

    /// Throwing variant that refuses to assign meetings unless the folder is
    /// persisted and `DataStore` reads and saves succeed.
    @discardableResult
    static func fileImportedMeetingsOrThrow(app: String, ids: [UUID]? = nil, dataStore: DataStore, folders: MeetingFolderStore) throws -> Int {
        guard let spec = foldersByImportApp[app] else { return 0 }
        let origin = MeetingRecordingOrigin.importedAudio.rawValue
        let wanted = ids.map(Set.init)
        let meetings = try dataStore.fetchThrowing(FetchDescriptor<MeetingEntry>(predicate: #Predicate {
            $0.detectedApp == app && $0.recordingOriginRaw == origin && $0.folderID == nil
        })).filter { wanted?.contains($0.id) ?? true }
        guard !meetings.isEmpty else { return 0 }
        let folder = try folders.ensureFolder(id: spec.id, name: spec.name)
        for meeting in meetings { folders.assign(folderID: folder.id, to: meeting) }
        guard dataStore.saveChanges() else {
            for meeting in meetings { meeting.folderID = nil }
            throw OrganizationError.saveFailed
        }
        return meetings.count
    }

    // MARK: Granola sync

    /// Keychain account holding the Granola key from your last successful import.
    static let granolaKeychainKey = "granolaAPIKey"
    static let granolaConfiguredDefaultsKey = "granolaSyncConfigured.v1"
    static let granolaSyncInterval: Duration = .seconds(3 * 60 * 60)
    private static let log = Logger.resonant("ExternalImport")

    @discardableResult
    static func clearGranolaCredential() -> Bool {
        let deleted = KeychainHelper.delete(key: granolaKeychainKey)
        UserDefaults.standard.set(false, forKey: granolaConfiguredDefaultsKey)
        if !deleted {
            log.warning("Failed to remove Granola Keychain entry while clearing credentials; disabling sync flag")
        }
        return deleted
    }

    /// Once you've imported from Granola, checks it again shortly after launch
    /// and every few hours. Only notes not already in Resonant are downloaded,
    /// and they're filed into the Granola folder like a manual import.
    func startGranolaSync(
        initialDelay: Duration = .seconds(30),
        interval: Duration = ExternalImporter.granolaSyncInterval
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            if UserDefaults.standard.object(forKey: Self.granolaConfiguredDefaultsKey) as? Bool == false {
                return
            }
            do {
                try await Task.sleep(for: initialDelay)
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                if UserDefaults.standard.object(forKey: Self.granolaConfiguredDefaultsKey) as? Bool == false {
                    return
                }
                switch self.readGranolaKeyResult() {
                case .found(let key) where !key.isEmpty:
                    UserDefaults.standard.set(true, forKey: Self.granolaConfiguredDefaultsKey)
                    await self.syncGranolaOnce(prefetchedKey: key)
                case .found, .notFound:
                    UserDefaults.standard.set(false, forKey: Self.granolaConfiguredDefaultsKey)
                    return
                case .error:
                    // Transient Keychain read failure (e.g. locked): preserve config and retry.
                    break
                }
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    /// One background Granola pass. A rejected key is forgotten, so sync stops
    /// until you import again with a working key.
    func syncGranolaOnce(prefetchedKey: String? = nil) async {
        guard running == nil else { return }
        let key: String
        if let prefetchedKey {
            key = prefetchedKey
        } else {
            guard case .found(let storedKey) = readGranolaKeyResult() else { return }
            key = storedKey
        }
        guard !key.isEmpty else { return }
        isRunningBackgroundGranolaSync = true
        defer { isRunningBackgroundGranolaSync = false }
        do {
            _ = try await run(.granola, apiKey: key)
        } catch ExternalImportError.rejectedKey {
            Self.clearGranolaCredential()
        } catch {
            // Offline or Granola is down; the next pass tries again.
        }
    }

    static let pendingImportFilingDefaultsKey = "pendingImportFolderFiling.v1"

    private static func loadPendingImportFilingMap(from defaults: UserDefaults) -> [String: [String]] {
        guard let raw = defaults.dictionary(forKey: pendingImportFilingDefaultsKey) else { return [:] }
        var result: [String: [String]] = [:]
        for (app, value) in raw {
            if let list = value as? [String], !list.isEmpty {
                result[app] = list
            }
        }
        return result
    }

    private static func savePendingImportFilingMap(_ map: [String: [String]], to defaults: UserDefaults) {
        if map.isEmpty {
            defaults.removeObject(forKey: pendingImportFilingDefaultsKey)
        } else {
            defaults.set(map, forKey: pendingImportFilingDefaultsKey)
        }
    }

    /// Attempts to file newly imported `ids` for `app`, queueing the IDs for
    /// retry on the next launch if folder creation or SwiftData save fails.
    @discardableResult
    static func fileImportedMeetingsRecordingRetry(
        app: String,
        ids: [UUID],
        dataStore: DataStore,
        folders: MeetingFolderStore,
        defaults: UserDefaults = .standard
    ) -> Int {
        var pending = loadPendingImportFilingMap(from: defaults)
        let queuedIDs = (pending[app] ?? []).compactMap(UUID.init(uuidString:))
        var seen = Set<UUID>()
        var combined: [UUID] = []
        for id in queuedIDs + ids where seen.insert(id).inserted {
            combined.append(id)
        }
        guard !combined.isEmpty else { return 0 }
        do {
            let filed = try fileImportedMeetingsOrThrow(app: app, ids: combined, dataStore: dataStore, folders: folders)
            if pending.removeValue(forKey: app) != nil {
                savePendingImportFilingMap(pending, to: defaults)
            }
            return filed
        } catch {
            pending[app] = combined.map(\.uuidString).sorted()
            savePendingImportFilingMap(pending, to: defaults)
            NSLog("Resonant: queued \(combined.count) \(app) import(s) for retry after filing error: \(error.localizedDescription)")
            return 0
        }
    }

    /// Retries only meetings whose live-import filing previously failed.
    @discardableResult
    static func retryPendingImportFiling(
        dataStore: DataStore,
        folders: MeetingFolderStore,
        defaults: UserDefaults = .standard
    ) -> Int {
        var pending = loadPendingImportFilingMap(from: defaults)
        guard !pending.isEmpty else { return 0 }
        var totalFiled = 0
        for (app, rawIDs) in pending {
            let uuids = rawIDs.compactMap(UUID.init(uuidString:))
            guard !uuids.isEmpty else {
                pending.removeValue(forKey: app)
                continue
            }
            do {
                totalFiled += try fileImportedMeetingsOrThrow(app: app, ids: uuids, dataStore: dataStore, folders: folders)
                pending.removeValue(forKey: app)
            } catch {
                NSLog("Resonant: retry filing for \(app) imports still failing: \(error.localizedDescription)")
            }
        }
        savePendingImportFilingMap(pending, to: defaults)
        return totalFiled
    }

    /// One-time pass for meetings imported before imports were filed, plus
    /// ongoing retries for live imports whose initial filing failed.
    static func fileEarlierImportsOnce(dataStore: DataStore, folders: MeetingFolderStore, defaults: UserDefaults = .standard) {
        let key = "importedMeetingsFiledIntoFolders.v1"
        if !defaults.bool(forKey: key) {
            do {
                for app in foldersByImportApp.keys {
                    _ = try fileImportedMeetingsOrThrow(app: app, dataStore: dataStore, folders: folders)
                }
                defaults.set(true, forKey: key)
                defaults.removeObject(forKey: pendingImportFilingDefaultsKey)
            } catch {
                // Keep catch-up filing pending so future launches retry.
            }
        } else {
            _ = retryPendingImportFiling(dataStore: dataStore, folders: folders, defaults: defaults)
        }
    }

    /// "com.tinyspeck.slackmacgap" → "Slack", from the installed app.
    private nonisolated static func appNames(for bundleIds: Set<String>) -> [String: String] {
        var out: [String: String] = [:]
        for id in bundleIds {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                out[id] = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
        }
        return out
    }
}
