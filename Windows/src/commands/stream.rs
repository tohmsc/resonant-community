use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandStreamEvent {
    Step(String),
    Delta(String),
    Reply(String),
    Error(String),
    Done,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SingleResponseOutcome {
    Reply(String),
    AsyncAck(Option<String>),
    Error(String),
    Empty,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandStreamSummary {
    pub ok: bool,
    pub status_code: Option<u16>,
    pub latency_ms: u64,
    pub message: String,
    pub reply_text: Option<String>,
    pub steps: Vec<String>,
    pub is_async_ack: bool,
}

pub fn scrub_credentials(text: &str, secrets: &[&str]) -> String {
    if text.is_empty() || secrets.is_empty() {
        return text.to_string();
    }
    let mut candidates: Vec<String> = Vec::new();
    for raw in secrets {
        if raw.len() >= 6 && !candidates.iter().any(|c| c == raw) {
            candidates.push((*raw).to_string());
        }
        let trimmed = raw.trim();
        if trimmed.len() >= 6 && !candidates.iter().any(|c| c == trimmed) {
            candidates.push(trimmed.to_string());
        }
    }
    candidates.sort_by_key(|s| std::cmp::Reverse(s.len()));

    let mut out = text.to_string();
    for secret in candidates {
        if out.contains(&secret) {
            out = out.replace(&secret, "[redacted]");
        }
    }
    out
}

pub fn normalize_step_note(raw: &str) -> Option<String> {
    let collapsed = raw
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let trimmed = collapsed.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.chars().count() <= 96 {
        return Some(trimmed.to_string());
    }
    let clipped: String = trimmed.chars().take(95).collect();
    Some(format!("{}…", clipped.trim_end()))
}

pub struct CommandStreamParser {
    line_buf: String,
    pending_bytes: Vec<u8>,
    current_event: Option<String>,
    data_lines: Vec<String>,
}

impl Default for CommandStreamParser {
    fn default() -> Self {
        Self::new()
    }
}

impl CommandStreamParser {
    pub fn new() -> Self {
        Self {
            line_buf: String::new(),
            pending_bytes: Vec::new(),
            current_event: None,
            data_lines: Vec::new(),
        }
    }

    pub fn feed_bytes(&mut self, chunk: &[u8]) -> Vec<CommandStreamEvent> {
        if chunk.is_empty() {
            return Vec::new();
        }
        self.pending_bytes.extend_from_slice(chunk);
        let text = match std::str::from_utf8(&self.pending_bytes) {
            Ok(valid) => {
                let s = valid.to_string();
                self.pending_bytes.clear();
                s
            }
            Err(err) => {
                let valid_up_to = err.valid_up_to();
                let s = std::str::from_utf8(&self.pending_bytes[..valid_up_to])
                    .unwrap_or("")
                    .to_string();
                let rem = match err.error_len() {
                    Some(bad_len) => self.pending_bytes[valid_up_to + bad_len..].to_vec(),
                    None => self.pending_bytes[valid_up_to..].to_vec(),
                };
                self.pending_bytes = rem;
                s
            }
        };
        self.feed_str(&text)
    }

    pub fn feed_str(&mut self, text: &str) -> Vec<CommandStreamEvent> {
        let mut events = Vec::new();
        if text.is_empty() {
            return events;
        }
        self.line_buf.push_str(text);

        while let Some(pos) = self.line_buf.find('\n') {
            let mut line = self.line_buf[..pos].to_string();
            self.line_buf.drain(..=pos);
            if line.ends_with('\r') {
                line.pop();
            }
            self.process_line(&line, &mut events);
        }
        events
    }

    pub fn finish(&mut self) -> Vec<CommandStreamEvent> {
        let mut events = Vec::new();
        if !self.pending_bytes.is_empty() {
            let lossy = String::from_utf8_lossy(&self.pending_bytes).into_owned();
            self.pending_bytes.clear();
            self.line_buf.push_str(&lossy);
        }
        if !self.line_buf.is_empty() {
            let mut trailing = std::mem::take(&mut self.line_buf);
            if trailing.ends_with('\r') {
                trailing.pop();
            }
            self.process_line(&trailing, &mut events);
        }
        self.flush_sse_frame(&mut events);
        events
    }

    fn process_line(&mut self, line: &str, out: &mut Vec<CommandStreamEvent>) {
        let trimmed_end = line.trim_end();
        if trimmed_end.is_empty() {
            self.flush_sse_frame(out);
            return;
        }
        if trimmed_end.starts_with(':') {
            return;
        }
        if let Some(ev) = trimmed_end.strip_prefix("event:") {
            self.current_event = Some(ev.trim().to_string());
            return;
        }
        if let Some(data) = trimmed_end.strip_prefix("data:") {
            self.data_lines.push(data.trim_start().to_string());
            return;
        }
        if trimmed_end.starts_with("id:") || trimmed_end.starts_with("retry:") {
            return;
        }

        // NDJSON line (not SSE-prefixed)
        if !self.data_lines.is_empty() {
            self.flush_sse_frame(out);
        }
        let trimmed = trimmed_end.trim();
        if trimmed == "[DONE]" {
            out.push(CommandStreamEvent::Done);
        } else if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            out.extend(parse_json_event(None, &val));
        }
    }

    fn flush_sse_frame(&mut self, out: &mut Vec<CommandStreamEvent>) {
        let event_name = self.current_event.take();
        if self.data_lines.is_empty() {
            return;
        }
        let joined = self.data_lines.join("\n");
        self.data_lines.clear();
        let trimmed = joined.trim();
        if trimmed.is_empty() {
            return;
        }
        if trimmed == "[DONE]" {
            out.push(CommandStreamEvent::Done);
            return;
        }
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            out.extend(parse_json_event(event_name.as_deref(), &val));
        } else if trimmed.contains('\n')
            && trimmed.lines().map(str::trim).filter(|l| !l.is_empty()).all(|l| {
                l == "[DONE]" || serde_json::from_str::<Value>(l).is_ok()
            })
        {
            for sub in trimmed.lines().map(str::trim).filter(|l| !l.is_empty()) {
                if sub == "[DONE]" {
                    out.push(CommandStreamEvent::Done);
                } else if let Ok(val) = serde_json::from_str::<Value>(sub) {
                    out.extend(parse_json_event(event_name.as_deref(), &val));
                }
            }
        } else {
            match event_name.as_deref().map(str::to_ascii_lowercase).as_deref() {
                Some("step" | "status" | "progress" | "note" | "thinking") => {
                    if let Some(note) = normalize_step_note(trimmed) {
                        out.push(CommandStreamEvent::Step(note));
                    }
                }
                Some("done" | "reply" | "result" | "final") => {
                    out.push(CommandStreamEvent::Reply(trimmed.to_string()));
                    out.push(CommandStreamEvent::Done);
                }
                Some("error") => {
                    out.push(CommandStreamEvent::Error(trimmed.to_string()));
                }
                _ => {
                    out.push(CommandStreamEvent::Delta(trimmed.to_string()));
                }
            }
        }
    }
}

