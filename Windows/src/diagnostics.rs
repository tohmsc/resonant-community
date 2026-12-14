use std::collections::VecDeque;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, Duration as ChronoDuration, NaiveDateTime, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tracing::warn;
use tracing_subscriber::EnvFilter;
use uuid::Uuid;

use crate::app_state::AppState;
use crate::settings::PersistedSettings;
use crate::win32::window_chrome::windows_os_version_string;

pub const DEFAULT_SUPPORT_SERVER_URL: &str = "https://www.onresonant.com";
pub const MAX_ATTACHMENT_UTF8_BYTES: usize = 200_000;
pub const SUPPORT_LOG_WINDOW_MINUTES: i64 = 30;
pub const SUPPORT_LOG_MAX_LINES: usize = 1_500;

const MAX_LOG_FILE_TAIL_BYTES: u64 = 2 * 1024 * 1024;
const MAX_PENDING_LOG_LINE_BYTES: usize = 64 * 1024;
const REDACTED: &str = "[REDACTED]";

pub const BUILTIN_SCRUB_KEYS: &[&str] = &[
    "commandwebhooksecret",
    "command_webhook_secret",
    "x-resonant-signature",
    "webhook_secret",
    "webhooksecret",
    "refresh_token",
    "refreshtoken",
    "access_token",
    "accesstoken",
    "authorization",
    "set-cookie",
    "x-api-key",
    "id_token",
    "idtoken",
    "password",
    "api_key",
    "apikey",
    "secret",
    "cookie",
    "token",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SupportRequestPayload {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub severity: Option<String>,
    pub message: String,
    pub source: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub macos_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostics_filename: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostics_report: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SupportRequestReceipt {
    pub ok: bool,
    pub ticket_id: String,
    pub state: String,
    pub t3_dispatched: bool,
    #[serde(default)]
    pub diagnostics_attached: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SupportSubmitResultDTO {
    pub ok: bool,
    pub ticket_id: String,
    pub state: String,
    pub t3_dispatched: bool,
    pub diagnostics_attached: bool,
}

pub fn sanitize_url_for_diagnostics(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Ok(parsed) = url::Url::parse(trimmed) else {
        return "[INVALID_URL]".to_string();
    };
    let scheme = parsed.scheme();
    let host = parsed.host_str().unwrap_or("");
    if host.is_empty() {
        return format!("{scheme}://[REDACTED]");
    }
    match parsed.port() {
        Some(p) => format!("{scheme}://{host}:{p}/[REDACTED]"),
        None => format!("{scheme}://{host}/[REDACTED]"),
    }
}

pub fn collect_extra_scrub_keys(ps: &PersistedSettings) -> Vec<String> {
    let mut keys = Vec::new();
    for wh in &ps.ai_command_webhooks {
        if let Some(ref auth_hdr) = wh.auth_header_name {
            keys.push(auth_hdr.clone());
        }
        keys.extend(wh.extra_header_names.iter().cloned());
    }
    keys
}

fn build_scrub_keys(extra_keys: &[String]) -> Vec<String> {
    let mut keys: Vec<String> = BUILTIN_SCRUB_KEYS.iter().map(|s| (*s).to_string()).collect();
    for raw_k in extra_keys {
        let lower = raw_k.trim().to_ascii_lowercase();
        if !lower.is_empty() && !keys.iter().any(|existing| existing == &lower) {
            keys.push(lower);
        }
    }
    keys.sort_by(|a, b| b.len().cmp(&a.len()));
    keys
}

fn default_scrub_keys() -> &'static Vec<String> {
    static KEYS: OnceLock<Vec<String>> = OnceLock::new();
    KEYS.get_or_init(|| build_scrub_keys(&[]))
}

fn sanitize_log_line(raw_line: &str, keys: &[String]) -> (String, bool) {
    let mut s = raw_line.trim_end_matches('\r').to_string();
    scrub_http_urls(&mut s);
    let unclosed_secret = scrub_secret_keys(&mut s, keys);
    scrub_secret_prefixes(&mut s);
    let privacy_sensitive = scrub_privacy_patterns(&mut s);
    (s, unclosed_secret || privacy_sensitive)
}

pub fn sanitize_log_text(raw: &str) -> String {
    sanitize_log_text_with_extra_keys(raw, &[])
}

pub fn sanitize_log_text_with_extra_keys(raw: &str, extra_keys: &[String]) -> String {
    let keys = build_scrub_keys(extra_keys);
    let mut out = String::with_capacity(raw.len());
    let mut redact_continuations = false;
    for raw_line in raw.lines() {
        let line = raw_line.trim_end_matches('\r');
        if parse_leading_log_timestamp(line).is_some() {
            redact_continuations = false;
        }
        if redact_continuations {
            out.push_str(REDACTED);
        } else {
            let (clean, sensitive) = sanitize_log_line(line, &keys);
            redact_continuations = sensitive;
            out.push_str(&clean);
        }
        out.push('\n');
    }
    out
}

fn is_word_boundary_before(s: &str, idx: usize) -> bool {
    idx == 0
        || (!s.as_bytes()[idx - 1].is_ascii_alphanumeric() && s.as_bytes()[idx - 1] != b'_')
}

fn scrub_http_urls(s: &mut String) {
    let mut cursor = 0;
    while cursor < s.len() {
        let lower = s[cursor..].to_ascii_lowercase();
        let next_http = lower.find("http://");
        let next_https = lower.find("https://");
        let rel = match (next_http, next_https) {
            (Some(a), Some(b)) => a.min(b),
            (Some(a), None) => a,
            (None, Some(b)) => b,
            (None, None) => break,
        };
        let start = cursor + rel;
        let end = s[start..]
            .find(|c: char| {
                c.is_whitespace()
                    || matches!(c, '"' | '\'' | ')' | ']' | '}' | '<' | '>' | ',' | ';')
            })
            .map(|r| start + r)
            .unwrap_or(s.len());
        let clean_url = sanitize_url_for_diagnostics(&s[start..end]);
        s.replace_range(start..end, &clean_url);
        cursor = start + clean_url.len();
    }
}

fn find_quoted_value_end(s: &str, val_start: usize, quote: u8) -> (usize, bool) {
    let mut idx = val_start;
    let b = s.as_bytes();
    while idx < b.len() {
        if b[idx] == b'\\' && idx + 1 < b.len() {
            idx += 2;
            continue;
        }
        if b[idx] == quote {
            return (idx, true);
        }
        idx += 1;
    }
    (idx, false)
}

fn scrub_secret_keys(s: &mut String, keys: &[String]) -> bool {
    let mut unclosed_quote = false;
    for key in keys {
        let key = key.as_str();
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(key) else {
                break;
            };
            let key_start = cursor + rel;
            let key_end = key_start + key.len();
            if !is_word_boundary_before(s, key_start) {
                cursor = key_end;
                continue;
            }
            let mut pos = key_end;
            let bytes = s.as_bytes();
            if matches!(bytes.get(pos), Some(b'"' | b'\'')) {
                pos += 1;
            }
            while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            if !matches!(bytes.get(pos), Some(b'=' | b':')) {
                cursor = key_end;
                continue;
            }
            pos += 1;
            while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                pos += 1;
            }
            let quote = match bytes.get(pos).copied() {
                Some(b'"') => Some(b'"'),
                Some(b'\'') => Some(b'\''),
                _ => None,
            };
            if let Some(q) = quote {
                let val_start = pos + 1;
                let (val_end, closed) = find_quoted_value_end(s, val_start, q);
                if !closed {
                    unclosed_quote = true;
                }
                if val_end > val_start {
                    s.replace_range(val_start..val_end, REDACTED);
                    cursor = val_start + REDACTED.len();
                } else {
                    cursor = val_start;
                }
            } else {
                let val_start = pos;
                let is_cookie_header = key == "cookie" || key == "set-cookie";
                let val_end = if is_cookie_header {
                    s.len()
                } else {
                    s[val_start..]
                        .find(|c: char| {
                            c.is_whitespace()
                                || matches!(c, '&' | ',' | '}' | ']' | ';' | '"' | '\'')
                        })
                        .map(|r| val_start + r)
                        .unwrap_or(s.len())
                };
                if val_end > val_start {
                    let slice_lower = s[val_start..val_end].to_ascii_lowercase();
                    if !is_cookie_header
                        && (slice_lower == "bearer" || slice_lower == "basic")
                        && val_end < s.len()
                    {
                        let mut cred_start = val_end;
                        while cred_start < s.len() && s.as_bytes()[cred_start].is_ascii_whitespace()
                        {
                            cred_start += 1;
                        }
                        let cred_end = s[cred_start..]
                            .find(|c: char| {
                                c.is_whitespace()
                                    || matches!(c, '&' | ',' | '}' | ']' | ';' | '"' | '\'')
                            })
                            .map(|r| cred_start + r)
                            .unwrap_or(s.len());
                        if cred_end > cred_start {
                            s.replace_range(cred_start..cred_end, REDACTED);
                            cursor = cred_start + REDACTED.len();
                            continue;
                        }
                    }
                    s.replace_range(val_start..val_end, REDACTED);
                    cursor = val_start + REDACTED.len();
                } else {
                    cursor = key_end;
                }
            }
        }
    }
    unclosed_quote
}

