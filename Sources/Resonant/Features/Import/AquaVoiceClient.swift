import Foundation

/// Aqua Voice's API (`api.aquavoice.com/v1`) with the user's own key from
/// app.aquavoice.com/api-dashboard (read scope). Sessions become dictations.
struct AquaVoiceClient {
    struct Transcript: Decodable, Equatable, Sendable {
        let final_text: String?
        let raw_text: String?
    }

    struct Session: Decodable, Equatable, Sendable {
        let id: String
        let created_at: String?
        let status: String?
        let title: String?
        let app: String?
        let duration_seconds: Double?
        let word_count: Int?
        let preview: String?
        let transcript: Transcript?
    }

    struct Page: Decodable, Sendable {
        let data: [Session]
        let has_more: Bool?
        let next_cursor: String?
    }

    let apiKey: String
    var session: URLSession = .shared
    var baseURL = URL(string: "https://api.aquavoice.com/v1")!
    var pause: Duration = .milliseconds(150)

    func fetchAll(maxPages: Int = 500, progress: @MainActor (Int) -> Void = { _ in }) async throws -> [Session] {
        var all: [Session] = []
        var cursor: String?
        for _ in 0..<maxPages {
            var items = [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "expand", value: "transcript")]
            if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page: Page = try await get("sessions", query: items)
            all += page.data
            await progress(all.count)
            guard page.has_more == true, let next = page.next_cursor else { break }
            cursor = next
            try await Task.sleep(for: pause)
        }
        return all
    }

    /// For sessions the list didn't expand.
    func transcript(for id: String) async throws -> Transcript {
        try await get("sessions/\(id)/transcript", query: [])
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        for attempt in 0..<4 {
            let data: Data, response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch { throw ExternalImportError.network("Aqua Voice", error.localizedDescription) }
            let http = response as? HTTPURLResponse
            switch http?.statusCode ?? 0 {
            case 200..<300:
                do { return try JSONDecoder().decode(T.self, from: data) }
                catch { throw ExternalImportError.network("Aqua Voice", "Unexpected response.") }
            case 401, 403:
                throw ExternalImportError.rejectedKey("Aqua Voice")
            case 429 where attempt < 3:
                let wait = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(1 << attempt)
                try await Task.sleep(for: .seconds(min(wait, 30)))
            case let status:
                throw ExternalImportError.network("Aqua Voice", "It answered \(status).")
            }
        }
        throw ExternalImportError.network("Aqua Voice", "Too many requests. Try again in a minute.")
    }

    /// A session as a dictation row (same shape Wispr Flow rows use).
    static func row(_ s: Session, transcript: Transcript?) -> WisprFlowReader.Row? {
        let text = (transcript?.final_text ?? s.transcript?.final_text ?? s.preview)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty, let raw = s.created_at, let date = GranolaClient.parseDate(raw) else { return nil }
        return WisprFlowReader.Row(
            id: s.id, text: text, rawText: transcript?.raw_text ?? s.transcript?.raw_text,
            app: s.app, url: nil, date: date, duration: max(0, s.duration_seconds ?? 0),
            words: s.word_count ?? text.split(whereSeparator: \.isWhitespace).count
        )
    }
}
