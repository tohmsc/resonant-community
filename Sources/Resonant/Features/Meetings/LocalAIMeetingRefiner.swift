import Foundation

enum LocalAIProviderPreset: String, CaseIterable, Identifiable, Sendable {
    case ollama
    case lmStudio = "lm_studio"
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ollama:   "Ollama"
        case .lmStudio: "LM Studio"
        case .custom:   "Custom (OpenAI-compatible)"
        }
    }

    var defaultEndpointURL: String {
        switch self {
        case .ollama:   "http://127.0.0.1:11434/v1"
        case .lmStudio: "http://127.0.0.1:1234/v1"
        case .custom:   "http://127.0.0.1:8080/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .ollama:   "llama3.2"
        case .lmStudio: "local-model"
        case .custom:   "local-model"
        }
    }

    var detail: String {
        switch self {
        case .ollama:
            "Runs open-weight models locally via Ollama (default port 11434)."
        case .lmStudio:
            "Connects to LM Studio's local OpenAI-compatible server (default port 1234)."
        case .custom:
            "Connects to any OpenAI-compatible local server (mlx-lm, llama.cpp, vLLM) or private HTTPS endpoint."
        }
    }
}

struct LocalAIRefinementConfig: Equatable, Sendable {
    let endpointURL: String
    let model: String
    let apiKey: String?
    let preset: LocalAIProviderPreset

    init(
        endpointURL: String,
        model: String,
        apiKey: String? = nil,
        preset: LocalAIProviderPreset = .ollama
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.apiKey = apiKey
        self.preset = preset
    }

    var displayModelLabel: String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            return preset.displayName
        }
        return "\(preset.displayName) · \(trimmedModel)"
    }
}

struct LocalAIRefinementResult: Equatable, Sendable {
    let refinedTranscript: String
    let summary: String?
    let modelLabel: String
}

enum LocalAIRefinementError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case missingModel
    case emptyTranscript
    case httpError(Int, String)
    case emptyResponse
    case truncatedResponse
    case incompleteOutput
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let message):
            return message
        case .missingModel:
            return "Enter a local model name (for example, llama3.2) in Settings → Meetings."
        case .emptyTranscript:
            return "This meeting has no transcript text to refine."
        case .httpError(let status, let detail):
            if detail.isEmpty {
                return "Local AI server returned HTTP \(status)."
            }
            return "Local AI server returned HTTP \(status): \(detail)"
        case .emptyResponse:
            return "The local AI model returned an empty or malformed response."
        case .truncatedResponse:
            return "The local AI model stopped early (hit its output token limit). Try a model with a larger context window."
        case .incompleteOutput:
            return "The local AI model dropped too much of the original transcript or speaker headers, so the output was rejected to protect your transcript."
        case .networkError(let detail):
            return "Could not reach the local AI server: \(detail)"
        }
    }
}

/// Connects Resonant directly to a user-managed local or self-hosted OpenAI-compatible
/// AI runtime (Ollama, LM Studio, mlx-lm, llama.cpp, or private HTTPS) to clean up
/// meeting transcripts and summaries while preserving the immutable original vault copy.
enum LocalAIMeetingRefiner {

    /// Maximum character count sent per transcript-refinement chunk so long
    /// meetings stay well inside local models' default context windows and
    /// never silently truncate.
    static let maxChunkCharacters = 12_000