fn scrub_secret_prefixes(s: &mut String) {
    for prefix in ["sk-ant-", "sk-or-", "sk-", "bearer ", "ghp_", "gho_", "eyj"] {
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(prefix) else {
                break;
            };
            let match_start = cursor + rel;
            let start = if prefix == "eyj" {
                match_start
            } else {
                match_start + prefix.len()
            };
            if s[start..].starts_with(REDACTED) {
                cursor = start + REDACTED.len();
                continue;
            }
            let end = s[start..]
                .find(|c: char| {
                    c.is_whitespace() || matches!(c, '"' | '\'' | ',' | '&' | '}' | ']' | ';')
                })
                .map(|r| start + r)
                .unwrap_or(s.len());
            if end > start {
                s.replace_range(start..end, REDACTED);
                cursor = start + REDACTED.len();
            } else {
                cursor = start.max(cursor + 1);
            }
        }
    }
}

fn scrub_privacy_patterns(s: &mut String) -> bool {
    scrub_home_directory_users(s);
    let paste_sensitive = scrub_paste_field_values(s);
    let device_unclosed = scrub_device_name_keys(s);
    let spoken_sensitive = scrub_labelled_spoken_text(s);
    let mic_sensitive = scrub_legacy_mic_status_lines(s);
    paste_sensitive || device_unclosed || spoken_sensitive || mic_sensitive
}

fn is_home_path_stop_char(ch: char) -> bool {
    matches!(
        ch,
        '\r' | '\n'
            | '\0'
            | ','
            | ';'
            | '('
            | ')'
            | '['
            | ']'
            | '{'
            | '}'
            | '<'
            | '>'
            | '|'
            | '?'
            | '*'
            | '='
            | ':'
    )
}

fn find_home_user_span(s: &str, seg: &str, path_start: usize, user_start: usize) -> (usize, usize) {
    let mut eff_start = user_start;
    if seg == r"\users\" && s.as_bytes().get(eff_start) == Some(&b'\\') {
        eff_start += 1;
    }
    if eff_start >= s.len() || s[eff_start..].starts_with(REDACTED) {
        return (eff_start, eff_start);
    }

    let (same_sep, other_sep) = if seg == r"\users\" {
        ('\\', '/')
    } else {
        ('/', '\\')
    };

    let opening_quote = if path_start > 0 {
        let prefix = &s[..path_start];
        prefix.rfind(['"', '\'']).and_then(|q_pos| {
            let between = &prefix[q_pos + 1..];
            let only_drive_or_root =
                between.is_empty() || (between.len() <= 3 && !between.chars().any(char::is_whitespace));
            if only_drive_or_root {
                Some(prefix.as_bytes()[q_pos] as char)
            } else {
                None
            }
        })
    } else {
        None
    };

    const MAX_USER_COMPONENT_BYTES: usize = 64;
    let is_embedded_apostrophe = |byte_pos: usize| -> bool {
        s[byte_pos..].starts_with('\'')
            && s[byte_pos + 1..]
                .chars()
                .next()
                .is_some_and(|c| c.is_alphanumeric())
    };
    let mut matched_end = None;
    for (rel, ch) in s[eff_start..].char_indices() {
        if rel > MAX_USER_COMPONENT_BYTES {
            break;
        }
        if ch == '\'' && is_embedded_apostrophe(eff_start + rel) {
            continue;
        }
        if ch == same_sep || opening_quote == Some(ch) {
            let candidate = &s[eff_start..eff_start + rel];
            let starts_next_home = ch == same_sep && {
                let tail_lower = s[eff_start + rel..].to_ascii_lowercase();
                tail_lower.starts_with(r"\users\")
                    || tail_lower.starts_with("/users/")
                    || tail_lower.starts_with("/home/")
                    || tail_lower.starts_with(r"\\users\\")
            };
            if rel > 0
                && !candidate.ends_with(char::is_whitespace)
                && candidate.split_whitespace().count() <= 4
                && !starts_next_home
            {
                matched_end = Some(eff_start + rel);
            }
            break;
        }
        if ch == other_sep || ch == '"' || ch == '\'' || is_home_path_stop_char(ch) {
            break;
        }
    }

    let user_end = matched_end.unwrap_or_else(|| {
        s[eff_start..]
            .char_indices()
            .find(|&(rel, c)| {
                if c == '\'' && is_embedded_apostrophe(eff_start + rel) {
                    return false;
                }
                c.is_whitespace() || c == '/' || c == '\\' || c == '"' || c == '\'' || is_home_path_stop_char(c)
            })
            .map(|(rel, _)| eff_start + rel)
            .unwrap_or(s.len())
    });
    (eff_start, user_end)
}

fn scrub_home_directory_users(s: &mut String) {
    for seg in [r"\users\", "/users/", "/home/"] {
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(seg) else {
                break;
            };
            let start = cursor + rel;
            let user_start = start + seg.len();
            if !is_word_boundary_before(s, start) {
                cursor = user_start;
                continue;
            }
            if s[user_start..].starts_with(REDACTED) {
                cursor = user_start + REDACTED.len();
                continue;
            }
            let (eff_start, user_end) = find_home_user_span(s, seg, start, user_start);
            if user_end > eff_start && &s[eff_start..user_end] != REDACTED {
                s.replace_range(eff_start..user_end, REDACTED);
                cursor = eff_start + REDACTED.len();
            } else {
                cursor = user_end.max(user_start);
            }
        }
    }
}

fn scrub_paste_field_values(s: &mut String) -> bool {
    for (idx, field) in ["title=", "placeholder="].iter().enumerate() {
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(field) else {
                break;
            };
            let start = cursor + rel;
            let val_start = start + field.len();
            if !is_word_boundary_before(s, start) {
                cursor = val_start;
                continue;
            }
            if idx == 0 && lower[rel + field.len()..].contains(",placeholder=") {
                let replacement = format!("{REDACTED},placeholder={REDACTED}");
                if s[val_start..] != replacement {
                    s.replace_range(val_start..s.len(), &replacement);
                }
                return true;
            }
            if val_start < s.len() && &s[val_start..] != REDACTED {
                s.replace_range(val_start..s.len(), REDACTED);
            }
            return true;
        }
    }
    false
}

fn find_next_kv_boundary(tail: &str) -> Option<usize> {
    let bytes = tail.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_whitespace() {
            let ws_start = i;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i < bytes.len() && (bytes[i].is_ascii_alphabetic() || bytes[i] == b'_') {
                let mut j = i + 1;
                while j < bytes.len() && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_') {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'=' {
                    return Some(ws_start);
                }
            }
            continue;
        }
        i += 1;
    }
    None
}

fn scrub_device_name_keys(s: &mut String) -> bool {
    const DEVICE_KEYS: &[&str] = &[
        "microphone_name",
        "device_name",
        "input_name",
        "output_name",
        "mic_name",
        "device",
        "clock",
    ];
    let mut unclosed_quote = false;
    for &key in DEVICE_KEYS {
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(key) else {
                break;
            };
            let key_start = cursor + rel;
            let key_end = key_start + key.len();
            if !is_word_boundary_before(s, key_start) {
                cursor = key_end;
                continue;
            }
            let bytes = s.as_bytes();
            let sep = bytes.get(key_end).copied();
            let valid_sep = sep == Some(b'=') || (key == "clock" && sep == Some(b':'));
            if !valid_sep {
                cursor = key_end;
                continue;
            }
            let mut val_start = key_end + 1;
            while val_start < s.len() && s.as_bytes()[val_start].is_ascii_whitespace() {
                val_start += 1;
            }
            if val_start >= s.len() {
                break;
            }
            let quote = match s.as_bytes().get(val_start).copied() {
                Some(b'"') => Some(b'"'),
                Some(b'\'') => Some(b'\''),
                _ => None,
            };
            if let Some(q) = quote {
                let q_start = val_start + 1;
                let (q_end, closed) = find_quoted_value_end(s, q_start, q);
                if !closed {
                    unclosed_quote = true;
                }
                if q_end > q_start {
                    s.replace_range(q_start..q_end, REDACTED);
                    cursor = q_start + REDACTED.len();
                } else {
                    cursor = q_start;
                }
                continue;
            }
            let val_end = if key == "clock" && sep == Some(b':') {
                s[val_start..]
                    .find([',', ')'])
                    .map(|r| val_start + r)
                    .unwrap_or(s.len())
            } else {
                find_next_kv_boundary(&s[val_start..])
                    .map(|r| val_start + r)
                    .unwrap_or(s.len())
            };
            if val_end > val_start && &s[val_start..val_end] != REDACTED {
                s.replace_range(val_start..val_end, REDACTED);
                cursor = val_start + REDACTED.len();
            } else {
                cursor = val_end.max(val_start);
            }
        }
    }
    unclosed_quote
}

