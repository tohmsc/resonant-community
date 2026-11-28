import Foundation

/// Granola's official API (`public-api.granola.ai`), with the user's own key
/// from Granola › Settings › Connectors › API keys (Business and Enterprise).
///
/// Granola's local cache can't be used instead: it is AES-GCM encrypted with a
/// key kept in Granola's team-scoped Keychain group, which only Granola's own
/// signed app can read.
struct GranolaClient {
    struct Person: Decodable, Equatable, Sendable { let name: String?; let email: String? }

    struct NoteSummary: Decodable, Equatable, Sendable { let id: String }

    struct ListResponse: Decodable, Sendable {
        let notes: [NoteSummary]
        let hasMore: Bool?
        let cursor: String?
    }

    struct TranscriptEntry: Decodable, Equatable, Sendable {
        struct Speaker: Decodable, Equatable, Sendable {
            let source: String?
            let attribution: String?
            let diarization_label: String?
            let name: String?
        }
        let speaker: Speaker?
        let text: String?
        let start_time: FlexibleTime?
        let end_time: FlexibleTime?
    }

    struct CalendarEvent: Decodable, Equatable, Sendable {
        let event_title: String?
        /// The API sends the organiser's email as a string (docs show an object); accept both.
        let organiser: Organiser?
        let calendar_event_id: String?
        let scheduled_start_time: String?
        let scheduled_end_time: String?
    }

    struct Note: Decodable, Equatable, Sendable {
        let id: String
        let title: String?
        let owner: Person?
        let created_at: String?
        let calendar_event: CalendarEvent?
        let attendees: [Person]?
        let summary_text: String?
        let summary_markdown: String?
        let private_notes_text: String?
        let private_notes_markdown: String?
        let transcript: [TranscriptEntry]?
    }

