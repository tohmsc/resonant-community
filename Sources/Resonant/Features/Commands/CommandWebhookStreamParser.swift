import Foundation

enum CommandStreamEvent: Equatable, Sendable {
    case step(String)
    case delta(String)
    case reply(String)
    case error(String)
    case done
}

enum SingleResponseOutcome: Equatable, Sendable {
    case reply(String)
    case asyncAck(String?)
    case error(String)
    case empty
}

struct CommandStreamSummary: Sendable {
    let ok: Bool
    let statusCode: Int?
    let latencyMs: Int
    let message: String
    let replyText: String?
    let steps: [String]
    let isAsyncAck: Bool
}

enum CommandWebhookStreamParserHelper {
    static let maxStepNoteChars = 96

    static func scrubCredentials(_ text: String, secrets: [String]) -> String {
        var result = text
        for rawSecret in secrets {
            let trimmed = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 6 else { continue }
            result = result.replacingOccurrences(of: trimmed, with: "[redacted]")
        }
        return result
    }

    static func normalizeStepNote(_ raw: String) -> String? {
        let collapsed = raw
            .replacingOccurrences(of: "```", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxStepNoteChars {
            return collapsed
        }
        let prefix = String(collapsed.prefix(maxStepNoteChars - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(prefix)…"
    }

    private static func firstString(in map: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let str = map[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return str
                }
            }
        }
        return nil
    }

    static func parseJSONEvent(eventName: String?, json: Any) -> [CommandStreamEvent] {
        guard let map = json as? [String: Any] else {
            return []
        }

        // 1. OpenAI chat completion delta / chunk
        if let choices = map["choices"] as? [[String: Any]], let choice = choices.first {
            var events: [CommandStreamEvent] = []
            if let delta = choice["delta"] as? [String: Any] {
                if let toolCalls = delta["tool_calls"] as? [[String: Any]],
                   let fn = toolCalls.first?["function"] as? [String: Any],
                   let fnName = fn["name"] as? String {
                    let trimmed = fnName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        events.append(.step("Using \(trimmed)…"))
                    }
                }
                if let reasoning = firstString(in: delta, keys: ["reasoning_content", "reasoning"]),
                   !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    events.append(.step("Thinking…"))
                }
                if let content = delta["content"] as? String, !content.isEmpty {
                    events.append(.delta(content))
                }
            } else if let msg = choice["message"] as? [String: Any],
                      let content = msg["content"] as? String {
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    events.append(.reply(trimmed))
                }
            }
            if !events.isEmpty {
                return events
            }
        }

        // 2. Anthropic SSE frames
        if let kind = (map["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if kind == "content_block_start",
               let block = map["content_block"] as? [String: Any],
               let blockType = (block["type"] as? String)?.lowercased(),
               blockType == "tool_use" {
                let name = (block["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "tool"
                return [.step("Using \(name.isEmpty ? "tool" : name)…")]
            }
            if kind == "content_block_delta",
               let delta = map["delta"] as? [String: Any],
               let text = delta["text"] as? String, !text.isEmpty {
                return [.delta(text)]
            }
            if kind == "message_stop" {
                return [.done]
            }
            if kind == "error" {
                let errMap = map["error"] as? [String: Any]
                let errMsg = firstString(in: errMap ?? [:], keys: ["message"])
                    ?? firstString(in: map, keys: ["message", "detail"])
                    ?? "Webhook returned an error."
                return [.error(errMsg)]
            }
        }

        // 3. Resonant / generic event envelope
        let evType = firstString(in: map, keys: ["type", "event"])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            ?? eventName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let evType {
            switch evType {
            case "error", "failed":
                let errMap = map["error"] as? [String: Any]
                let msg = (map["error"] as? String)
                    ?? (errMap?["message"] as? String)
                    ?? firstString(in: map, keys: ["message", "detail"])
                    ?? "Agent reported an error."
                return [.error(msg)]
            case "done", "completed", "complete", "reply", "final":
                if let reply = firstString(in: map, keys: ["reply", "answer", "output", "response", "result", "text", "content", "message"]) {
                    return [.reply(reply), .done]
                }
                return [.done]
            case "delta", "chunk", "token", "text":
                if let d = (map["delta"] as? String) ?? (map["text"] as? String) ?? (map["content"] as? String),
                   !d.isEmpty {
                    return [.delta(d)]
                }
            case "step", "status", "progress", "note", "thinking", "tool":
                if let note = firstString(in: map, keys: ["note", "status", "text", "message", "title"]) {
                    return [.step(note)]
                }
                if let tool = firstString(in: map, keys: ["tool", "toolName"]) {
                    return [.step("Using \(tool)…")]
                }
            default:
                break
            }
        }

        // 4. Fallback field inspection
        if let errStr = (map["error"] as? String) ?? ((map["error"] as? [String: Any])?["message"] as? String) {
            let trimmed = errStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return [.error(trimmed)]
            }
        }
        if let note = firstString(in: map, keys: ["note", "status", "phase"]) {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if !trimmed.isEmpty && !["ok", "queued", "accepted", "started"].contains(lower) {
                return [.step(trimmed)]
            }
        }
        if let tool = firstString(in: map, keys: ["tool", "toolName"]) {
            return [.step("Using \(tool)…")]
        }
        if let d = map["delta"] as? String, !d.isEmpty {
            return [.delta(d)]
        }
        if let r = firstString(in: map, keys: ["reply", "answer", "output", "response", "result"]) {
            return [.reply(r)]
        }
        if (map["done"] as? Bool) == true {
            return [.done]
        }
        return []
    }

    static func parseSingleResponse(
        contentType: String?,
        body: Data,
        secrets: [String]
    ) -> SingleResponseOutcome {
        let ctLower = (contentType ?? "").lowercased()
        guard let rawText = String(data: body, encoding: .utf8) else {
            return .empty
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .empty
        }
        let lowerHead = String(trimmed.prefix(64)).lowercased()
        if ctLower.contains("text/html") || lowerHead.hasPrefix("<!doctype") || lowerHead.hasPrefix("<html") {
            return .empty
        }

        if let data = trimmed.data(using: .utf8),
           let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let errStr = (map["error"] as? String) ?? ((map["error"] as? [String: Any])?["message"] as? String) {
                let clean = errStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return .error(scrubCredentials(clean, secrets: secrets))
                }
            }
            if (map["ok"] as? Bool) == false,
               let msg = firstString(in: map, keys: ["message", "detail"]) {
                return .error(scrubCredentials(msg.trimmingCharacters(in: .whitespacesAndNewlines), secrets: secrets))
            }

            if let choices = map["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String {
                let clean = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return .reply(scrubCredentials(clean, secrets: secrets))
                }
            }

            if let blocks = map["content"] as? [[String: Any]],
               let text = blocks.first?["text"] as? String {
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return .reply(scrubCredentials(clean, secrets: secrets))
                }
            }

            let hasRunId = firstString(in: map, keys: [
                "id", "runId", "run_id", "jobId", "job_id", "taskId", "task_id",
                "executionId", "execution_id", "automationRunId", "requestId", "request_id"
            ]) != nil
            let statusLower = (map["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isAckStatus = statusLower.map {
                [
                    "queued", "accepted", "started", "running", "pending",
                    "ok", "triggered", "received", "dispatched", "success", "succeeded", "scheduled"
                ].contains($0)
            } ?? false
            let isOkOnly = (map["ok"] as? Bool) == true
                || (map["success"] as? Bool) == true
                || (map["accepted"] as? Bool) == true
                || (map["triggered"] as? Bool) == true

            if let reply = firstString(in: map, keys: ["reply", "answer", "output", "response", "result", "text", "content"]) {
                return .reply(scrubCredentials(reply.trimmingCharacters(in: .whitespacesAndNewlines), secrets: secrets))
            }

            if let msg = firstString(in: map, keys: ["message"]) {
                let clean = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                let msgLower = clean.lowercased()
                let isTrivialAck = [
                    "ok", "ok.", "queued", "accepted", "accepted.", "started",
                    "received", "dispatched", "pending", "triggered", "success", "webhook received"
                ].contains(msgLower)
                if isTrivialAck {
                    return .asyncAck(nil)
                }
                return .reply(scrubCredentials(clean, secrets: secrets))
            }

            if hasRunId || isAckStatus || isOkOnly {
                let detail = firstString(in: map, keys: ["detail", "status"])
                    .map { scrubCredentials($0.trimmingCharacters(in: .whitespacesAndNewlines), secrets: secrets) }
                return .asyncAck(detail)
            }

            return .empty
        }

        let plainAckWords: Set<String> = [
            "ok", "ok.", "200 ok", "accepted", "accepted.", "queued",
            "received", "triggered", "success", "started", "dispatched"
        ]
        if plainAckWords.contains(trimmed.lowercased()) {
            return .asyncAck(nil)
        }
        return .reply(scrubCredentials(trimmed, secrets: secrets))
    }
}