fn scrub_tail_after_colon_labels(s: &mut String, labels: &[&str]) -> bool {
    let mut matched = false;
    for &label in labels {
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let Some(rel) = lower.find(label) else {
                break;
            };
            let start = cursor + rel;
            let end = start + label.len();
            if !is_word_boundary_before(s, start) {
                cursor = end;
                continue;
            }
            let mut pos = end;
            let bytes = s.as_bytes();
            while pos < bytes.len() && matches!(bytes[pos], b' ' | b'\t') {
                pos += 1;
            }
            if bytes.get(pos) != Some(&b':') || bytes.get(pos + 1) == Some(&b':') {
                cursor = end;
                continue;
            }
            matched = true;
            pos += 1;
            while pos < bytes.len() && matches!(bytes[pos], b' ' | b'\t') {
                pos += 1;
            }
            if pos >= s.len() || &s[pos..] == REDACTED {
                break;
            }
            s.replace_range(pos..s.len(), REDACTED);
            break;
        }
    }
    matched
}

fn scrub_labelled_spoken_text(s: &mut String) -> bool {
    const LABELS: &[&str] = &[
        "spoken command",
        "dictated text",
        "memo transcript",
        "selected text",
        "transcription",
        "transcript",
        "utterance",
        "dictation",
        "command",
        "query",
        "prompt",
        "memo",
    ];
    scrub_tail_after_colon_labels(s, LABELS)
}

fn scrub_legacy_mic_status_lines(s: &mut String) -> bool {
    const PHRASES: &[&str] = &[
        "microphone delivering digital silence",
        "microphone unresponsive after restarts",
    ];
    scrub_tail_after_colon_labels(s, PHRASES)
}

pub fn default_diagnostics_filename(now: DateTime<Utc>) -> String {
    format!("Resonant-Diagnostics-{}.txt", now.format("%Y%m%d-%H%M%S"))
}

pub fn microphone_selection_label(selection: &str) -> &'static str {
    match selection.trim() {
        "automatic" => "automatic",
        "systemDefault" | "system_default" => "system default",
        _ => "specific device",
    }
}