    private final class StrictRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = StrictRedirectDelegate()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(
            configuration: config,
            delegate: StrictRedirectDelegate.shared,
            delegateQueue: nil
        )
    }()

    private static let longRunningSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(
            configuration: config,
            delegate: StrictRedirectDelegate.shared,
            delegateQueue: nil
        )
    }()

    private static let loopbackHosts: Set<String> = [
        "localhost",
        "127.0.0.1",
        "::1",
        "[::1]"
    ]

    /// Allows `http` or `https` for loopback hosts (`127.0.0.1`, `localhost`, `::1`),
    /// and requires `https` for any non-loopback host so meeting transcripts are never
    /// transmitted in plaintext over a network. Rejects credential-bearing or query/fragment URLs.
    static func isAllowedEndpointURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.percentEncodedQuery == nil,
              components.fragment == nil,
              components.percentEncodedFragment == nil else {
            return false
        }
        if loopbackHosts.contains(host) {
            return scheme == "http" || scheme == "https"
        }
        return scheme == "https"
    }

    static func isLoopbackEndpointURL(_ rawURL: String) -> Bool {
        guard isAllowedEndpointURL(rawURL) else { return false }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host?.lowercased() else { return false }
        return loopbackHosts.contains(host)
    }

    static func endpointOrigin(of rawURL: String) -> String? {
        guard isAllowedEndpointURL(rawURL) else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else {
            return nil
        }
        let effectivePort = components.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(effectivePort)"
    }

    static func normalizedEndpointIdentity(of rawURL: String) -> String? {
        guard let origin = endpointOrigin(of: rawURL) else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else { return nil }
        var normalizedPath = components.percentEncodedPath
        while normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        return "\(origin)\(normalizedPath)"
    }

    static func normalizedBaseURL(from rawURL: String) -> URL? {
        guard isAllowedEndpointURL(rawURL) else { return nil }
        var trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return URL(string: trimmed)
    }

    static func chatCompletionsURL(from endpointURL: String) -> URL? {
        guard let base = normalizedBaseURL(from: endpointURL) else { return nil }
        let path = base.path
        if path.hasSuffix("/chat/completions") {
            return base
        }
        if path.hasSuffix("/v1") || path.hasSuffix("/openai") {
            return base.appendingPathComponent("chat").appendingPathComponent("completions")
        }
        return base
            .appendingPathComponent("v1")
            .appendingPathComponent("chat")
            .appendingPathComponent("completions")
    }

    static func modelsListURL(from endpointURL: String) -> URL? {
        guard let base = normalizedBaseURL(from: endpointURL) else { return nil }
        let path = base.path
        if path.hasSuffix("/models") {
            return base
        }
        if path.hasSuffix("/chat/completions") {
            var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
            comps?.path = String(path.dropLast("/chat/completions".count)) + "/models"
            return comps?.url
        }
        if path.hasSuffix("/v1") || path.hasSuffix("/openai") {
            return base.appendingPathComponent("models")
        }
        return base.appendingPathComponent("v1").appendingPathComponent("models")
    }

    static func ollamaTagsFallbackURL(from endpointURL: String) -> URL? {
        guard let base = normalizedBaseURL(from: endpointURL),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.path = "/api/tags"
        comps.query = nil
        return comps.url
    }

    static func parseModelsResponseStrict(_ data: Data) -> [String]? {
        struct OpenAIModelsPayload: Decodable {
            struct ModelItem: Decodable { let id: String }
            let data: [ModelItem]?
        }
        struct OllamaTagsPayload: Decodable {
            struct ModelItem: Decodable { let name: String }
            let models: [ModelItem]?
        }

        var ids: [String]?
        if let openAI = try? JSONDecoder().decode(OpenAIModelsPayload.self, from: data),
           let items = openAI.data {
            ids = items.map(\.id)
        } else if let ollama = try? JSONDecoder().decode(OllamaTagsPayload.self, from: data),
                  let items = ollama.models {
            ids = items.map(\.name)
        }

        guard let rawIds = ids else { return nil }
        var seen: Set<String> = []
        var unique: [String] = []
        for raw in rawIds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            unique.append(trimmed)
        }
        return unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func parseModelsResponse(_ data: Data) -> [String] {
        parseModelsResponseStrict(data) ?? []
    }

    /// Splits a markdown transcript into utterance-aligned chunks under `maxCharacters`
    /// so long meetings never overflow a local model's context window.
    static func chunkTranscript(_ transcript: String, maxCharacters: Int = maxChunkCharacters) -> [String] {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return [trimmed] }

        // Split on utterance blocks (blank lines between `**Speaker** (HH:MM:SS)\nText` blocks).
        let blocks = trimmed
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard blocks.count > 1 else { return [trimmed] }

        var chunks: [String] = []
        var current: [String] = []
        var currentLength = 0

        for block in blocks {
            let separatorCost = current.isEmpty ? 0 : 2
            if !current.isEmpty && currentLength + separatorCost + block.count > maxCharacters {
                chunks.append(current.joined(separator: "\n\n"))
                current = [block]
                currentLength = block.count
            } else {
                current.append(block)
                currentLength += separatorCost + block.count
            }
        }
        if !current.isEmpty {
            chunks.append(current.joined(separator: "\n\n"))
        }
        return chunks
    }

    static func buildRefinementPrompts(
        originalTranscript: String,
        attendees: [String],
        speakerAliases: MeetingSpeakerAliasMap = [:],
        liveNotes: String?,
        summaryStyle: MeetingSummaryStyle,
        includeSummary: Bool = true
    ) -> (system: String, user: String) {
        let outputRequirement: String
        if includeSummary {
            outputRequirement = """
            5. Return ONLY a valid JSON object with two string fields:
               - "refined_transcript": the complete cleaned transcript preserving every header line verbatim.
               - "summary": a concise markdown summary following this style: \(summaryStyle.promptInstructions)
            """
        } else {
            outputRequirement = """
            5. Return ONLY a valid JSON object with one string field:
               - "refined_transcript": the complete cleaned transcript chunk preserving every header line verbatim.
            """
        }

        let system = """
        You are a meticulous meeting transcript editor running on the user's own AI compute.
        Your job is to clean up speech-to-text recognition errors in the provided meeting transcript while staying 100% faithful to what was actually said.

        Strict rules:
        1. Copy every utterance header line VERBATIM — including the speaker label, timestamp `(HH:MM:SS)`, and any trailing `<!-- speaker: ... -->` comment. Never invent, renumber, or drop timestamps or speaker comments.
        2. Only fix obvious ASR typos, punctuation, grammar breaks, and technical terminology in the spoken text beneath each header. Do NOT summarize away or omit utterances.
        3. NEVER invent people, companies, decisions, metrics, or topics that are not explicitly stated in the transcript or user notes.
        4. If a speaker's identity is uncertain, keep their existing label — do NOT guess or assign an attendee email/name unless explicitly mapped below.
        \(outputRequirement)
        """

        var userParts: [String] = []
        let normalizedAliases = MeetingSpeakerAliasResolver.normalized(speakerAliases)
        if !normalizedAliases.isEmpty {
            let aliasLines = normalizedAliases
                .sorted { $0.key < $1.key }
                .map { "- \($0.key) -> \($0.value)" }
            userParts.append("Confirmed speaker aliases (reference only — still keep header lines verbatim):\n" + aliasLines.joined(separator: "\n"))
        }
        let cleanAttendees = attendees
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanAttendees.isEmpty {
            userParts.append("Calendar attendees (spelling reference only — do not assume who spoke unless clear):\n- " + cleanAttendees.joined(separator: "\n- "))
        }
        if let notes = liveNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            userParts.append("User's live meeting notes:\n\(notes)")
        }
        userParts.append("Original immutable transcript:\n\(originalTranscript)")
        return (system, userParts.joined(separator: "\n\n---\n\n"))
    }

    static func parseRefinementResponse(
        content: String,
        modelLabel: String
    ) -> LocalAIRefinementResult? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let strippedFence = stripMarkdownCodeFence(trimmed)
        if let jsonData = strippedFence.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            let transcript = (object["refined_transcript"] as? String)
                ?? (object["refinedTranscript"] as? String)
                ?? (object["transcript"] as? String)
            guard let cleanTranscript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cleanTranscript.isEmpty else {
                // Reject JSON objects missing a transcript field rather than saving raw JSON as a transcript.
                return nil
            }
            let rawSummary = (object["summary"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanSummary = (rawSummary?.isEmpty == false) ? rawSummary : nil
            return LocalAIRefinementResult(
                refinedTranscript: cleanTranscript,
                summary: cleanSummary,
                modelLabel: modelLabel
            )
        }

        // Reject broken/partial JSON payloads from falling through as plain transcript text.
        if strippedFence.hasPrefix("{") || strippedFence.hasPrefix("[") {
            return nil
        }

        return LocalAIRefinementResult(
            refinedTranscript: strippedFence,
            summary: nil,
            modelLabel: modelLabel
        )
    }

    /// Guardrail preventing truncated, refused, or malformed model outputs from
    /// replacing a real meeting transcript.
    static func validateRefinedTranscript(
        refined: String,
        against original: String
    ) -> Bool {
        let cleanOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRefined = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRefined.isEmpty else { return false }

        if cleanOriginal.count >= 200 {
            let minimumCharacters = Int(Double(cleanOriginal.count) * 0.55)
            if cleanRefined.count < minimumCharacters {
                return false
            }
        }

        let originalHeaders = extractHeaderSignatures(in: cleanOriginal)
        if !originalHeaders.isEmpty {
            let refinedHeaders = extractHeaderSignatures(in: cleanRefined)
            guard refinedHeaders == originalHeaders else {
                return false
            }
        }

        return true
    }

    private struct HeaderSignature: Equatable {
        let timestamp: String
        let speakerKey: String?
    }

    private static func extractHeaderSignatures(in text: String) -> [HeaderSignature] {
        text.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("**"),
                  let closeBold = line.range(of: "**", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex),
                  let openParen = line.range(of: "(", range: closeBold.upperBound..<line.endIndex),
                  let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex) else {
                return nil
            }
            let timestamp = String(line[openParen.upperBound..<closeParen.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard !timestamp.isEmpty else { return nil }

            var speakerKey: String?
            if let commentStart = line.range(of: "<!-- speaker:", range: closeParen.upperBound..<line.endIndex),
               let commentEnd = line.range(of: "-->", range: commentStart.upperBound..<line.endIndex) {
                let key = String(line[commentStart.upperBound..<commentEnd.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    speakerKey = key
                }
            }
            return HeaderSignature(timestamp: timestamp, speakerKey: speakerKey)
        }
    }

    private static func stripMarkdownCodeFence(_ text: String) -> String {
        guard text.hasPrefix("```") else { return text }
        var lines = text.components(separatedBy: .newlines)
        guard lines.count >= 2 else { return text }
        lines.removeFirst()
        if let last = lines.last, last.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum ConnectionProbeAuth: Sendable {
        case denied
        case allowed(apiKey: String?)
    }

    static func testConnectionAndFetchModels(
        endpointURL: String,
        apiKey: String? = nil,
        session: URLSession? = nil,
        authorizeAndKey: (@Sendable () async -> ConnectionProbeAuth)? = nil
    ) async throws -> [String] {
        guard let modelsURL = modelsListURL(from: endpointURL) else {
            throw LocalAIRefinementError.invalidEndpoint(
                "Use a localhost URL (http://127.0.0.1:...) or an https:// endpoint."
            )
        }

        func resolveAuthorizedKey() async throws -> String? {
            guard let authorizeAndKey else { return apiKey }
            switch await authorizeAndKey() {
            case .denied:
                throw LocalAIRefinementError.invalidEndpoint(
                    "Connection test stopped because privacy or endpoint settings changed."
                )
            case .allowed(let authorizedKey):
                return authorizedKey
            }
        }

        let activeSession = session ?? Self.probeSession
        let firstKey = try await resolveAuthorizedKey()
        let (data, status) = try await performGET(url: modelsURL, apiKey: firstKey, session: activeSession)
        var validOpenAIModels: [String]? = nil
        if (200..<300).contains(status),
           let parsed = parseModelsResponseStrict(data) {
            if !parsed.isEmpty {
                return parsed
            }
            validOpenAIModels = parsed
        }

        if let tagsURL = ollamaTagsFallbackURL(from: endpointURL) {
            let fallbackKey = try await resolveAuthorizedKey()
            if let (tagsData, tagsStatus) = try? await performGET(url: tagsURL, apiKey: fallbackKey, session: activeSession),
               (200..<300).contains(tagsStatus),
               let models = parseModelsResponseStrict(tagsData) {
                return models
            }
        }

        if let validEmpty = validOpenAIModels {
            return validEmpty
        }

        if (200..<300).contains(status) {
            throw LocalAIRefinementError.invalidEndpoint(
                "Server did not return a valid OpenAI or Ollama models payload."
            )
        }

        throw LocalAIRefinementError.httpError(status, AIEngineService.safeHTTPStatusMessage(status: status))
    }

    static func refineMeeting(
        originalTranscript: String,
        attendees: [String],
        speakerAliases: MeetingSpeakerAliasMap = [:],
        liveNotes: String?,
        summaryStyle: MeetingSummaryStyle,
        config: LocalAIRefinementConfig,
        session: URLSession? = nil,
        authorizeDispatch: (@Sendable () async -> Bool)? = nil
    ) async throws -> LocalAIRefinementResult {
        let trimmedTranscript = originalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty else {
            throw LocalAIRefinementError.emptyTranscript
        }

        let trimmedModel = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw LocalAIRefinementError.missingModel
        }

        guard let url = chatCompletionsURL(from: config.endpointURL) else {
            throw LocalAIRefinementError.invalidEndpoint(
                "Use a localhost URL (http://127.0.0.1:...) or an https:// endpoint."
            )
        }

        let effectiveSession = session ?? longRunningSession
        let chunks = chunkTranscript(trimmedTranscript)

        if chunks.count == 1 {
            if let authorizeDispatch, await !authorizeDispatch() {
                throw LocalAIRefinementError.invalidEndpoint(
                    "Local AI refinement stopped because privacy or endpoint settings changed."
                )
            }
            let prompts = buildRefinementPrompts(
                originalTranscript: chunks[0],
                attendees: attendees,
                speakerAliases: speakerAliases,
                liveNotes: liveNotes,
                summaryStyle: summaryStyle,
                includeSummary: true
            )
            let content = try await executeChatCompletion(
                url: url,
                model: trimmedModel,
                apiKey: config.apiKey,
                systemPrompt: prompts.system,
                userPrompt: prompts.user,
                session: effectiveSession
            )
            guard let parsed = parseRefinementResponse(content: content, modelLabel: config.displayModelLabel) else {
                throw LocalAIRefinementError.emptyResponse
            }
            guard validateRefinedTranscript(refined: parsed.refinedTranscript, against: chunks[0]) else {
                throw LocalAIRefinementError.incompleteOutput
            }
            return parsed
        }

        // Long meeting path: refine each utterance-aligned chunk independently so
        // local models never exceed context limits or time out on a single giant reply.
        var refinedChunks: [String] = []
        for chunk in chunks {
            if let authorizeDispatch, await !authorizeDispatch() {
                throw LocalAIRefinementError.invalidEndpoint(
                    "Local AI refinement stopped because privacy or endpoint settings changed."
                )
            }
            let prompts = buildRefinementPrompts(
                originalTranscript: chunk,
                attendees: attendees,
                speakerAliases: speakerAliases,
                liveNotes: liveNotes,
                summaryStyle: summaryStyle,
                includeSummary: false
            )
            let content = try await executeChatCompletion(
                url: url,
                model: trimmedModel,
                apiKey: config.apiKey,
                systemPrompt: prompts.system,
                userPrompt: prompts.user,
                session: effectiveSession
            )
            guard let parsed = parseRefinementResponse(content: content, modelLabel: config.displayModelLabel) else {
                throw LocalAIRefinementError.emptyResponse
            }
            guard validateRefinedTranscript(refined: parsed.refinedTranscript, against: chunk) else {
                throw LocalAIRefinementError.incompleteOutput
            }
            refinedChunks.append(parsed.refinedTranscript)
        }

        let combinedTranscript = refinedChunks.joined(separator: "\n\n")
        // Keep the existing full-meeting summary on multi-chunk meetings rather than
        // overwriting it with a summary built from only a truncated prefix.
        return LocalAIRefinementResult(
            refinedTranscript: combinedTranscript,
            summary: nil,
            modelLabel: config.displayModelLabel
        )
    }

    private static func executeChatCompletion(
        url: URL,
        model: String,
        apiKey: String?,
        systemPrompt: String,
        userPrompt: String,
        session: URLSession
    ) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LocalAIRefinementError.networkError(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw LocalAIRefinementError.httpError(status, String(body.prefix(240)))
        }

        struct ChatCompletionResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String?
                }
                let message: Message?
                let finishReason: String?

                enum CodingKeys: String, CodingKey {
                    case message
                    case finishReason = "finish_reason"
                }
            }
            let choices: [Choice]?
        }

        guard let decoded = try? JSONDecoder().decode(ChatCompletionResponse.self, from: data),
              let firstChoice = decoded.choices?.first else {
            throw LocalAIRefinementError.emptyResponse
        }

        if firstChoice.finishReason?.lowercased() == "length" {
            throw LocalAIRefinementError.truncatedResponse
        }

        guard let content = firstChoice.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !content.isEmpty else {
            throw LocalAIRefinementError.emptyResponse
        }
        return content
    }

    private static func performGET(
        url: URL,
        apiKey: String?,
        session: URLSession
    ) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw LocalAIRefinementError.networkError(error.localizedDescription)
        }
    }
}