    enum Organiser: Decodable, Equatable, Sendable {
        case text(String)
        case person(Person)
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { self = .text(s) } else { self = .person(try c.decode(Person.self)) }
        }
        var display: String? {
            switch self {
            case .text(let s): s.isEmpty ? nil : s
            case .person(let p): p.name ?? p.email
            }
        }
    }

    /// Timestamps arrive as ISO 8601 strings or as seconds; accept both.
    enum FlexibleTime: Decodable, Equatable, Sendable {
        case seconds(Double)
        case date(Date)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let n = try? c.decode(Double.self) { self = .seconds(n); return }
            let s = try c.decode(String.self)
            if let d = GranolaClient.parseDate(s) { self = .date(d) }
            else if let n = Double(s) { self = .seconds(n) }
            else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unrecognised time \(s)") }
        }
    }

    let apiKey: String
    var session: URLSession = .shared
    var baseURL = URL(string: "https://public-api.granola.ai")!
    /// Granola allows 5 requests a second sustained.
    var pause: Duration = .milliseconds(220)

    struct FetchResult: Sendable { let notes: [Note]; let skipped: Int }

    /// Every note the key can read, newest first. Notes `skipping` says are
    /// already imported aren't fetched again.
    /// `progress` gets ("listing", notes found, nil) while paging, then
    /// ("fetching", fetched, to fetch) while downloading each note.
    func fetchAll(
        skipping alreadyImported: @Sendable (String) -> Bool = { _ in false },
        maxPages: Int = 400,
        progress: @MainActor (String, Int, Int?) -> Void = { _, _, _ in }
    ) async throws -> FetchResult {
        var ids: [String] = []
        var cursor: String?
        for _ in 0..<maxPages {
            var items = [URLQueryItem(name: "page_size", value: "30")]
            if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page: ListResponse = try await get("/v1/notes", query: items)
            ids += page.notes.map(\.id)
            await progress("listing", ids.count, nil)
            guard page.hasMore == true, let next = page.cursor else { break }
            cursor = next
            try await Task.sleep(for: pause)
        }
        var notes: [Note] = []
        var skipped = 0
        let toFetch = ids.filter { !alreadyImported($0) }
        skipped = ids.count - toFetch.count
        for (index, id) in toFetch.enumerated() {
            await progress("fetching", index, toFetch.count)
            try Task.checkCancellation()
            do {
                notes.append(try await get("/v1/notes/\(id)", query: [URLQueryItem(name: "include", value: "transcript")]))
            } catch ExternalImportError.unavailable(let code) where code == "TRANSCRIPT_TOO_LARGE" {
                // Keep the summary and notes; very long transcripts aren't inlined.
                notes.append(try await get("/v1/notes/\(id)", query: []))
            } catch ExternalImportError.unavailable(let code) where code == "NOTE_NOT_FOUND" {
                skipped += 1
            }
            try await Task.sleep(for: pause)
        }
        return FetchResult(notes: notes, skipped: skipped)
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for attempt in 0..<4 {
            let data: Data, response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch { throw ExternalImportError.network("Granola", error.localizedDescription) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300:
                do { return try JSONDecoder().decode(T.self, from: data) }
                catch { throw ExternalImportError.network("Granola", "Unexpected response.") }
            case 401, 403:
                throw ExternalImportError.rejectedKey("Granola")
            case 413:
                throw ExternalImportError.unavailable("TRANSCRIPT_TOO_LARGE")
            case 404:
                throw ExternalImportError.unavailable("NOTE_NOT_FOUND")
            case 429 where attempt < 3:
                try await Task.sleep(for: .seconds(1 << attempt))
            default:
                throw ExternalImportError.network("Granola", "It answered \(status).")
            }
        }
        throw ExternalImportError.network("Granola", "Too many requests. Try again in a minute.")
    }

    static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    // MARK: Mapping

    static func speakerLabel(_ s: TranscriptEntry.Speaker?) -> String {
        if let name = s?.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        if s?.attribution == "me" || (s?.attribution == nil && s?.source == "microphone") { return "You" }
        if let label = s?.diarization_label, !label.isEmpty { return label }
        return "Them"
    }

    static func imported(_ n: Note) -> ImportedMeeting {
        let created = n.created_at.flatMap(parseDate)
        let scheduledStart = n.calendar_event?.scheduled_start_time.flatMap(parseDate)
        let scheduledEnd = n.calendar_event?.scheduled_end_time.flatMap(parseDate)
        let entries = (n.transcript ?? []).filter { !($0.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty }

        // The transcript's first timestamp is the best start; then the calendar; then creation.
        func date(_ t: FlexibleTime?) -> Date? { if case .date(let d) = t { return d }; return nil }
        let firstSpoken = entries.compactMap { date($0.start_time) }.min()
        let startedAt = firstSpoken ?? scheduledStart ?? created ?? Date()
        let lastSpoken = entries.compactMap { date($0.end_time) ?? date($0.start_time) }.max()
        let lastSeconds = entries.compactMap { e -> Double? in
            if case .seconds(let s) = e.end_time ?? e.start_time { return s }; return nil
        }.max()
        let seconds = lastSpoken.map { max(0, $0.timeIntervalSince(startedAt)) }
            ?? lastSeconds
            ?? scheduledEnd.map { max(0, $0.timeIntervalSince(startedAt)) }
            ?? 0

        let title = (n.title ?? n.calendar_event?.event_title)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var md = "# \(title?.isEmpty == false ? title! : "Granola meeting")\n\n_Imported from Granola_\n\n"
        if let summary = n.summary_markdown?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            md += "## Summary\n\n\(summary)\n\n"
        }
        if let notes = n.private_notes_markdown?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            md += "## Notes\n\n\(notes)\n\n"
        }
        if entries.isEmpty {
            md += "## Transcript\n\n*No transcript.*\n"
        } else {
            md += "## Transcript\n\n"
            var current: String?
            var buffer: [String] = []
            var turnStart: Double = 0
            func offset(_ t: FlexibleTime?) -> Double {
                switch t {
                case .seconds(let s): return s
                case .date(let d): return max(0, d.timeIntervalSince(startedAt))
                case nil: return 0
                }
            }
            func flush() {
                guard let speaker = current, !buffer.isEmpty else { return }
                let total = max(0, Int(turnStart))
                md += "**\(speaker)** (\(total / 60):\(String(format: "%02d", total % 60)))\n\(buffer.joined(separator: " "))\n\n"
                buffer.removeAll()
            }
            for e in entries {
                let speaker = speakerLabel(e.speaker)
                if speaker != current { flush(); current = speaker; turnStart = offset(e.start_time) }
                buffer.append(e.text!.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            flush()
        }

        let people = n.attendees ?? []
        let summary = n.summary_text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = n.private_notes_text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ImportedMeeting(
            key: "granola:\(n.id)", app: "Granola", startedAt: startedAt, seconds: seconds,
            title: title?.isEmpty == false ? title : nil,
            summary: summary?.isEmpty == false ? summary : nil,
            userNotes: notes?.isEmpty == false ? notes : nil,
            organizer: n.calendar_event?.organiser?.display,
            attendeeNames: people.compactMap { $0.name?.isEmpty == false ? $0.name : nil },
            attendeeEmails: people.compactMap { $0.email?.isEmpty == false ? $0.email : nil },
            calendarEventID: n.calendar_event?.calendar_event_id,
            scheduledStart: scheduledStart, scheduledEnd: scheduledEnd,
            words: entries.reduce(0) { $0 + ($1.text ?? "").split(whereSeparator: \.isWhitespace).count },
            markdown: md
        )
    }
}