struct CommandWebhookStreamParser: Sendable {
    private var lineBuffer = Data()
    private var currentEvent: String?
    private var sseDataLines: [String] = []

    mutating func feed(_ chunk: Data) -> [CommandStreamEvent] {
        guard !chunk.isEmpty else { return [] }
        lineBuffer.append(chunk)
        var events: [CommandStreamEvent] = []
        while let newlineIndex = lineBuffer.firstIndex(of: 0x0A) {
            var lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<newlineIndex)
            lineBuffer.removeSubrange(lineBuffer.startIndex...newlineIndex)
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            let line = String(decoding: lineData, as: UTF8.self)
            processLine(line, into: &events)
        }
        return events
    }

    mutating func finish() -> [CommandStreamEvent] {
        var events: [CommandStreamEvent] = []
        if !lineBuffer.isEmpty {
            if lineBuffer.last == 0x0D {
                lineBuffer.removeLast()
            }
            let line = String(decoding: lineBuffer, as: UTF8.self)
            lineBuffer.removeAll(keepingCapacity: false)
            processLine(line, into: &events)
        }
        flushSSEBlock(into: &events)
        return events
    }

    private mutating func processLine(_ line: String, into events: inout [CommandStreamEvent]) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            flushSSEBlock(into: &events)
            return
        }
        if trimmed.hasPrefix(":") {
            return
        }
        if trimmed.hasPrefix("event:") {
            let val = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            currentEvent = val.isEmpty ? nil : val
            return
        }
        if trimmed.hasPrefix("data:") {
            let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            sseDataLines.append(payload)
            return
        }
        if trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:") {
            return
        }

        // Plain line / NDJSON
        flushSSEBlock(into: &events)
        Self.decodePayload(trimmed, eventName: currentEvent, into: &events)
        currentEvent = nil
    }

    private mutating func flushSSEBlock(into events: inout [CommandStreamEvent]) {
        guard !sseDataLines.isEmpty else {
            currentEvent = nil
            return
        }
        let joined = sseDataLines.joined(separator: "\n")
        sseDataLines.removeAll(keepingCapacity: true)
        let evName = currentEvent
        currentEvent = nil
        Self.decodePayload(joined, eventName: evName, into: &events)
    }

    private static func decodePayload(
        _ raw: String,
        eventName: String?,
        into events: inout [CommandStreamEvent]
    ) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed == "[DONE]" {
            events.append(.done)
            return
        }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            events.append(contentsOf: CommandWebhookStreamParserHelper.parseJSONEvent(eventName: eventName, json: json))
            return
        }
        if trimmed.contains("\n") {
            let subLines = trimmed
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let allJSONOrDone = !subLines.isEmpty && subLines.allSatisfy { sub in
                if sub == "[DONE]" { return true }
                guard let d = sub.data(using: .utf8) else { return false }
                return (try? JSONSerialization.jsonObject(with: d)) != nil
            }
            if allJSONOrDone {
                for sub in subLines {
                    decodePayload(sub, eventName: eventName, into: &events)
                }
                return
            }
        }
        if let eventName {
            let lower = eventName.lowercased()
            if lower == "done" {
                events.append(.done)
            } else if lower == "error" {
                events.append(.error(trimmed))
            } else {
                events.append(.step(trimmed))
            }
        }
    }
}