#[cfg(target_os = "windows")]
fn total_physical_memory_gb() -> Option<u64> {
    use windows::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut status = MEMORYSTATUSEX {
        dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    // SAFETY: `status.dwLength` is initialized to `size_of::<MEMORYSTATUSEX>()`.
    unsafe { GlobalMemoryStatusEx(&mut status).ok()? };
    if status.ullTotalPhys == 0 {
        return None;
    }
    Some(((status.ullTotalPhys as f64) / 1_073_741_824.0).round() as u64)
}

#[cfg(not(target_os = "windows"))]
fn total_physical_memory_gb() -> Option<u64> {
    None
}

fn utf8_prefix(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_string()
}

pub fn format_support_diagnostic_report(
    generated_at: DateTime<Utc>,
    summary: &str,
    log_lines: &[String],
    window_minutes: i64,
    redacted_for_hipaa: bool,
    max_utf8_bytes: usize,
) -> String {
    if max_utf8_bytes == 0 {
        return String::new();
    }
    let generated_iso = generated_at.to_rfc3339_opts(SecondsFormat::Millis, true);
    let preamble = format!(
        "Resonant Diagnostic Report\nGenerated: {generated_iso}\nLog window: last {window_minutes} minutes\n\n=== System & App Summary ===\n{summary}\n\n=== Recent App Logs ===\n"
    );

    let mut full = preamble.clone();
    if redacted_for_hipaa {
        full.push_str("(Detailed process logs omitted because HIPAA mode is enabled.)\n");
    } else if log_lines.is_empty() {
        full.push_str(&format!(
            "(No log entries recorded in the last {window_minutes} minutes.)\n"
        ));
    } else {
        for line in log_lines {
            full.push_str(line);
            full.push('\n');
        }
    }

    if full.len() <= max_utf8_bytes {
        return full;
    }

    let truncated_header = format!(
        "{preamble}(Earlier log entries omitted to fit {max_utf8_bytes} byte support upload limit.)\n"
    );
    if truncated_header.len() >= max_utf8_bytes {
        return utf8_prefix(&full, max_utf8_bytes);
    }

    let mut remaining = max_utf8_bytes - truncated_header.len() - 1;
    let mut tail_lines: Vec<&str> = Vec::new();
    for line in log_lines.iter().rev() {
        let needed = line.len() + 1;
        if needed > remaining {
            break;
        }
        tail_lines.push(line.as_str());
        remaining -= needed;
    }
    tail_lines.reverse();

    let mut out = truncated_header;
    if !tail_lines.is_empty() {
        out.push_str(&tail_lines.join("\n"));
        out.push('\n');
    }
    out
}

fn parse_leading_log_timestamp(line: &str) -> Option<DateTime<Utc>> {
    let trimmed = line.trim_start();
    let token = if let Some(rest) = trimmed.strip_prefix('[') {
        rest.split(|c: char| c == ']' || c.is_whitespace()).next()?
    } else {
        trimmed.split_whitespace().next()?
    };
    if token.len() < 19 || !token.as_bytes()[0].is_ascii_digit() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(token) {
        return Some(dt.with_timezone(&Utc));
    }
    for fmt in ["%Y-%m-%dT%H:%M:%S%.f", "%Y-%m-%d %H:%M:%S%.f", "%Y-%m-%d %H:%M:%S"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(token, fmt) {
            return Some(DateTime::<Utc>::from_naive_utc_and_offset(naive, Utc));
        }
    }
    None
}

fn strip_ansi_escapes(s: &str) -> String {
    if !s.contains('\x1b') {
        return s.to_string();
    }
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == 0x1b {
            i += 1;
            if i < bytes.len() && bytes[i] == b'[' {
                i += 1;
                while i < bytes.len() && !(0x40..=0x7e).contains(&bytes[i]) {
                    i += 1;
                }
                if i < bytes.len() {
                    i += 1;
                }
            } else if i < bytes.len() && bytes[i] == b']' {
                i += 1;
                while i < bytes.len() {
                    if bytes[i] == 0x07 {
                        i += 1;
                        break;
                    }
                    if bytes[i] == 0x1b && i + 1 < bytes.len() && bytes[i + 1] == b'\\' {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
            } else if i < bytes.len() {
                i += 1;
            }
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[derive(Default)]
struct ProcessLogState {
    pending: Vec<u8>,
    lines: VecDeque<(DateTime<Utc>, bool, String)>,
    last_record_ts: Option<DateTime<Utc>>,
    redact_continuations: bool,
}

/// Bounded, privacy-filtered in-memory ring of `tracing` log lines so ordinary
/// Windows sessions (which log to stderr rather than `.log` files) still have
/// recent redacted process diagnostics available for support & ZIP export.
pub struct ProcessLogRing {
    capacity: usize,
    inner: Mutex<ProcessLogState>,
}

impl ProcessLogRing {
    pub fn global() -> &'static Self {
        static RING: OnceLock<ProcessLogRing> = OnceLock::new();
        RING.get_or_init(|| ProcessLogRing::with_capacity(SUPPORT_LOG_MAX_LINES))
    }

    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            capacity,
            inner: Mutex::new(ProcessLogState::default()),
        }
    }

    fn evict_oldest_record(state: &mut ProcessLogState) {
        if state.lines.pop_front().is_none() {
            return;
        }
        while state.lines.front().is_some_and(|(_, is_header, _)| !*is_header) {
            state.lines.pop_front();
        }
    }

    fn push_entry(
        capacity: usize,
        state: &mut ProcessLogState,
        ts: DateTime<Utc>,
        is_header: bool,
        line: String,
    ) {
        if capacity == 0 {
            return;
        }
        if is_header {
            while state.lines.len() >= capacity {
                Self::evict_oldest_record(state);
            }
            state.lines.push_back((ts, true, line));
        } else {
            if state.lines.len() >= capacity {
                // Only evict an older complete record to make room for this
                // continuation; if the entire ring belongs to one oversized
                // record, drop the excess trailing continuation instead of
                // orphaning earlier lines by evicting its own header.
                let has_later_header = state.lines.iter().skip(1).any(|(_, hdr, _)| *hdr);
                if !has_later_header {
                    return;
                }
                while state.lines.len() >= capacity {
                    if !state.lines.iter().skip(1).any(|(_, hdr, _)| *hdr) {
                        return;
                    }
                    Self::evict_oldest_record(state);
                }
            }
            state.lines.push_back((ts, false, line));
        }
    }

    fn ingest_completed_line(&self, state: &mut ProcessLogState, raw: &str, keys: &[String]) {
        let plain = strip_ansi_escapes(raw.trim_end_matches(&['\n', '\r'][..]));
        if plain.trim().is_empty() {
            return;
        }
        if let Some(ts) = parse_leading_log_timestamp(&plain) {
            state.last_record_ts = Some(ts);
            let (clean, sensitive) = sanitize_log_line(&plain, keys);
            state.redact_continuations = sensitive;
            Self::push_entry(self.capacity, state, ts, true, clean);
        } else {
            let Some(ts) = state.last_record_ts else {
                return;
            };
            if state.redact_continuations {
                Self::push_entry(self.capacity, state, ts, false, REDACTED.to_string());
            } else {
                let (clean, sensitive) = sanitize_log_line(&plain, keys);
                state.redact_continuations = sensitive;
                Self::push_entry(self.capacity, state, ts, false, clean);
            }
        }
    }

    pub fn push_bytes(&self, chunk: &[u8]) {
        if chunk.is_empty() {
            return;
        }
        let Ok(mut state) = self.inner.lock() else {
            return;
        };
        state.pending.extend_from_slice(chunk);
        let keys = default_scrub_keys();
        while let Some(pos) = state.pending.iter().position(|&b| b == b'\n') {
            let line_bytes: Vec<u8> = state.pending.drain(..=pos).collect();
            let raw = String::from_utf8_lossy(&line_bytes);
            self.ingest_completed_line(&mut state, &raw, keys);
        }
        if state.pending.len() > MAX_PENDING_LOG_LINE_BYTES {
            let drain_len = state.pending.len();
            let line_bytes: Vec<u8> = state.pending.drain(..drain_len).collect();
            let raw = String::from_utf8_lossy(&line_bytes);
            self.ingest_completed_line(&mut state, &raw, keys);
        }
    }

    pub fn snapshot_sanitized(
        &self,
        extra_scrub_keys: &[String],
        since: DateTime<Utc>,
        upper: DateTime<Utc>,
    ) -> Vec<(DateTime<Utc>, String)> {
        let raw_entries: Vec<(DateTime<Utc>, bool, String)> = {
            let Ok(state) = self.inner.lock() else {
                return Vec::new();
            };
            state
                .lines
                .iter()
                .filter(|(ts, _, _)| *ts >= since && *ts <= upper)
                .cloned()
                .collect()
        };
        let mut iter = raw_entries.into_iter().skip_while(|(_, is_header, line)| {
            !*is_header || parse_leading_log_timestamp(line).is_none()
        });
        let Some(first) = iter.next() else {
            return Vec::new();
        };

        let extra_keys_present = !extra_scrub_keys.is_empty();
        let keys = if extra_keys_present {
            build_scrub_keys(extra_scrub_keys)
        } else {
            Vec::new()
        };
        let mut out = Vec::new();
        let mut redact_continuations = false;
        for (ts, is_header, line) in std::iter::once(first).chain(iter) {
            if !extra_keys_present {
                out.push((ts, line));
                continue;
            }
            if is_header && parse_leading_log_timestamp(&line).is_some() {
                redact_continuations = false;
            }
            if redact_continuations {
                out.push((ts, REDACTED.to_string()));
            } else {
                let (clean, sensitive) = sanitize_log_line(&line, &keys);
                redact_continuations = sensitive;
                out.push((ts, clean));
            }
        }
        out
    }
}

#[derive(Clone, Copy)]
pub struct ProcessLogMakeWriter {
    ring: &'static ProcessLogRing,
}

impl ProcessLogMakeWriter {
    pub fn global() -> Self {
        Self {
            ring: ProcessLogRing::global(),
        }
    }
}

pub struct ProcessLogWriter<'a> {
    ring: &'a ProcessLogRing,
}

impl<'a> Write for ProcessLogWriter<'a> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.ring.push_bytes(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for ProcessLogMakeWriter {
    type Writer = ProcessLogWriter<'a>;

    fn make_writer(&'a self) -> Self::Writer {
        ProcessLogWriter { ring: self.ring }
    }
}

/// Builds the production tracing subscriber writing to both stderr and `ProcessLogRing::global()`.
pub fn build_process_log_subscriber(filter: EnvFilter) -> impl tracing::Subscriber + Send + Sync {
    use tracing_subscriber::fmt::writer::MakeWriterExt;
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr.and(ProcessLogMakeWriter::global()))
        .finish()
}

fn read_tail_text_bounded(path: &Path, max_bytes: u64) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let truncated = len > max_bytes;
    if truncated && max_bytes > 0 {
        file.seek(SeekFrom::End(-(max_bytes as i64))).ok()?;
    } else if truncated {
        return Some(String::new());
    }
    let mut buf = Vec::with_capacity(len.min(max_bytes) as usize);
    file.read_to_end(&mut buf).ok()?;
    let decoded = String::from_utf8_lossy(&buf);
    if truncated {
        if let Some(pos) = decoded.find('\n') {
            return Some(decoded[pos + 1..].to_string());
        }
        return Some(String::new());
    }
    Some(decoded.into_owned())
}

fn collect_entries_from_log_text(
    raw: &str,
    keys: &[String],
    since: DateTime<Utc>,
    upper: DateTime<Utc>,
    seq: &mut usize,
    out: &mut Vec<(DateTime<Utc>, usize, String)>,
) {
    // Drop leading orphan continuation lines before any timestamp and redact
    // all continuation lines of any sensitive record through the next timestamp.
    let mut include_continuations = false;
    let mut redact_continuations = false;
    let mut current_ts: Option<DateTime<Utc>> = None;
    for raw_line in raw.lines() {
        let line = raw_line.trim_end_matches('\r');
        if let Some(ts) = parse_leading_log_timestamp(line) {
            redact_continuations = false;
            include_continuations = ts >= since && ts <= upper;
            if !include_continuations {
                current_ts = None;
                continue;
            }
            current_ts = Some(ts);
            let (clean, sensitive) = sanitize_log_line(line, keys);
            redact_continuations = sensitive;
            *seq += 1;
            out.push((ts, *seq, clean));
        } else {
            if !include_continuations {
                continue;
            }
            let ts = current_ts.unwrap_or(since);
            *seq += 1;
            if redact_continuations {
                out.push((ts, *seq, REDACTED.to_string()));
            } else {
                let (clean, sensitive) = sanitize_log_line(line, keys);
                redact_continuations = sensitive;
                out.push((ts, *seq, clean));
            }
        }
    }
}

fn collect_file_entries_with_tail_cap(
    logs_dir: &Path,
    keys: &[String],
    since: DateTime<Utc>,
    upper: DateTime<Utc>,
    max_tail_bytes: u64,
    seq: &mut usize,
) -> Vec<(DateTime<Utc>, usize, String)> {
    let Ok(entries) = std::fs::read_dir(logs_dir) else {
        return Vec::new();
    };

    let mut log_files: Vec<(SystemTime, String, std::path::PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_some_and(|e| e.eq_ignore_ascii_case("log")) && path.is_file() {
            let modified = entry
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .unwrap_or(SystemTime::UNIX_EPOCH);
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or_default()
                .to_string();
            log_files.push((modified, name, path));
        }
    }
    log_files.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));

    let mut out = Vec::new();
    for (_, _, path) in log_files {
        let Some(raw) = read_tail_text_bounded(&path, max_tail_bytes) else {
            continue;
        };
        collect_entries_from_log_text(&raw, keys, since, upper, seq, &mut out);
    }
    out
}