fn non_empty_str<'a>(val: Option<&'a Value>) -> Option<&'a str> {
    val.and_then(Value::as_str).filter(|s| !s.trim().is_empty())
}

fn first_str<'a>(obj: &'a serde_json::Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    for k in keys {
        if let Some(s) = non_empty_str(obj.get(*k)) {
            return Some(s);
        }
    }
    None
}

pub fn parse_json_event(event_name: Option<&str>, value: &Value) -> Vec<CommandStreamEvent> {
    let Some(obj) = value.as_object() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let kind = non_empty_str(obj.get("type"))
        .or_else(|| non_empty_str(obj.get("event")))
        .or_else(|| non_empty_str(obj.get("kind")))
        .or(event_name)
        .map(|s| s.trim().to_ascii_lowercase());

    // 1. Anthropic SSE shapes
    if let Some(ref k) = kind {
        if k == "content_block_start" {
            if let Some(cb) = obj.get("content_block").and_then(Value::as_object) {
                let ctype = cb.get("type").and_then(Value::as_str).unwrap_or("");
                if ctype == "tool_use" {
                    let tool_name = cb
                        .get("name")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("tool");
                    if let Some(note) = normalize_step_note(&format!("Using {tool_name}…")) {
                        out.push(CommandStreamEvent::Step(note));
                    }
                    return out;
                }
                if ctype == "thinking" {
                    out.push(CommandStreamEvent::Step("Thinking…".to_string()));
                    return out;
                }
            }
        }
        if k == "content_block_delta" {
            if let Some(delta) = obj.get("delta").and_then(Value::as_object) {
                let dtype = delta.get("type").and_then(Value::as_str).unwrap_or("");
                if dtype == "text_delta" {
                    if let Some(t) = non_empty_str(delta.get("text")) {
                        out.push(CommandStreamEvent::Delta(t.to_string()));
                        return out;
                    }
                }
                if dtype == "thinking_delta" {
                    if let Some(t) = non_empty_str(delta.get("thinking")) {
                        if let Some(note) = normalize_step_note(t) {
                            out.push(CommandStreamEvent::Step(note));
                        }
                        return out;
                    }
                }
            }
        }
        if k == "message_stop" {
            out.push(CommandStreamEvent::Done);
            return out;
        }
    }

    // 2. OpenAI chat completion chunk or non-stream response
    if let Some(choice) = obj
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
        .and_then(Value::as_object)
    {
        if let Some(delta) = choice.get("delta").and_then(Value::as_object) {
            if let Some(tool_name) = delta
                .get("tool_calls")
                .and_then(Value::as_array)
                .and_then(|a| a.first())
                .and_then(|tc| tc.get("function"))
                .and_then(|f| f.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if let Some(note) = normalize_step_note(&format!("Using {tool_name}…")) {
                    out.push(CommandStreamEvent::Step(note));
                }
            }
            if let Some(reasoning) = first_str(delta, &["reasoning_content", "reasoning"]) {
                if let Some(note) = normalize_step_note(reasoning) {
                    out.push(CommandStreamEvent::Step(note));
                }
            }
            if let Some(content) = delta.get("content").and_then(Value::as_str) {
                if !content.is_empty() {
                    out.push(CommandStreamEvent::Delta(content.to_string()));
                }
            }
        } else if let Some(msg_content) = choice
            .get("message")
            .and_then(Value::as_object)
            .and_then(|m| non_empty_str(m.get("content")))
        {
            out.push(CommandStreamEvent::Reply(msg_content.to_string()));
        }

        if choice.get("finish_reason").and_then(Value::as_str) == Some("stop") {
            out.push(CommandStreamEvent::Done);
        }
        if !out.is_empty() {
            return out;
        }
    }

    // 3. Resonant native / generic streaming events
    match kind.as_deref() {
        Some("step" | "status" | "progress" | "note" | "thinking" | "tool" | "tool_start" | "tool_call" | "tool_use") => {
            if let Some(raw_note) = first_str(obj, &["note", "text", "message", "status", "label", "detail"]) {
                if let Some(note) = normalize_step_note(raw_note) {
                    out.push(CommandStreamEvent::Step(note));
                }
            } else if let Some(tool) = first_str(obj, &["tool", "name"])
                .or_else(|| obj.get("function").and_then(|f| f.get("name")).and_then(Value::as_str))
            {
                if let Some(note) = normalize_step_note(&format!("Using {tool}…")) {
                    out.push(CommandStreamEvent::Step(note));
                }
            }
        }
        Some("delta" | "chunk" | "token" | "text_delta" | "response.output_text.delta") => {
            if let Some(raw) = obj
                .get("delta")
                .and_then(|d| d.as_str().or_else(|| d.get("text").and_then(Value::as_str)))
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    for k in ["text", "content", "token", "chunk"] {
                        if let Some(s) = obj.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()) {
                            return Some(s);
                        }
                    }
                    None
                })
            {
                out.push(CommandStreamEvent::Delta(raw.to_string()));
            }
        }
        Some("done" | "reply" | "result" | "final" | "completed" | "response.completed") => {
            if let Some(reply) = first_str(obj, &["reply", "answer", "output", "response", "text", "content", "message", "result"]) {
                out.push(CommandStreamEvent::Reply(reply.trim().to_string()));
            }
            out.push(CommandStreamEvent::Done);
        }
        Some("error" | "failed") => {
            let err = obj
                .get("error")
                .and_then(|e| e.as_str().or_else(|| e.get("message").and_then(Value::as_str)))
                .or_else(|| first_str(obj, &["message", "detail"]))
                .unwrap_or("Command failed.");
            out.push(CommandStreamEvent::Error(err.trim().to_string()));
        }
        _ => {
            if let Some(reply) = first_str(obj, &["reply", "answer", "output", "response"]) {
                out.push(CommandStreamEvent::Reply(reply.trim().to_string()));
                out.push(CommandStreamEvent::Done);
            } else if let Some(step) = first_str(obj, &["step", "note", "status"]) {
                if let Some(note) = normalize_step_note(step) {
                    out.push(CommandStreamEvent::Step(note));
                }
            } else if let Some(delta) = first_str(obj, &["text", "content", "message"]) {
                out.push(CommandStreamEvent::Delta(delta.to_string()));
            }
        }
    }

    out
}