fn trim_newest_entries(
    mut entries: Vec<(DateTime<Utc>, usize, String)>,
    max_lines: usize,
) -> Vec<String> {
    if max_lines == 0 {
        return Vec::new();
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let skip = entries.len().saturating_sub(max_lines);
    entries.into_iter().skip(skip).map(|(_, _, line)| line).collect()
}

pub fn collect_sanitized_file_log_lines_with_tail_cap(
    logs_dir: &Path,
    extra_scrub_keys: &[String],
    now: DateTime<Utc>,
    window_minutes: i64,
    max_lines: usize,
    max_tail_bytes: u64,
) -> Vec<String> {
    let keys = build_scrub_keys(extra_scrub_keys);
    let since = now - ChronoDuration::minutes(window_minutes.max(1));
    let upper = now + ChronoDuration::minutes(5);
    let mut seq = 0usize;
    let entries = collect_file_entries_with_tail_cap(
        logs_dir,
        &keys,
        since,
        upper,
        max_tail_bytes,
        &mut seq,
    );
    trim_newest_entries(entries, max_lines)
}

pub fn collect_sanitized_process_log_lines(
    ring: &ProcessLogRing,
    extra_scrub_keys: &[String],
    now: DateTime<Utc>,
    window_minutes: i64,
    max_lines: usize,
) -> Vec<String> {
    if max_lines == 0 {
        return Vec::new();
    }
    let since = now - ChronoDuration::minutes(window_minutes.max(1));
    let upper = now + ChronoDuration::minutes(5);
    let mut lines: Vec<String> = ring
        .snapshot_sanitized(extra_scrub_keys, since, upper)
        .into_iter()
        .map(|(_, line)| line)
        .collect();
    if lines.len() > max_lines {
        let skip = lines.len() - max_lines;
        lines.drain(..skip);
    }
    lines
}

pub fn collect_sanitized_recent_log_lines(
    logs_dir: &Path,
    extra_scrub_keys: &[String],
    now: DateTime<Utc>,
    window_minutes: i64,
    max_lines: usize,
) -> Vec<String> {
    if max_lines == 0 {
        return Vec::new();
    }
    let keys = build_scrub_keys(extra_scrub_keys);
    let since = now - ChronoDuration::minutes(window_minutes.max(1));
    let upper = now + ChronoDuration::minutes(5);
    let mut seq = 0usize;
    let mut entries = collect_file_entries_with_tail_cap(
        logs_dir,
        &keys,
        since,
        upper,
        MAX_LOG_FILE_TAIL_BYTES,
        &mut seq,
    );
    for (ts, line) in ProcessLogRing::global().snapshot_sanitized(extra_scrub_keys, since, upper) {
        seq += 1;
        entries.push((ts, seq, line));
    }
    trim_newest_entries(entries, max_lines)
}

pub fn diagnostic_posthog_id(state: &AppState, ps: &PersistedSettings) -> String {
    if ps.hipaa_mode || !ps.analytics_enabled {
        return "off".to_string();
    }
    state
        .analytics
        .distinct_id()
        .unwrap_or_else(|| "off".to_string())
}

pub fn build_support_diagnostic_report(state: &AppState, now: DateTime<Utc>) -> (String, String) {
    let ps = state.settings.snapshot();
    let channel = if ps.beta_updates { "beta" } else { "stable" };
    let tray_mode = if ps.show_in_dock {
        "taskbar+tray"
    } else {
        "tray-only"
    };
    let primed = if ps.primed_languages.is_empty() {
        "none".to_string()
    } else {
        ps.primed_languages.join(",")
    };
    let mem_label = total_physical_memory_gb()
        .map(|gb| format!("{gb} GB"))
        .unwrap_or_else(|| "unknown".to_string());
    let posthog_id = diagnostic_posthog_id(state, &ps);
    let model_id = if ps.selected_model_id.is_empty() {
        crate::models::DEFAULT_DICTATION_MODEL_ID
    } else {
        ps.selected_model_id.as_str()
    };

    let summary = format!(
        "App: {}, channel {}, mode {}\nOS: {}\nHardware: {}, {}\nModel: {}\nLanguage: {} (primed: {})\nMicrophone: {}\nHIPAA mode: {}\nPostHog id: {}",
        env!("CARGO_PKG_VERSION"),
        channel,
        tray_mode,
        windows_os_version_string(),
        std::env::consts::ARCH,
        mem_label,
        model_id,
        ps.transcription_language,
        primed,
        microphone_selection_label(&ps.microphone_selection),
        if ps.hipaa_mode { "on" } else { "off" },
        posthog_id,
    );

    let log_lines = if ps.hipaa_mode {
        Vec::new()
    } else {
        let extra_keys = collect_extra_scrub_keys(&ps);
        collect_sanitized_recent_log_lines(
            &state.paths.logs_dir,
            &extra_keys,
            now,
            SUPPORT_LOG_WINDOW_MINUTES,
            SUPPORT_LOG_MAX_LINES,
        )
    };

    let filename = default_diagnostics_filename(now);
    let report = format_support_diagnostic_report(
        now,
        &summary,
        &log_lines,
        SUPPORT_LOG_WINDOW_MINUTES,
        ps.hipaa_mode,
        MAX_ATTACHMENT_UTF8_BYTES,
    );
    (filename, report)
}

pub fn build_support_request_payload(
    email: String,
    kind: String,
    severity: Option<String>,
    message: String,
    diagnostics: Option<(String, String)>,
) -> SupportRequestPayload {
    let (diagnostics_filename, diagnostics_report) = match diagnostics {
        Some((fname, report)) => (Some(fname), Some(report)),
        None => (None, None),
    };
    SupportRequestPayload {
        email: Some(email),
        name: None,
        kind,
        severity,
        message,
        source: "windows_app".to_string(),
        app_version: Some(env!("CARGO_PKG_VERSION").to_string()),
        macos_version: Some(windows_os_version_string()),
        diagnostics_filename,
        diagnostics_report,
    }
}

/// The support endpoint rejected the request (4xx other than 408/429). Not saved locally.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SupportRequestRejected {
    pub status: u16,
    pub message: String,
}

impl SupportRequestRejected {
    fn from_body(status: u16, body: &str) -> Self {
        let server_msg = serde_json::from_str::<serde_json::Value>(body)
            .ok()
            .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(|m| m.trim().to_string()))
            .filter(|m| !m.is_empty() && m.chars().count() <= 200);
        let message = server_msg.unwrap_or_else(|| {
            format!(
                "Resonant support couldn\u{2019}t accept this request (HTTP {status}). Check your email address and try again."
            )
        });
        Self { status, message }
    }
}

impl std::fmt::Display for SupportRequestRejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for SupportRequestRejected {}

pub async fn submit_support_request_to(
    client: &reqwest::Client,
    base_url: &str,
    payload: &SupportRequestPayload,
) -> Result<SupportRequestReceipt> {
    let url = format!("{}/api/support/request", base_url.trim_end_matches('/'));
    let response = client
        .post(&url)
        .json(payload)
        .send()
        .await
        .context("Failed to send support request")?;
    let status = response.status();
    if !status.is_success() {
        let code = status.as_u16();
        if status.is_client_error() && code != 408 && code != 429 {
            // The server received the request and rejected it (e.g. invalid email).
            // Saving locally won't help, so surface the reason like the Mac app does.
            let body = response.text().await.unwrap_or_default();
            return Err(anyhow!(SupportRequestRejected::from_body(code, &body)));
        }
        return Err(anyhow!("Support endpoint returned HTTP {code}"));
    }
    response
        .json::<SupportRequestReceipt>()
        .await
        .context("Failed to parse support receipt JSON")
}

fn save_support_ticket_locally(
    logs_dir: &Path,
    kind: &str,
    severity: Option<&str>,
    message: &str,
    email: &str,
) -> Result<String> {
    let ticket_id = Uuid::new_v4().simple().to_string()[..8].to_uppercase();
    std::fs::create_dir_all(logs_dir).with_context(|| {
        format!(
            "Failed to create local support directory {}",
            logs_dir.display()
        )
    })?;
    let ticket_path = logs_dir.join(format!("support_{ticket_id}.json"));
    let local_payload = json!({
        "ticketId": ticket_id,
        "kind": kind,
        "severity": severity.unwrap_or("normal"),
        "message": message,
        "email": email,
        "createdAt": Utc::now().to_rfc3339(),
        "version": env!("CARGO_PKG_VERSION"),
        "os": windows_os_version_string(),
    });
    let payload_bytes = serde_json::to_vec_pretty(&local_payload)
        .context("Failed to serialize local support ticket")?;
    crate::paths::atomic_write(&ticket_path, &payload_bytes).with_context(|| {
        format!(
            "Failed to write local support ticket {}",
            ticket_path.display()
        )
    })?;
    Ok(ticket_id)
}

pub async fn submit_support_with_fallback(
    state: &Arc<AppState>,
    base_url: &str,
    kind: String,
    severity: Option<String>,
    message: String,
    email: String,
    include_diagnostics: bool,
) -> Result<SupportSubmitResultDTO> {
    let diagnostics = if include_diagnostics {
        let st = Arc::clone(state);
        tokio::task::spawn_blocking(move || build_support_diagnostic_report(&st, Utc::now()))
            .await
            .ok()
    } else {
        None
    };

    let payload = build_support_request_payload(
        email.clone(),
        kind.clone(),
        severity.clone(),
        message.clone(),
        diagnostics,
    );

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .unwrap_or_default();

    match submit_support_request_to(&client, base_url, &payload).await {
        Ok(receipt) => Ok(SupportSubmitResultDTO {
            ok: receipt.ok,
            ticket_id: receipt.ticket_id,
            state: receipt.state,
            t3_dispatched: receipt.t3_dispatched,
            diagnostics_attached: receipt.diagnostics_attached.unwrap_or(false),
        }),
        Err(err) if err.downcast_ref::<SupportRequestRejected>().is_some() => {
            warn!(error = %err, "Support request rejected by server");
            Err(err)
        }
        Err(err) => {
            // Never log user message or email on fallback.
            warn!(error = %err, "Support request upload failed; saving locally");
            let ticket_id = save_support_ticket_locally(
                &state.paths.logs_dir,
                &kind,
                severity.as_deref(),
                &message,
                &email,
            )?;
            Ok(SupportSubmitResultDTO {
                ok: true,
                ticket_id,
                state: "savedLocally".to_string(),
                t3_dispatched: false,
                diagnostics_attached: false,
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::Json;
    use axum::http::HeaderMap;
    use axum::routing::post;
    use axum::Router;
    use std::sync::Mutex;
    use tempfile::TempDir;

    use crate::paths::AppPaths;

    #[test]
    fn diagnostics_scrubs_webhook_urls_and_log_tokens() {
        assert_eq!(
            sanitize_url_for_diagnostics(
                "https://user:pass@hooks.example.com:8443/services/T123/secret?tok=abc"
            ),
            "https://hooks.example.com:8443/[REDACTED]"
        );
        let scrubbed = sanitize_log_text(
            "POST https://alice:secret_pw@hooks.slack.com/services/T1/B2/very_secret_path \
             Authorization: Bearer abc.def.ghi sk-ant-secret123 webhook?token=xyz_99 \
             {\"token\":\"tok_json_1\",\"apiKey\":\"ak_json_2\",\"password\": \"pw\\\"esc\\\"3\"} \
             jwt=eyJhbGciOiJIUzI1NiJ9.payload.sig\n\
             Cookie: sid=\"alpha\"; session=bravo; theme=light\n\
             {\"cookie\":\"sid=\\\"alpha\\\"; session=bravo\",\"ok\":true}\n\
             Set-Cookie: session=third_cookie; HttpOnly; Secure\n\
             Read C:\\Users\\JaneDoe\\AppData\\Local\\Resonant\\db.sqlite and /Users/example/notes.md\n\
             2026-12-11T00:00:00Z INFO resonant::cmd: Processing spoken command: wire $500 to Bob\n\
             dictation: Café meeting with 日本語 team\n\
             2026-12-11T00:00:01Z DEBUG resonant::audio: Started WASAPI capture device=Jane's AirPods Pro format=48kHz\n\
             Microphone delivering digital silence: Jane's MacBook Mic",
        );
        assert!(!scrubbed.contains("alice:secret_pw"));
        assert!(!scrubbed.contains("very_secret_path"));
        assert!(!scrubbed.contains("abc.def.ghi"));
        assert!(!scrubbed.contains("secret123"));
        assert!(!scrubbed.contains("xyz_99"));
        assert!(!scrubbed.contains("tok_json_1"));
        assert!(!scrubbed.contains("ak_json_2"));
        assert!(!scrubbed.contains("pw\\\"esc\\\"3"));
        assert!(!scrubbed.contains("esc"));
        assert!(!scrubbed.contains("payload.sig"));
        assert!(!scrubbed.contains("alpha"));
        assert!(!scrubbed.contains("bravo"));
        assert!(!scrubbed.contains("third_cookie"));
        assert!(!scrubbed.contains("JaneDoe"));
        assert!(!scrubbed.contains("/Users/example/"));
        assert!(!scrubbed.contains("wire $500 to Bob"));
        assert!(!scrubbed.contains("Café meeting"));
        assert!(!scrubbed.contains("Jane's AirPods"));
        assert!(!scrubbed.contains("Jane's MacBook Mic"));
        assert!(scrubbed.contains("\"ok\":true"));
        assert!(scrubbed.contains("format=48kHz"));
        assert!(scrubbed.contains("hooks.slack.com/[REDACTED]"));
        assert!(scrubbed.contains("C:\\Users\\[REDACTED]\\AppData"));
        assert!(scrubbed.contains("/Users/[REDACTED]/notes.md"));

        let custom_scrubbed = sanitize_log_text_with_extra_keys(
            "X-Agent-Credential: my-super-secret-value {\"X-Thread-Auth\": \"hdr-999\"} ok=true",
            &["X-Agent-Credential".to_string(), "X-Thread-Auth".to_string()],
        );
        assert!(!custom_scrubbed.contains("my-super-secret-value"));
        assert!(!custom_scrubbed.contains("hdr-999"));
        assert!(custom_scrubbed.contains("ok=true"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn support_diagnostic_report_respects_hipaa_and_utf8_byte_cap() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();
        let now = Utc::now();
        let recent_ts = (now - ChronoDuration::minutes(2)).to_rfc3339();
        let old_ts = (now - ChronoDuration::minutes(90)).to_rfc3339();
        std::fs::create_dir_all(&state.paths.logs_dir).unwrap();
        std::fs::write(
            state.paths.logs_dir.join("resonant.log"),
            format!(
                "{old_ts} INFO old entry should be filtered out\n\
                 {recent_ts} INFO recent entry C:\\Users\\Alice\\file.txt\n"
            ),
        )
        .unwrap();
        // Write a support ticket JSON that must never leak into logs.
        std::fs::write(
            state.paths.logs_dir.join("support_SECRET1.json"),
            r#"{"message":"private support text"}"#,
        )
        .unwrap();

        let (fname, normal_report) = build_support_diagnostic_report(&state, now);
        assert!(fname.starts_with("Resonant-Diagnostics-"));
        assert!(fname.ends_with(".txt"));
        assert!(normal_report.contains("=== System & App Summary ==="));
        assert!(normal_report.contains("recent entry"));
        assert!(!normal_report.contains("Alice"));
        assert!(!normal_report.contains("old entry"));
        assert!(!normal_report.contains("private support text"));

        state
            .settings
            .update(|s| {
                s.hipaa_mode = true;
            })
            .unwrap();
        let (_, hipaa_report) = build_support_diagnostic_report(&state, now);
        assert!(hipaa_report.contains("PostHog id: off"));
        assert!(hipaa_report.contains("HIPAA mode: on"));
        assert!(hipaa_report.contains("Detailed process logs omitted because HIPAA mode is enabled."));
        assert!(!hipaa_report.contains("recent entry"));

        let many_lines: Vec<String> = (0..120)
            .map(|i| format!("line-{i:03} café 日本語 payload"))
            .collect();
        let capped =
            format_support_diagnostic_report(now, "App: 0.1.113", &many_lines, 30, false, 600);
        assert!(capped.len() <= 600);
        assert!(capped.contains("=== System & App Summary ==="));
        assert!(capped.contains("Earlier log entries omitted to fit 600 byte support upload limit."));
        assert!(capped.contains("line-119"));
        assert!(!capped.contains("line-000"));
    }

    #[test]
    fn support_payload_uses_windows_source_and_honors_include_diagnostics() {
        let with_diag = build_support_request_payload(
            "dev@example.com".to_string(),
            "bug".to_string(),
            Some("should-fix".to_string()),
            "Crash after stop".to_string(),
            Some(("Resonant-Diagnostics-20261211-000000.txt".to_string(), "Report".to_string())),
        );
        assert_eq!(with_diag.source, "windows_app");
        assert!(with_diag
            .macos_version
            .as_deref()
            .is_some_and(|v| !v.is_empty()));
        assert_eq!(
            with_diag.diagnostics_filename.as_deref(),
            Some("Resonant-Diagnostics-20261211-000000.txt")
        );
        assert_eq!(with_diag.diagnostics_report.as_deref(), Some("Report"));

        let without_diag = build_support_request_payload(
            "dev@example.com".to_string(),
            "support".to_string(),
            None,
            "Need help".to_string(),
            None,
        );
        let serialized = serde_json::to_value(&without_diag).unwrap();
        assert_eq!(serialized["source"], "windows_app");
        assert!(serialized.get("diagnosticsFilename").is_none());
        assert!(serialized.get("diagnosticsReport").is_none());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn support_submit_posts_without_auth_and_maps_receipt() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();
        std::fs::create_dir_all(&state.paths.logs_dir).unwrap();
        std::fs::write(
            state.paths.logs_dir.join("app.log"),
            format!("{} INFO started cleanly\n", Utc::now().to_rfc3339()),
        )
        .unwrap();

        let captured: Arc<Mutex<Option<(bool, serde_json::Value)>>> = Arc::new(Mutex::new(None));
        let cap_clone = Arc::clone(&captured);
        let app = Router::new().route(
            "/api/support/request",
            post(move |headers: HeaderMap, Json(body): Json<serde_json::Value>| {
                let cap = Arc::clone(&cap_clone);
                async move {
                    let has_auth = headers.contains_key(axum::http::header::AUTHORIZATION);
                    *cap.lock().unwrap() = Some((has_auth, body));
                    Json(json!({
                        "ok": true,
                        "ticketId": "sup_win_42",
                        "state": "webhook_dispatched",
                        "t3Dispatched": true,
                        "diagnosticsAttached": true
                    }))
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let dto = submit_support_with_fallback(
            &state,
            &format!("http://{addr}"),
            "bug".to_string(),
            Some("should-fix".to_string()),
            "Mic check failed".to_string(),
            "user@example.com".to_string(),
            true,
        )
        .await
        .unwrap();
        server_task.abort();

        assert!(dto.ok);
        assert_eq!(dto.ticket_id, "sup_win_42");
        assert_eq!(dto.state, "webhook_dispatched");
        assert!(dto.t3_dispatched);
        assert!(dto.diagnostics_attached);

        let (has_auth, body) = captured.lock().unwrap().take().unwrap();
        assert!(!has_auth, "support request must not send Authorization header");
        assert_eq!(body["source"], "windows_app");
        assert_eq!(body["email"], "user@example.com");
        assert_eq!(body["kind"], "bug");
        assert_eq!(body["severity"], "should-fix");
        assert!(body["macosVersion"].as_str().is_some_and(|s| !s.is_empty()));
        assert!(body["diagnosticsFilename"]
            .as_str()
            .is_some_and(|s| s.starts_with("Resonant-Diagnostics-")));
        assert!(body["diagnosticsReport"]
            .as_str()
            .is_some_and(|s| s.contains("started cleanly")));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn support_submit_falls_back_to_local_file_on_network_error() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

        let app = Router::new().route(
            "/api/support/request",
            post(|| async { (axum::http::StatusCode::INTERNAL_SERVER_ERROR, "down") }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let dto = submit_support_with_fallback(
            &state,
            &format!("http://{addr}"),
            "support".to_string(),
            None,
            "Cannot pair CLI".to_string(),
            "offline@example.com".to_string(),
            false,
        )
        .await
        .unwrap();
        server_task.abort();

        assert!(dto.ok);
        assert_eq!(dto.state, "savedLocally");
        assert!(!dto.t3_dispatched);
        assert!(!dto.diagnostics_attached);
        let saved = state
            .paths
            .logs_dir
            .join(format!("support_{}.json", dto.ticket_id));
        assert!(saved.is_file(), "expected fallback ticket at {}", saved.display());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn support_submit_surfaces_client_rejection_without_saving_locally() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

        let app = Router::new().route(
            "/api/support/request",
            post(|| async {
                (
                    axum::http::StatusCode::BAD_REQUEST,
                    Json(json!({ "error": "Enter a valid email address." })),
                )
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let err = submit_support_with_fallback(
            &state,
            &format!("http://{addr}"),
            "bug".to_string(),
            None,
            "Something broke".to_string(),
            "not-an-email".to_string(),
            false,
        )
        .await
        .expect_err("4xx must surface instead of pretending the request was saved");
        server_task.abort();
        assert_eq!(err.to_string(), "Enter a valid email address.");
        let saved_any = std::fs::read_dir(&state.paths.logs_dir)
            .map(|rd| {
                rd.flatten()
                    .any(|e| e.file_name().to_string_lossy().starts_with("support_"))
            })
            .unwrap_or(false);
        assert!(!saved_any, "rejected request must not be saved as a local ticket");

        let fallback = SupportRequestRejected::from_body(422, "<html>nope</html>");
        assert!(fallback.message.contains("HTTP 422"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn support_submit_returns_error_when_fallback_disk_write_fails() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();
        // Block fallback creation by replacing logs_dir with a regular file.
        if state.paths.logs_dir.exists() {
            std::fs::remove_dir_all(&state.paths.logs_dir).unwrap();
        }
        if let Some(parent) = state.paths.logs_dir.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&state.paths.logs_dir, b"not-a-directory").unwrap();

        let app = Router::new().route(
            "/api/support/request",
            post(|| async { (axum::http::StatusCode::INTERNAL_SERVER_ERROR, "down") }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let err = submit_support_with_fallback(
            &state,
            &format!("http://{addr}"),
            "bug".to_string(),
            Some("should-fix".to_string()),
            "Draft text must not be discarded".to_string(),
            "user@example.com".to_string(),
            false,
        )
        .await
        .expect_err("failed upload + failed disk write must return error to preserve draft");
        server_task.abort();
        let msg = format!("{err:#}");
        assert!(
            msg.contains("Failed to create local support directory")
                || msg.contains("Failed to write local support ticket"),
            "unexpected error context: {msg}"
        );
    }

    #[test]
    fn diagnostics_scrubs_spaced_profile_names_without_swallowing_sentences() {
        let scrubbed = sanitize_log_text(concat!(
            "Opening C:\\Users\\Jane Smith\\AppData\\Local\\Resonant\\db.sqlite\n",
            "Reading \"C:\\Users\\Jane Smith\" failed\n",
            "Reading /User", "s/Jane Smith/Library/Logs/resonant.log\n",
            "Opening C:\\Users\\Jane O'Connor\\file.txt\n",
            "Reading 'C:\\Users\\Jane O'Connor\\file.txt' failed\n",
            "Reading \"C:\\Users\\Jane O'Connor\" failed\n",
            "Reading 'C:\\Users\\Jane O'Connor' failed\n",
            "Opened C:\\Users\\O'Connor today\n",
            "Checked 'C:\\Users\\bob' now\n",
            "Read C:\\Users\\JaneDoe\\AppData\\Local\\Temp and /User", "s/bob/notes.md\n",
            "Failed in /User", "s/alice and /User", "s/bob/notes.md\n",
            "Checked /User", "s/alice is missing /tmp/other.txt",
        ));
        assert!(!scrubbed.contains("Jane Smith"));
        assert!(!scrubbed.contains("Smith"));
        assert!(!scrubbed.contains("O'Connor"));
        assert!(!scrubbed.contains("Connor"));
        assert!(!scrubbed.contains("JaneDoe"));
        assert!(!scrubbed.contains("alice"));
        assert!(!scrubbed.contains("bob"));
        assert!(scrubbed.contains("C:\\Users\\[REDACTED]\\AppData\\Local\\Resonant\\db.sqlite"));
        assert!(scrubbed.contains("\"C:\\Users\\[REDACTED]\" failed"));
        assert!(scrubbed.contains("/Users/[REDACTED]/Library/Logs/resonant.log"));
        assert!(scrubbed.contains("C:\\Users\\[REDACTED]\\file.txt"));
        assert!(scrubbed.contains("'C:\\Users\\[REDACTED]\\file.txt' failed"));
        assert!(scrubbed.contains("\"C:\\Users\\[REDACTED]\" failed"));
        assert!(scrubbed.contains("'C:\\Users\\[REDACTED]' failed"));
        assert!(scrubbed.contains("Opened C:\\Users\\[REDACTED] today"));
        assert!(scrubbed.contains("Checked 'C:\\Users\\[REDACTED]' now"));
        assert!(scrubbed.contains("C:\\Users\\[REDACTED]\\AppData\\Local\\Temp and /Users/[REDACTED]/notes.md"));
        assert!(scrubbed.contains("Failed in /Users/[REDACTED] and /Users/[REDACTED]/notes.md"));
        assert!(scrubbed.contains("Checked /Users/[REDACTED] is missing /tmp/other.txt"));
    }

    #[test]
    fn diagnostics_redacts_multiline_sensitive_records_and_drops_truncated_orphans() {
        let scrubbed = sanitize_log_text(
            "2026-12-11T00:00:00Z INFO resonant::dictation: dictation: Spoken sentence one\n\
             spoken sentence two without label\n\
             spoken sentence three with secret\n\
             2026-12-11T00:00:01Z INFO resonant::paste: Paste target title=Secret Document,placeholder=Body\n\
             second line of placeholder text\n\
             2026-12-11T00:00:02Z INFO resonant::paste: target title=Multiline Title Secret\n\
             title continuation line,placeholder=Secret Hint\n\
             placeholder continuation line\n\
             2026-12-11T00:00:03Z INFO resonant::paste: title=\n\
             empty title line two\n\
             ,placeholder=hint line\n\
             2026-12-11T00:00:04Z INFO resonant::paste: title=[REDACTED] Client A\n\
             ,placeholder=secret placeholder\n\
             2026-12-11T00:00:05Z INFO resonant::dictation: dictation: [REDACTED] spoken tail\n\
             continuation after prefixed redaction\n\
             2026-12-11T00:00:06Z INFO resonant::app: Healthy diagnostic event ok=true",
        );
        assert!(!scrubbed.contains("Spoken sentence one"));
        assert!(!scrubbed.contains("spoken sentence two"));
        assert!(!scrubbed.contains("spoken sentence three"));
        assert!(!scrubbed.contains("Secret Document"));
        assert!(!scrubbed.contains("second line of placeholder"));
        assert!(!scrubbed.contains("Multiline Title Secret"));
        assert!(!scrubbed.contains("title continuation line"));
        assert!(!scrubbed.contains("Secret Hint"));
        assert!(!scrubbed.contains("placeholder continuation line"));
        assert!(!scrubbed.contains("empty title line two"));
        assert!(!scrubbed.contains("hint line"));
        assert!(!scrubbed.contains("Client A"));
        assert!(!scrubbed.contains("secret placeholder"));
        assert!(!scrubbed.contains("spoken tail"));
        assert!(!scrubbed.contains("continuation after prefixed redaction"));
        assert!(scrubbed.contains("Healthy diagnostic event ok=true"));

        let empty_tail_dictation = sanitize_log_text(
            "2026-12-11T00:00:00Z INFO resonant::dictation: dictation:\n\
             hidden spoken line on line two\n\
             2026-12-11T00:00:01Z INFO resonant::app: Visible after timestamp",
        );
        assert!(!empty_tail_dictation.contains("hidden spoken line"));
        assert!(empty_tail_dictation.contains("Visible after timestamp"));

        let tmp = TempDir::new().unwrap();
        let now = Utc::now();
        let t1 = (now - ChronoDuration::minutes(3)).to_rfc3339();
        let t2 = (now - ChronoDuration::minutes(2)).to_rfc3339();
        let t3 = (now - ChronoDuration::minutes(1)).to_rfc3339();
        // Force tail truncation inside the prefix before the first retained timestamp.
        let prefix = format!(
            "{t1} INFO resonant::dictation: dictation: {}\n\
             truncated orphan continuation spoken text that must be dropped\n",
            "x".repeat(200)
        );
        let kept = format!(
            "{t2} INFO resonant::dictation: dictation: second secret line one\n\
             second secret continuation line two\n\
             {t3} INFO resonant::app: tail kept ok=true\n"
        );
        let full = format!("{prefix}{kept}");
        std::fs::write(tmp.path().join("resonant.log"), &full).unwrap();

        let lines = collect_sanitized_file_log_lines_with_tail_cap(
            tmp.path(),
            &[],
            now,
            SUPPORT_LOG_WINDOW_MINUTES,
            SUPPORT_LOG_MAX_LINES,
            kept.len() as u64 + 18,
        );
        let joined = lines.join("\n");
        assert!(!joined.contains("orphan continuation"));
        assert!(!joined.contains("second secret line one"));
        assert!(!joined.contains("second secret continuation"));
        assert!(joined.contains("tail kept ok=true"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn process_log_sink_captures_production_subscriber_is_bounded_and_privacy_filtered() {
        let ring = ProcessLogRing::with_capacity(3);
        let now = Utc::now();
        let t1 = (now - ChronoDuration::seconds(30)).to_rfc3339();
        let t2 = (now - ChronoDuration::seconds(20)).to_rfc3339();
        let t3 = (now - ChronoDuration::seconds(10)).to_rfc3339();
        let t4 = (now - ChronoDuration::seconds(5)).to_rfc3339();
        ring.push_bytes(b"orphan line before any timestamp\n");
        ring.push_bytes(
            format!(
                "\x1b[2m{t1}\x1b[0m INFO first-evicted\n\
                 {t2} INFO dictation: hidden ring spoken 1\n\
                 hidden ring spoken 2\n\
                 {t3} INFO kept-line C:\\Users\\Jane Smith\\file.txt\n\
                 {t4} INFO latest-line ok=true\n"
            )
            .as_bytes(),
        );
        let collected = collect_sanitized_process_log_lines(&ring, &[], now, 30, 10);
        // Whole-record eviction pops t2's 2-line record intact before pushing t4.
        assert_eq!(collected.len(), 2, "ring must evict complete records within capacity");
        let joined_ring = collected.join("\n");
        assert!(!joined_ring.contains("orphan line"));
        assert!(!joined_ring.contains("first-evicted"));
        assert!(!joined_ring.contains("hidden ring spoken 1"));
        assert!(!joined_ring.contains("hidden ring spoken 2"));
        assert!(!joined_ring.contains("Jane Smith"));
        assert!(joined_ring.contains("C:\\Users\\[REDACTED]\\file.txt"));
        assert!(joined_ring.contains("latest-line ok=true"));

        // Verify whole-record eviction never leaves a custom-key multiline credential fragment,
        // and an oversized single record stays bounded without orphaning its header.
        let custom_ring = ProcessLogRing::with_capacity(3);
        custom_ring.push_bytes(
            format!(
                "{t1} INFO startup-ok\n\
                 {t2} INFO X-Custom-Secret: \"custom-secret-line-1\n\
                 custom-secret-line-2\"\n\
                 {t3} INFO healthy-1\n\
                 {t4} INFO healthy-2\n"
            )
            .as_bytes(),
        );
        let custom_lines = collect_sanitized_process_log_lines(
            &custom_ring,
            &["X-Custom-Secret".to_string()],
            now,
            30,
            10,
        );
        let joined_custom = custom_lines.join("\n");
        assert!(!joined_custom.contains("custom-secret-line-1"));
        assert!(!joined_custom.contains("custom-secret-line-2"));
        assert!(joined_custom.contains("healthy-1"));
        assert!(joined_custom.contains("healthy-2"));

        let oversized_ring = ProcessLogRing::with_capacity(3);
        oversized_ring.push_bytes(
            format!(
                "{t1} INFO big-header\n\
                 continuation-1\n\
                 continuation-2\n\
                 continuation-3-dropped\n"
            )
            .as_bytes(),
        );
        let oversized_lines = collect_sanitized_process_log_lines(&oversized_ring, &[], now, 30, 10);
        assert_eq!(oversized_lines.len(), 3);
        assert!(oversized_lines[0].contains("big-header"));
        assert!(!oversized_lines.join("\n").contains("continuation-3-dropped"));

        // Verify live emission through the production subscriber builder feeds
        // `build_support_diagnostic_report` with zero `.log` files in `logs_dir`.
        let tmp = TempDir::new().unwrap();
        let state = AppState::new(
            AppPaths::from_root(tmp.path()),
            tokio::runtime::Handle::current(),
        )
        .unwrap();
        let marker = format!("live-diag-probe-{}", Uuid::new_v4());
        let subscriber = build_process_log_subscriber(EnvFilter::new("info"));
        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(
                probe = %marker,
                path = %r"C:\Users\Jane Smith\AppData",
                debug_path = r"C:\Users\Jane Smith\AppData",
                "production logger probe"
            );
            tracing::info!("dictation: live secret line one\nlive secret line two");
        });

        let (_, report) = build_support_diagnostic_report(&state, Utc::now());
        assert!(report.contains(&marker));
        assert!(report.contains(r"C:\Users\[REDACTED]\AppData"));
        assert!(report.contains(r"C:\\Users\\[REDACTED]\\AppData"));
        assert!(!report.contains("Jane Smith"));
        assert!(!report.contains("live secret line one"));
        assert!(!report.contains("live secret line two"));

        state
            .settings
            .update(|s| {
                s.hipaa_mode = true;
            })
            .unwrap();
        let (_, hipaa_report) = build_support_diagnostic_report(&state, Utc::now());
        assert!(!hipaa_report.contains(&marker));
        assert!(hipaa_report.contains("Detailed process logs omitted because HIPAA mode is enabled."));
    }
}