pub fn parse_single_response(
    content_type: &str,
    body: &[u8],
    secrets: &[&str],
) -> SingleResponseOutcome {
    if body.is_empty() {
        return SingleResponseOutcome::Empty;
    }
    let ct_lower = content_type.to_ascii_lowercase();
    let raw_text = match std::str::from_utf8(body) {
        Ok(s) => s,
        Err(_) => return SingleResponseOutcome::Empty,
    };
    let trimmed = raw_text.trim();
    if trimmed.is_empty() {
        return SingleResponseOutcome::Empty;
    }
    let lower_head: String = trimmed.chars().take(64).collect::<String>().to_ascii_lowercase();
    if ct_lower.contains("text/html")
        || lower_head.starts_with("<!doctype")
        || lower_head.starts_with("<html")
    {
        return SingleResponseOutcome::Empty;
    }

    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(trimmed) {
        if let Some(err_str) = map
            .get("error")
            .and_then(|e| e.as_str().or_else(|| e.get("message").and_then(Value::as_str)))
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return SingleResponseOutcome::Error(scrub_credentials(err_str, secrets));
        }
        if map.get("ok").and_then(Value::as_bool) == Some(false) {
            if let Some(msg) = first_str(&map, &["message", "detail"]) {
                return SingleResponseOutcome::Error(scrub_credentials(msg.trim(), secrets));
            }
        }

        if let Some(choice_msg) = map
            .get("choices")
            .and_then(Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(|c| c.get("message"))
            .and_then(|m| m.get("content"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return SingleResponseOutcome::Reply(scrub_credentials(choice_msg, secrets));
        }

        if let Some(anthropic_text) = map
            .get("content")
            .and_then(Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(|b| b.get("text"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return SingleResponseOutcome::Reply(scrub_credentials(anthropic_text, secrets));
        }

        let has_run_id = first_str(
            &map,
            &[
                "id",
                "runId",
                "run_id",
                "jobId",
                "job_id",
                "taskId",
                "task_id",
                "executionId",
                "execution_id",
                "automationRunId",
                "requestId",
                "request_id",
            ],
        )
        .is_some();
        let status_lower = map
            .get("status")
            .and_then(Value::as_str)
            .map(|s| s.trim().to_ascii_lowercase());
        let is_ack_status = status_lower.as_deref().is_some_and(|s| {
            matches!(
                s,
                "queued"
                    | "accepted"
                    | "started"
                    | "running"
                    | "pending"
                    | "ok"
                    | "triggered"
                    | "received"
                    | "dispatched"
                    | "success"
                    | "succeeded"
                    | "scheduled"
            )
        });
        let is_ok_only = map.get("ok").and_then(Value::as_bool) == Some(true)
            || map.get("success").and_then(Value::as_bool) == Some(true)
            || map.get("accepted").and_then(Value::as_bool) == Some(true)
            || map.get("triggered").and_then(Value::as_bool) == Some(true);

        if let Some(reply) = first_str(
            &map,
            &["reply", "answer", "output", "response", "result", "text", "content"],
        ) {
            return SingleResponseOutcome::Reply(scrub_credentials(reply.trim(), secrets));
        }

        if let Some(msg) = first_str(&map, &["message"]) {
            let msg_lower = msg.trim().to_ascii_lowercase();
            let is_trivial_ack_msg = matches!(
                msg_lower.as_str(),
                "ok" | "ok."
                    | "queued"
                    | "accepted"
                    | "accepted."
                    | "started"
                    | "received"
                    | "dispatched"
                    | "pending"
                    | "triggered"
                    | "success"
                    | "webhook received"
            );
            if is_trivial_ack_msg {
                return SingleResponseOutcome::AsyncAck(None);
            }
            return SingleResponseOutcome::Reply(scrub_credentials(msg.trim(), secrets));
        }

        if has_run_id || is_ack_status || is_ok_only {
            let detail = first_str(&map, &["detail", "status"])
                .map(|s| scrub_credentials(s.trim(), secrets));
            return SingleResponseOutcome::AsyncAck(detail);
        }

        return SingleResponseOutcome::Empty;
    }

    let trimmed_lower = trimmed.to_ascii_lowercase();
    if matches!(
        trimmed_lower.as_str(),
        "ok" | "ok."
            | "200 ok"
            | "accepted"
            | "accepted."
            | "queued"
            | "received"
            | "triggered"
            | "success"
            | "started"
            | "dispatched"
    ) {
        return SingleResponseOutcome::AsyncAck(None);
    }

    SingleResponseOutcome::Reply(scrub_credentials(trimmed, secrets))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_sse_steps_deltas_and_done() {
        let mut p = CommandStreamParser::new();
        let mut evs = p.feed_bytes(
            b"event: step\ndata: {\"note\":\"Searching inbox...\"}\n\ndata: {\"type\":\"delta\",\"delta\":\"Hello \"}\n",
        );
        evs.extend(p.feed_bytes(b"data: {\"type\":\"delta\",\"delta\":\"world\"}\n\ndata: {\"type\":\"done\",\"reply\":\"Hello world\"}\n\ndata: [DONE]\n\n"));
        evs.extend(p.finish());

        assert_eq!(
            evs,
            vec![
                CommandStreamEvent::Step("Searching inbox...".into()),
                CommandStreamEvent::Delta("Hello ".into()),
                CommandStreamEvent::Delta("world".into()),
                CommandStreamEvent::Reply("Hello world".into()),
                CommandStreamEvent::Done,
                CommandStreamEvent::Done,
            ]
        );
    }

    #[test]
    fn parses_ndjson_openai_and_anthropic_events() {
        let mut p = CommandStreamParser::new();
        let evs = p.feed_str(concat!(
            "{\"type\":\"step\",\"tool\":\"calendar_lookup\"}\n",
            "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"function\":{\"name\":\"search_docs\"}}]}}]}\n",
            "{\"choices\":[{\"delta\":{\"content\":\"Found it\"}}]}\n",
            "{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"name\":\"linear_list\"}}\n",
            "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"!\"}}\n",
            "{\"type\":\"message_stop\"}\n"
        ));
        assert_eq!(
            evs,
            vec![
                CommandStreamEvent::Step("Using calendar_lookup…".into()),
                CommandStreamEvent::Step("Using search_docs…".into()),
                CommandStreamEvent::Delta("Found it".into()),
                CommandStreamEvent::Step("Using linear_list…".into()),
                CommandStreamEvent::Delta("!".into()),
                CommandStreamEvent::Done,
            ]
        );
    }

    #[test]
    fn recognizes_async_acks_single_replies_html_and_scrubs_secrets() {
        let ack = parse_single_response(
            "application/json",
            br#"{"ok":true,"runId":"run-123"}"#,
            &["sk-super-secret-1234"],
        );
        assert_eq!(ack, SingleResponseOutcome::AsyncAck(None));

        let ack_with_msg = parse_single_response(
            "application/json",
            br#"{"ok":true,"runId":"run-456","message":"queued"}"#,
            &[],
        );
        assert_eq!(ack_with_msg, SingleResponseOutcome::AsyncAck(None));

        let reply = parse_single_response(
            "application/json",
            br#"{"reply":"Used token sk-super-secret-1234 to deploy."}"#,
            &["sk-super-secret-1234"],
        );
        assert_eq!(
            reply,
            SingleResponseOutcome::Reply("Used token [redacted] to deploy.".into())
        );

        let html = parse_single_response(
            "text/html; charset=utf-8",
            b"<!doctype html><html><body>Login</body></html>",
            &[],
        );
        assert_eq!(html, SingleResponseOutcome::Empty);

        let plain = parse_single_response(
            "text/plain",
            b"Done deploying build 42.",
            &[],
        );
        assert_eq!(
            plain,
            SingleResponseOutcome::Reply("Done deploying build 42.".into())
        );
    }
}
