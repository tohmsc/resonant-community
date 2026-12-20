//! Fast meeting boundary helpers for Windows:
//! 1. WinEvent-driven wakeup (`WinEventWakeup`) so foreground/title/destroy
//!    transitions wake the detector immediately instead of waiting for a 3s poll.
//! 2. Pre-join lobby + WASAPI capture gating (`should_auto_start_windows_meeting`)
//!    so idle browser tabs and waiting rooms never false-start.
//! 3. Tail-transcript closure & glitch-veto scoring (`assess_transcript_closure`)
//!    over the last 25s of `MeetingUtterance`s.
//! 4. Calendar disambiguation, call-identity tracking, and back-to-back handoff gating.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Duration, Utc};
use tokio::sync::Notify;
use url::Url;
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, EVENT_OBJECT_DESTROY, EVENT_OBJECT_NAMECHANGE, EVENT_SYSTEM_FOREGROUND,
    GetMessageW, MSG, OBJID_WINDOW, PM_NOREMOVE, PeekMessageW, PostThreadMessageW, TranslateMessage,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WM_QUIT,
};

use crate::meetings::calendar::CalendarEvent;
use crate::meetings::detector::{DetectedMeetingApp, is_likely_lobby_title};
use crate::meetings::recorder::MeetingUtterance;

const WINDOW_SECS: f64 = 25.0;
const MUTUAL_GAP_SECS: f64 = 12.0;
const MAX_FAREWELL_WORDS: usize = 14;
const WINEVENT_THROTTLE_MS: u64 = 200;

const GLITCH_VETO_PHRASES: &[&str] = &[
    "can you hear me",
    "you froze",
    "youre frozen",
    "you are frozen",
    "breaking up",
    "cutting out",
    "let me rejoin",
    "ill rejoin",
    "i will rejoin",
    "rejoining",
    "my audio died",
    "lost audio",
    "switching headphones",
    "airpods died",
    "hold on one sec",
    "one second",
    "be right back",
    "brb",
    "connection dropped",
];

const ANTI_FAREWELL_GUARD_PHRASES: &[&str] = &[
    "before we say bye",
    "dont say bye",
    "do not say bye",
    "not goodbye",
    "almost forgot",
];

const FAREWELL_PHRASES: &[&str] = &[
    "good bye",
    "bye bye",
    "see you",
    "see ya",
    "talk soon",
    "talk to you",
    "take care",
    "have a good one",
    "have a good day",
    "have a great day",
    "have a good weekend",
    "have a nice day",
    "good night",
    "thanks everyone",
    "thank you everyone",
    "gotta run",
    "catch you later",
    "speak soon",
    "talk later",
];

const FAREWELL_WORDS: &[&str] = &["bye", "goodbye", "ciao", "cheers", "goodnight"];

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TranscriptClosureAssessment {
    pub has_mutual_farewell: bool,
    pub has_single_farewell: bool,
    pub has_glitch_veto: bool,
}

/// Inspects the recent tail of live utterances for reciprocal human farewells
/// vs. technical-drop / reconnect cues. Never ends a meeting by itself.
pub fn assess_transcript_closure(
    utterances: &[MeetingUtterance],
    now_secs: f64,
) -> TranscriptClosureAssessment {
    let mut local_times: Vec<f64> = Vec::new();
    let mut remote_times: Vec<f64> = Vec::new();
    let mut has_glitch_veto = false;

    for utterance in utterances {
        let age = now_secs - utterance.offset_seconds;
        if !(-2.0..=WINDOW_SECS).contains(&age) {
            continue;
        }
        let normalized = normalize_text(&utterance.text);
        if normalized.is_empty() {
            continue;
        }
        if contains_phrase(&normalized, GLITCH_VETO_PHRASES) {
            has_glitch_veto = true;
        }
        if !is_farewell_text(&normalized) {
            continue;
        }
        let is_local = utterance.source.eq_ignore_ascii_case("mic")
            || utterance.speaker.eq_ignore_ascii_case("you");
        if is_local {
            local_times.push(utterance.offset_seconds);
        } else {
            remote_times.push(utterance.offset_seconds);
        }
    }

    let has_mutual_farewell = local_times.iter().any(|local| {
        remote_times
            .iter()
            .any(|remote| (local - remote).abs() <= MUTUAL_GAP_SECS)
    });
    let has_single_farewell = !local_times.is_empty() || !remote_times.is_empty();

    TranscriptClosureAssessment {
        has_mutual_farewell,
        has_single_farewell,
        has_glitch_veto,
    }
}

/// Grace period before falling back to a join-prompt toast when auto-start is enabled
/// but the detected non-lobby call window does not yet hold the microphone (mirrors macOS 1.5s mic debounce).
pub const AUTO_START_MIC_SETTLE_DELAY: std::time::Duration =
    std::time::Duration::from_millis(1500);
pub const MEETING_POLL_IDLE: std::time::Duration = std::time::Duration::from_secs(3);
pub const MEETING_POLL_FAST: std::time::Duration = std::time::Duration::from_millis(500);
pub const MEETING_POLL_MIC_WAIT: std::time::Duration = std::time::Duration::from_millis(1500);

/// Gates Windows meeting auto-start against pre-join lobbies and idle windows.
pub fn should_auto_start_windows_meeting(window_title: &str, mic_active: Option<bool>) -> bool {
    if is_likely_lobby_title(window_title) {
        return false;
    }
    mic_active != Some(false)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowsMeetingEntryAction {
    None,
    AutoStart,
    WaitForMicSettle,
    ShowJoinPrompt,
}

#[derive(Debug, Clone, Copy)]
pub struct WindowsMeetingEntryInput<'a> {
    pub window_title: &'a str,
    pub auto_start_enabled: bool,
    pub join_prompt_enabled: bool,
    pub is_dismissed: bool,
    pub has_handoff: bool,
    pub already_auto_started: bool,
    pub allow_auto_rejoin: bool,
    pub already_prompted: bool,
    pub mic_active: Option<bool>,
    pub mic_veto_elapsed: std::time::Duration,
}

/// Evaluates whether an idle detected meeting window should auto-start immediately, wait briefly
/// for microphone capture to spin up, fall back to a join prompt, or stay quiet.
pub fn decide_windows_meeting_entry(
    input: WindowsMeetingEntryInput<'_>,
) -> WindowsMeetingEntryAction {
    if input.is_dismissed {
        return WindowsMeetingEntryAction::None;
    }

    if is_likely_lobby_title(input.window_title) {
        // Pre-join lobbies wait silently rather than sending an unsolicited join prompt toast.
        return WindowsMeetingEntryAction::None;
    }

    if input.auto_start_enabled {
        let can_attempt = input.has_handoff
            || !input.already_auto_started
            || (input.allow_auto_rejoin && input.mic_active == Some(true));
        if !can_attempt {
            return WindowsMeetingEntryAction::None;
        }
        if should_auto_start_windows_meeting(input.window_title, input.mic_active) {
            return WindowsMeetingEntryAction::AutoStart;
        }
        if input.join_prompt_enabled && !input.already_prompted {
            return if input.mic_veto_elapsed >= AUTO_START_MIC_SETTLE_DELAY {
                WindowsMeetingEntryAction::ShowJoinPrompt
            } else {
                WindowsMeetingEntryAction::WaitForMicSettle
            };
        }
        return WindowsMeetingEntryAction::None;
    }

    if input.join_prompt_enabled && !input.already_prompted {
        WindowsMeetingEntryAction::ShowJoinPrompt
    } else {
        WindowsMeetingEntryAction::None
    }
}

/// Chooses the Windows meeting detector poll interval: fast (500ms) during active countdowns,
/// handoffs, or mic-settle checks; 1.5s while a candidate call window is awaiting mic capture;
/// 3s otherwise to keep idle CPU low.
pub fn windows_meeting_poll_interval(
    pending_auto_stop: bool,
    pending_handoff: bool,
    awaiting_processing_rejoin: bool,
    waiting_for_mic_settle: bool,
    awaiting_auto_start_mic: bool,
) -> std::time::Duration {
    if pending_auto_stop
        || pending_handoff
        || awaiting_processing_rejoin
        || waiting_for_mic_settle
    {
        MEETING_POLL_FAST
    } else if awaiting_auto_start_mic {
        MEETING_POLL_MIC_WAIT
    } else {
        MEETING_POLL_IDLE
    }
}

const GENERIC_CALL_TITLES: &[&str] = &[
    "zoom",
    "zoom meeting",
    "zoom workplace",
    "microsoft teams",
    "teams",
    "google meet",
    "meet",
    "webex",
    "slack",
    "slack huddle",
    "huddle",
    "discord",
    "call",
    "meeting",
];

const ZOHO_ROOM_QUERY_KEYS: &[&str] = &[
    "id",
    "key",
    "meeting",
    "meetingid",
    "meeting_id",
    "meetingkey",
    "meeting_key",
    "sessionid",
    "session_id",
    "roomid",
    "room_id",
];

/// Normalizes a meeting URL so exact room identity can be matched across browser titles and calendar invites.
pub fn normalize_meeting_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let with_scheme = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let parsed = Url::parse(&with_scheme).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    if !host.contains('.') {
        return None;
    }

    let trimmed_path = parsed.path().trim_matches('/');
    if host == "zoom.us" || host.ends_with(".zoom.us") {
        if let Some(meeting_id) = normalized_zoom_meeting_id(trimmed_path) {
            return Some(format!("https://zoom.us/meeting/{meeting_id}"));
        }
    }

    let normalized_path = if host == "meet.google.com" {
        trimmed_path.to_ascii_lowercase()
    } else {
        trimmed_path.to_string()
    };

    let mut out = if normalized_path.is_empty() {
        format!("https://{host}")
    } else {
        format!("https://{host}/{normalized_path}")
    };

    if host == "meeting.zoho.com" || host == "meet.zoho.com" {
        let mut pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .filter_map(|(k, v)| {
                let lower = k.to_ascii_lowercase();
                if ZOHO_ROOM_QUERY_KEYS.contains(&lower.as_str()) {
                    Some((lower, v.trim().to_string()))
                } else {
                    None
                }
            })
            .collect();
        pairs.sort();
        if !pairs.is_empty() {
            let query: String = pairs
                .into_iter()
                .map(|(k, v)| format!("{k}={v}"))
                .collect::<Vec<_>>()
                .join("&");
            out.push('?');
            out.push_str(&query);
        }
    }

    Some(out)
}

fn normalized_zoom_meeting_id(trimmed_path: &str) -> Option<String> {
    let segments: Vec<&str> = trimmed_path.split('/').filter(|s| !s.is_empty()).collect();
    for (idx, segment) in segments.iter().enumerate() {
        let lower = segment.to_ascii_lowercase();
        if lower == "j" || lower == "wc" {
            for candidate in &segments[idx + 1..] {
                if candidate.len() >= 9 && candidate.chars().all(|c| c.is_ascii_digit()) {
                    return Some((*candidate).to_string());
                }
            }
        }
    }
    None
}

fn extract_host(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let with_scheme = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    Url::parse(&with_scheme)
        .ok()
        .and_then(|u| u.host_str().map(|h| h.to_ascii_lowercase()))
}

fn hosts_match(lhs: &str, rhs: &str) -> bool {
    if lhs == rhs {
        return true;
    }
    lhs.ends_with(&format!(".{rhs}")) || rhs.ends_with(&format!(".{lhs}"))
}

fn provider_terms(app_name: &str) -> &'static [&'static str] {
    let lower = app_name.trim().to_ascii_lowercase();
    if lower.contains("zoom") {
        &["zoom"]
    } else if lower.contains("google meet") {
        &["meet.google.com", "google meet"]
    } else if lower.contains("teams") {
        &["teams", "microsoft teams"]
    } else if lower.contains("webex") {
        &["webex"]
    } else if lower.contains("slack") || lower.contains("huddle") {
        &["slack", "huddle"]
    } else if lower.contains("discord") {
        &["discord"]
    } else {
        &[]
    }
}

fn is_clock_timer_token(token: &str) -> bool {
    let trimmed = token.trim_matches(|ch: char| !ch.is_ascii_alphanumeric() && ch != ':');
    let parts: Vec<&str> = trimmed.split(':').collect();
    match parts.as_slice() {
        [first, second] => {
            (1..=2).contains(&first.len())
                && first.chars().all(|c| c.is_ascii_digit())
                && second.len() == 2
                && second.chars().all(|c| c.is_ascii_digit())
        }
        [hours, mins, secs] => {
            (1..=2).contains(&hours.len())
                && hours.chars().all(|c| c.is_ascii_digit())
                && mins.len() == 2
                && mins.chars().all(|c| c.is_ascii_digit())
                && secs.len() == 2
                && secs.chars().all(|c| c.is_ascii_digit())
        }
        _ => false,
    }
}

fn is_volatile_bracket_segment(inner: &str) -> bool {
    let trimmed = inner.trim();
    if trimmed.is_empty() {
        return true;
    }
    if trimmed.chars().all(|c| c.is_ascii_digit()) {
        return true;
    }
    if is_clock_timer_token(trimmed) {
        return true;
    }
    let words: Vec<String> = normalize_text(trimmed)
        .split_whitespace()
        .map(str::to_string)
        .collect();
    match words.as_slice() {
        [single] => matches!(single.as_str(), "recording" | "live" | "muted"),
        [count, noun] if count.chars().all(|c| c.is_ascii_digit()) => matches!(
            noun.as_str(),
            "participant" | "participants" | "person" | "people" | "attendee" | "attendees"
        ),
        [a, b] if a == "in" && b == "call" => true,
        _ => false,
    }
}

fn strip_volatile_bracketed_segments(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let chars: Vec<char> = raw.chars().collect();
    let mut idx = 0;
    while idx < chars.len() {
        let close = match chars[idx] {
            '(' => Some(')'),
            '[' => Some(']'),
            _ => None,
        };
        if let Some(close_ch) = close {
            if let Some(rel_end) = chars[idx + 1..].iter().position(|&c| c == close_ch) {
                let end = idx + 1 + rel_end;
                let inner: String = chars[idx + 1..end].iter().collect();
                if is_volatile_bracket_segment(&inner) {
                    out.push(' ');
                    idx = end + 1;
                    continue;
                }
            }
        }
        out.push(chars[idx]);
        idx += 1;
    }
    out
}

fn is_duration_unit_token(token: &str) -> bool {
    let lower = token.to_ascii_lowercase();
    let Some(unit) = lower.chars().last() else {
        return false;
    };
    if !matches!(unit, 'h' | 'm' | 's') {
        return false;
    }
    let digits = &lower[..lower.len() - 1];
    !digits.is_empty() && digits.len() <= 3 && digits.chars().all(|c| c.is_ascii_digit())
}

/// Strips ticking call timers, unread badge counts, and live participant counters from window titles
/// so per-second UI updates stay collapsed onto a single call identity.
pub fn normalize_window_title_for_identity(raw_title: &str) -> String {
    let unbracketed = strip_volatile_bracketed_segments(raw_title);
    let raw_tokens: Vec<&str> = unbracketed.split_whitespace().collect();
    let mut kept_tokens: Vec<&str> = Vec::with_capacity(raw_tokens.len());

    let mut idx = 0;
    while idx < raw_tokens.len() {
        let tok = raw_tokens[idx];
        let cleaned = tok.trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != ':');
        if cleaned.is_empty() {
            idx += 1;
            continue;
        }
        if is_clock_timer_token(cleaned) {
            idx += 1;
            continue;
        }
        // Strip consecutive duration counter runs like `1h 05m 12s` or `4m 12s`.
        if is_duration_unit_token(cleaned) {
            let mut end = idx + 1;
            while end < raw_tokens.len() {
                let next_cleaned =
                    raw_tokens[end].trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != ':');
                if is_duration_unit_token(next_cleaned) {
                    end += 1;
                } else {
                    break;
                }
            }
            if end - idx >= 2
                || (idx + 1 == raw_tokens.len() && !kept_tokens.is_empty())
                    && matches!(
                        cleaned.chars().last().map(|c| c.to_ascii_lowercase()),
                        Some('s' | 'm')
                    )
            {
                idx = end;
                continue;
            }
        }
        // Strip `<count> participants/people/attendees` tokens.
        if cleaned.chars().all(|c| c.is_ascii_digit()) && idx + 1 < raw_tokens.len() {
            let next_norm = normalize_text(raw_tokens[idx + 1]);
            if matches!(
                next_norm.as_str(),
                "participant"
                    | "participants"
                    | "person"
                    | "people"
                    | "attendee"
                    | "attendees"
            ) {
                idx += 2;
                continue;
            }
        }
        if matches!(cleaned.to_ascii_lowercase().as_str(), "recording") && idx + 1 == raw_tokens.len()
        {
            idx += 1;
            continue;
        }
        kept_tokens.push(tok);
        idx += 1;
    }

    normalize_text(&kept_tokens.join(" "))
}

fn normalized_distinct_call_title(raw_title: &str) -> Option<String> {
    let normalized = normalize_window_title_for_identity(raw_title);
    if normalized.is_empty() || GENERIC_CALL_TITLES.contains(&normalized.as_str()) {
        None
    } else {
        Some(normalized)
    }
}

fn calendar_event_score(detected: &DetectedMeetingApp, event: &CalendarEvent) -> i32 {
    let mut score = 0;

    let det_norm = normalized_detected_own_url(detected);
    let ev_norm = event.url.as_deref().and_then(normalize_meeting_url);
    if let (Some(det_norm), Some(ev_norm)) = (det_norm.as_deref(), ev_norm.as_deref()) {
        if det_norm == ev_norm {
            score += 30;
        } else {
            return 0;
        }
    } else if let (Some(det_raw), Some(ev_raw)) = (detected.conferencing_url.as_deref(), event.url.as_deref()) {
        if let (Some(dh), Some(eh)) = (extract_host(det_raw), extract_host(ev_raw)) {
            if hosts_match(&dh, &eh) {
                score += 8;
            }
        }
    }

    let mut searchable = event.title.to_ascii_lowercase();
    if let Some(loc) = event.location.as_deref() {
        searchable.push(' ');
        searchable.push_str(&loc.to_ascii_lowercase());
    }
    if let Some(url) = event.url.as_deref() {
        searchable.push(' ');
        searchable.push_str(&url.to_ascii_lowercase());
    }

    if provider_terms(&detected.app_name)
        .iter()
        .any(|term| searchable.contains(term))
    {
        score += 4;
    }

    let stop_words = ["zoom", "meeting", "meet", "google", "microsoft", "teams", "call", "com"];
    let title_norm = normalize_text(&detected.window_title);
    if title_norm.split_whitespace().any(|tok| {
        tok.len() >= 3 && !stop_words.contains(&tok) && searchable.contains(tok)
    }) {
        score += 2;
    }

    score
}

fn should_prefer_calendar_event(
    candidate: &CalendarEvent,
    candidate_start: DateTime<Utc>,
    candidate_end: DateTime<Utc>,
    current: &CalendarEvent,
    current_start: DateTime<Utc>,
    current_end: DateTime<Utc>,
    now: DateTime<Utc>,
    completed_event_ids: &HashSet<String>,
) -> bool {
    let cand_done = completed_event_ids.contains(&candidate.id);
    let curr_done = completed_event_ids.contains(&current.id);
    if cand_done != curr_done {
        return !cand_done;
    }

    let cand_ongoing = candidate_end > now;
    let curr_ongoing = current_end > now;
    if cand_ongoing != curr_ongoing {
        return cand_ongoing;
    }

    let cand_dist = (candidate_start - now).num_seconds().abs();
    let curr_dist = (current_start - now).num_seconds().abs();
    if (cand_dist - curr_dist).abs() > 1 {
        return cand_dist < curr_dist;
    }

    candidate_start > current_start
}

/// Selects the best matching active/upcoming calendar event for a detected call while breaking ties
/// against already-completed meetings and older overlapping events.
pub fn match_calendar_event<'a>(
    detected: &DetectedMeetingApp,
    events: &'a [CalendarEvent],
    now: DateTime<Utc>,
    completed_event_ids: &HashSet<String>,
) -> Option<&'a CalendarEvent> {
    let mut best: Option<(&'a CalendarEvent, DateTime<Utc>, DateTime<Utc>, i32)> = None;

    for ev in events {
        let Ok(start) = DateTime::parse_from_rfc3339(&ev.start).map(|d| d.with_timezone(&Utc)) else {
            continue;
        };
        let Ok(end) = DateTime::parse_from_rfc3339(&ev.end).map(|d| d.with_timezone(&Utc)) else {
            continue;
        };
        if now < start - Duration::minutes(10) || now > end + Duration::minutes(15) {
            continue;
        }
        let score = calendar_event_score(detected, ev);
        if score <= 0 {
            continue;
        }
        match best {
            None => best = Some((ev, start, end, score)),
            Some((_, _, _, best_score)) if score > best_score => {
                best = Some((ev, start, end, score));
            }
            Some((curr_ev, curr_start, curr_end, best_score)) if score == best_score => {
                if should_prefer_calendar_event(
                    ev,
                    start,
                    end,
                    curr_ev,
                    curr_start,
                    curr_end,
                    now,
                    completed_event_ids,
                ) {
                    best = Some((ev, start, end, score));
                }
            }
            _ => {}
        }
    }

    best.map(|(ev, _, _, _)| ev)
}

pub const PROMPT_REPROMPT_COOLDOWN_SECS: i64 = 15 * 60;
pub const PROMPT_DISMISSED_FALLBACK_TTL_SECS: i64 = 2 * 60 * 60;
pub const PROMPT_CALENDAR_END_GRACE_SECS: i64 = 10 * 60;

/// Normalizes the meeting URL directly attributable to the detected call itself
/// (explicit conferencing URL first, otherwise a Google Meet room code inferred from its title).
pub fn normalized_detected_own_url(detected: &DetectedMeetingApp) -> Option<String> {
    detected
        .conferencing_url
        .as_deref()
        .and_then(normalize_meeting_url)
        .or_else(|| {
            detected
                .app_name
                .trim()
                .eq_ignore_ascii_case("Google Meet")
                .then(|| {
                    crate::meetings::detector::extract_google_meet_code(
                        &detected.window_title.to_ascii_lowercase(),
                    )
                    .map(|code| format!("https://meet.google.com/{code}"))
                })
                .flatten()
        })
}

fn normalized_detected_meeting_url(
    detected: &DetectedMeetingApp,
    matched_event: Option<&CalendarEvent>,
) -> Option<String> {
    normalized_detected_own_url(detected).or_else(|| {
        matched_event
            .and_then(|ev| ev.url.as_deref())
            .and_then(normalize_meeting_url)
    })
}

/// Normalized identity keys for call join-prompt deduplication and dismissal persistence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PromptIdentity {
    pub calendar_key: Option<String>,
    pub url_key: Option<String>,
    pub app_key: Option<String>,
    pub signature: String,
    pub suppression_key: String,
    pub calendar_end: Option<DateTime<Utc>>,
    pub is_calendar_only: bool,
    pub is_mic_only_fallback: bool,
}

impl PromptIdentity {
    pub fn from_detected(
        detected: &DetectedMeetingApp,
        matched_event: Option<&CalendarEvent>,
        is_mic_only_fallback: bool,
    ) -> Self {
        let is_calendar_only = detected.process_hint.eq_ignore_ascii_case("calendar");
        let calendar_key = matched_event.and_then(|ev| {
            let trimmed = ev.id.trim().to_ascii_lowercase();
            (!trimmed.is_empty()).then(|| format!("cal::{trimmed}"))
        });
        let url_key = normalized_detected_meeting_url(detected, matched_event)
            .map(|url| format!("url::{url}"));
        let app_norm = detected.app_name.trim().to_ascii_lowercase();
        let app_key = (!is_calendar_only && !app_norm.is_empty()).then(|| app_norm.clone());
        let calendar_end = matched_event
            .and_then(|ev| DateTime::parse_from_rfc3339(&ev.end).ok())
            .map(|dt| dt.with_timezone(&Utc));

        let signature = calendar_key
            .clone()
            .or_else(|| url_key.clone())
            .or_else(|| {
                normalized_distinct_call_title(&detected.window_title)
                    .map(|title| format!("title::{app_norm}::{title}"))
            })
            .unwrap_or_else(|| format!("app::{app_norm}"));

        let suppression_key = calendar_key
            .clone()
            .or_else(|| url_key.clone())
            .unwrap_or_else(|| format!("app::{app_norm}"));

        Self {
            calendar_key,
            url_key,
            app_key,
            signature,
            suppression_key,
            calendar_end,
            is_calendar_only,
            is_mic_only_fallback,
        }
    }

    pub fn calendar_only(event: &CalendarEvent) -> Self {
        let det = DetectedMeetingApp {
            app_name: "Calendar".to_string(),
            window_title: event.title.clone(),
            process_hint: "calendar".to_string(),
            conferencing_url: event.url.clone(),
            can_start_room_mode: false,
        };
        Self::from_detected(&det, Some(event), false)
    }

    pub fn stable_keys(&self) -> Vec<String> {
        let mut keys = Vec::new();
        if let Some(cal) = &self.calendar_key {
            keys.push(cal.clone());
        }
        if let Some(url) = &self.url_key {
            keys.push(url.clone());
        }
        keys
    }

    pub fn has_stable_identity(&self) -> bool {
        self.calendar_key.is_some() || self.url_key.is_some()
    }

    pub fn app_suppression_key(&self) -> Option<String> {
        self.app_key.as_ref().map(|app| format!("app::{app}"))
    }
}

#[derive(Debug, Clone)]
struct DismissedPromptState {
    calendar_key: Option<String>,
    app_key: Option<String>,
    suppressed_until: DateTime<Utc>,
    survives_detection_drop: bool,
    was_mic_only_fallback: bool,
}

#[derive(Debug, Clone)]
struct PromptCooldownState {
    prompted_at: DateTime<Utc>,
    calendar_key: Option<String>,
}

#[derive(Debug, Clone)]
struct AppPromptCooldownState {
    prompted_at: DateTime<Utc>,
    calendar_key: Option<String>,
    was_mic_fallback: bool,
}

/// Stateful tracker for call-join prompts, dismissals, mic releases, and calendar reminders.
#[derive(Debug, Default)]
pub struct CallPromptTracker {
    recent_prompted_by_key: HashMap<String, PromptCooldownState>,
    recent_prompted_by_app: HashMap<String, AppPromptCooldownState>,
    recorded_prompt_keys: HashSet<String>,
    recorded_calendar_key: Option<String>,
    recorded_apps: HashSet<String>,
    dismissed_by_key: HashMap<String, DismissedPromptState>,
    suppressed_calendar_toasts: HashMap<String, DateTime<Utc>>,
}

impl CallPromptTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn dismissed_deadline(identity: &PromptIdentity, now: DateTime<Utc>) -> DateTime<Utc> {
        let fallback = now + Duration::seconds(PROMPT_DISMISSED_FALLBACK_TTL_SECS);
        match identity.calendar_end {
            Some(end) => (end + Duration::seconds(PROMPT_CALENDAR_END_GRACE_SECS)).max(fallback),
            None => fallback,
        }
    }

    fn conflicts_with_distinct_calendar(
        meeting_calendar_key: Option<&str>,
        stored_calendar_key: Option<&str>,
    ) -> bool {
        match (meeting_calendar_key, stored_calendar_key) {
            (Some(a), Some(b)) => a != b,
            _ => false,
        }
    }

    fn matched_entry<'a, T>(
        identity: &PromptIdentity,
        table: &'a HashMap<String, T>,
        cal_fn: impl Fn(&T) -> Option<&str>,
    ) -> Option<&'a T> {
        if let Some(cal_key) = identity.calendar_key.as_deref() {
            if let Some(entry) = table.get(cal_key) {
                return Some(entry);
            }
            if let Some(url_key) = identity.url_key.as_deref() {
                if let Some(entry) = table.get(url_key) {
                    if !Self::conflicts_with_distinct_calendar(Some(cal_key), cal_fn(entry)) {
                        return Some(entry);
                    }
                }
            }
            return None;
        }
        if let Some(url_key) = identity.url_key.as_deref() {
            if let Some(entry) = table.get(url_key) {
                return Some(entry);
            }
            if identity.has_stable_identity() {
                return None;
            }
        }
        table
            .get(&identity.signature)
            .or_else(|| table.get(&identity.suppression_key))
    }

    fn associate_app_with_matched_dismissal_if_needed(&mut self, identity: &PromptIdentity) {
        if identity.is_calendar_only || !identity.has_stable_identity() {
            return;
        }
        let Some(app_key) = identity.app_key.clone() else {
            return;
        };
        let Some(app_suppression_key) = identity.app_suppression_key() else {
            return;
        };
        let Some(matched) = Self::matched_entry(
            identity,
            &self.dismissed_by_key,
            |e| e.calendar_key.as_deref(),
        )
        .cloned() else {
            return;
        };
        self.dismissed_by_key.insert(
            app_suppression_key,
            DismissedPromptState {
                calendar_key: identity.calendar_key.clone().or(matched.calendar_key),
                app_key: Some(app_key),
                suppressed_until: matched.suppressed_until,
                survives_detection_drop: false,
                was_mic_only_fallback: identity.is_mic_only_fallback,
            },
        );
    }

    pub fn should_suppress_dismissed(
        &mut self,
        identity: &PromptIdentity,
        app_holding_mic: &dyn Fn(&str) -> bool,
        now: DateTime<Utc>,
    ) -> bool {
        self.dismissed_by_key
            .retain(|_, state| now < state.suppressed_until);
        if Self::matched_entry(
            identity,
            &self.dismissed_by_key,
            |e| e.calendar_key.as_deref(),
        )
        .is_some()
        {
            return true;
        }
        if let Some(app_supp_key) = identity.app_suppression_key() {
            if let Some(state) = self.dismissed_by_key.get(&app_supp_key) {
                if !Self::conflicts_with_distinct_calendar(
                    identity.calendar_key.as_deref(),
                    state.calendar_key.as_deref(),
                ) {
                    let app_mic = identity
                        .app_key
                        .as_deref()
                        .is_some_and(app_holding_mic);
                    if identity.is_mic_only_fallback
                        || !identity.has_stable_identity()
                        || (state.was_mic_only_fallback && app_mic)
                    {
                        return true;
                    }
                }
            }
        }
        false
    }

    pub fn try_acquire_prompt(
        &mut self,
        identity: &PromptIdentity,
        app_holding_mic: &dyn Fn(&str) -> bool,
        now: DateTime<Utc>,
    ) -> bool {
        if self.should_suppress_dismissed(identity, app_holding_mic, now) {
            self.associate_app_with_matched_dismissal_if_needed(identity);
            return false;
        }

        let cooldown = Duration::seconds(PROMPT_REPROMPT_COOLDOWN_SECS);
        self.recent_prompted_by_key
            .retain(|_, state| now - state.prompted_at < cooldown);
        self.recent_prompted_by_app
            .retain(|_, state| now - state.prompted_at < cooldown);

        if let Some(matched) = Self::matched_entry(
            identity,
            &self.recent_prompted_by_key,
            |e| e.calendar_key.as_deref(),
        )
        .cloned()
        {
            if !identity.is_calendar_only && identity.has_stable_identity() {
                if let Some(app_key) = identity.app_key.clone() {
                    self.recent_prompted_by_app.insert(
                        app_key,
                        AppPromptCooldownState {
                            prompted_at: matched.prompted_at,
                            calendar_key: identity.calendar_key.clone().or(matched.calendar_key),
                            was_mic_fallback: identity.is_mic_only_fallback,
                        },
                    );
                }
            }
            return false;
        }

        let calendar_key = identity.calendar_key.clone();
        if !identity.is_calendar_only {
            if let Some(app_key) = identity.app_key.as_deref() {
                if let Some(recent_app) = self.recent_prompted_by_app.get(app_key) {
                    if !Self::conflicts_with_distinct_calendar(
                        calendar_key.as_deref(),
                        recent_app.calendar_key.as_deref(),
                    ) && (identity.is_mic_only_fallback
                        || (recent_app.was_mic_fallback && app_holding_mic(app_key)))
                    {
                        return false;
                    }
                }
                self.recent_prompted_by_app.insert(
                    app_key.to_string(),
                    AppPromptCooldownState {
                        prompted_at: now,
                        calendar_key: calendar_key.clone(),
                        was_mic_fallback: identity.is_mic_only_fallback,
                    },
                );
            }
        }

        let cooldown_state = PromptCooldownState {
            prompted_at: now,
            calendar_key,
        };
        self.recent_prompted_by_key
            .insert(identity.signature.clone(), cooldown_state.clone());
        self.recent_prompted_by_key
            .insert(identity.suppression_key.clone(), cooldown_state.clone());
        for key in identity.stable_keys() {
            self.recent_prompted_by_key
                .insert(key, cooldown_state.clone());
        }
        true
    }

    pub fn record_dismissal(&mut self, identity: &PromptIdentity, now: DateTime<Utc>) {
        let deadline = Self::dismissed_deadline(identity, now);
        for key in identity.stable_keys() {
            self.dismissed_by_key.insert(
                key,
                DismissedPromptState {
                    calendar_key: identity.calendar_key.clone(),
                    app_key: identity.app_key.clone(),
                    suppressed_until: deadline,
                    survives_detection_drop: true,
                    was_mic_only_fallback: identity.is_mic_only_fallback,
                },
            );
        }
        if let Some(app_supp_key) = identity.app_suppression_key() {
            self.dismissed_by_key.insert(
                app_supp_key,
                DismissedPromptState {
                    calendar_key: identity.calendar_key.clone(),
                    app_key: identity.app_key.clone(),
                    suppressed_until: deadline,
                    survives_detection_drop: false,
                    was_mic_only_fallback: identity.is_mic_only_fallback,
                },
            );
        }
        if let Some(cal_key) = &identity.calendar_key {
            self.suppressed_calendar_toasts.insert(cal_key.clone(), deadline);
        }
    }

    pub fn mark_meeting_recorded(&mut self, identity: &PromptIdentity, now: DateTime<Utc>) {
        let mut keys = HashSet::new();
        keys.insert(identity.signature.clone());
        keys.insert(identity.suppression_key.clone());
        for key in identity.stable_keys() {
            keys.insert(key);
        }
        self.recorded_prompt_keys = keys;
        self.recorded_calendar_key = identity.calendar_key.clone();
        self.recorded_apps.clear();
        if let Some(app) = &identity.app_key {
            self.recorded_apps.insert(app.clone());
        }
        if let Some(cal_key) = &identity.calendar_key {
            let deadline = Self::dismissed_deadline(identity, now);
            self.suppressed_calendar_toasts.insert(cal_key.clone(), deadline);
        }
    }

    pub fn on_detection_cleared(&mut self, app_holding_mic: &dyn Fn(&str) -> bool) {
        self.dismissed_by_key.retain(|_, state| {
            if state.survives_detection_drop {
                return true;
            }
            state
                .app_key
                .as_deref()
                .is_some_and(app_holding_mic)
        });
        for key in self.recorded_prompt_keys.drain() {
            let remove = self.recent_prompted_by_key.get(&key).is_some_and(|state| {
                !Self::conflicts_with_distinct_calendar(
                    self.recorded_calendar_key.as_deref(),
                    state.calendar_key.as_deref(),
                )
            });
            if remove {
                self.recent_prompted_by_key.remove(&key);
            }
        }
        for app in self.recorded_apps.drain() {
            let remove = self.recent_prompted_by_app.get(&app).is_some_and(|state| {
                !Self::conflicts_with_distinct_calendar(
                    self.recorded_calendar_key.as_deref(),
                    state.calendar_key.as_deref(),
                )
            });
            if remove {
                self.recent_prompted_by_app.remove(&app);
            }
        }
        self.recorded_calendar_key = None;
    }

    pub fn on_apps_released_mic(&mut self, released_app_names: &[String]) {
        let released: HashSet<String> = released_app_names
            .iter()
            .map(|a| a.trim().to_ascii_lowercase())
            .filter(|a| !a.is_empty())
            .collect();
        if released.is_empty() {
            return;
        }
        for app in &released {
            self.recent_prompted_by_app.remove(app);
            let app_key = format!("app::{app}");
            let title_prefix = format!("title::{app}::");
            self.recent_prompted_by_key
                .retain(|k, _| k != &app_key && !k.starts_with(&title_prefix));
        }
        self.dismissed_by_key.retain(|_, state| {
            if !state.survives_detection_drop {
                if let Some(app) = &state.app_key {
                    if released.contains(app) {
                        return false;
                    }
                }
            }
            true
        });
    }

    pub fn should_send_calendar_toast(
        &mut self,
        event: &CalendarEvent,
        now: DateTime<Utc>,
    ) -> bool {
        self.suppressed_calendar_toasts
            .retain(|_, deadline| *deadline > now);
        let cal_key = format!("cal::{}", event.id.trim().to_ascii_lowercase());
        let toast_key = format!("{}|{}", cal_key, event.start);
        if self.suppressed_calendar_toasts.contains_key(&cal_key)
            || self.suppressed_calendar_toasts.contains_key(&toast_key)
        {
            return false;
        }
        let end = DateTime::parse_from_rfc3339(&event.end)
            .ok()
            .map(|dt| dt.with_timezone(&Utc));
        let deadline = match end {
            Some(e) => (e + Duration::seconds(PROMPT_CALENDAR_END_GRACE_SECS))
                .max(now + Duration::seconds(PROMPT_DISMISSED_FALLBACK_TTL_SECS)),
            None => now + Duration::seconds(PROMPT_DISMISSED_FALLBACK_TTL_SECS),
        };
        self.suppressed_calendar_toasts.insert(toast_key, deadline);
        true
    }

    pub fn suppress_calendar_event_toast(&mut self, event: &CalendarEvent, now: DateTime<Utc>) {
        let cal_key = format!("cal::{}", event.id.trim().to_ascii_lowercase());
        let toast_key = format!("{}|{}", cal_key, event.start);
        let end = DateTime::parse_from_rfc3339(&event.end)
            .ok()
            .map(|dt| dt.with_timezone(&Utc));
        let deadline = match end {
            Some(e) => (e + Duration::seconds(PROMPT_CALENDAR_END_GRACE_SECS))
                .max(now + Duration::seconds(PROMPT_DISMISSED_FALLBACK_TTL_SECS)),
            None => now + Duration::seconds(PROMPT_DISMISSED_FALLBACK_TTL_SECS),
        };
        self.suppressed_calendar_toasts.insert(cal_key, deadline);
        self.suppressed_calendar_toasts.insert(toast_key, deadline);
    }

    pub fn clear_cooldown(&mut self) {
        self.recent_prompted_by_key.clear();
        self.recent_prompted_by_app.clear();
        self.recorded_prompt_keys.clear();
        self.recorded_calendar_key = None;
        self.recorded_apps.clear();
    }
}

/// Stable per-call key distinguishing back-to-back calls even inside the same app or browser.
pub fn call_identity_key(
    detected: &DetectedMeetingApp,
    matched_event: Option<&CalendarEvent>,
) -> String {
    if let Some(url) = normalized_detected_meeting_url(detected, matched_event) {
        return format!("url::{url}");
    }
    if let Some(ev) = matched_event {
        return format!("cal::{}", ev.id);
    }
    let app = detected.app_name.trim().to_ascii_lowercase();
    if let Some(title) = normalized_distinct_call_title(&detected.window_title) {
        return format!("title::{app}::{title}");
    }
    format!("app::{app}")
}

/// Decides when a newly detected distinct call should trigger an immediate Stop-A -> Start-B handoff.
#[allow(clippy::too_many_arguments)]
pub fn should_handoff_windows_call(
    auto_stop_enabled: bool,
    auto_start_enabled: bool,
    room_mode: bool,
    is_paused: bool,
    suppress_auto_stop: bool,
    active_key: &str,
    active_app_name: Option<&str>,
    active_app_mic_active: Option<bool>,
    pending_auto_stop_active: bool,
    incoming: &DetectedMeetingApp,
    incoming_key: &str,
    incoming_mic_active: Option<bool>,
) -> bool {
    if !auto_stop_enabled
        || !auto_start_enabled
        || room_mode
        || is_paused
        || suppress_auto_stop
    {
        return false;
    }
    if !should_auto_start_windows_meeting(&incoming.window_title, incoming_mic_active) {
        return false;
    }
    if incoming_key == active_key {
        return false;
    }
    if pending_auto_stop_active {
        return true;
    }

    let same_app = active_app_name.is_some_and(|a| a.eq_ignore_ascii_case(&incoming.app_name));
    if !same_app {
        return active_app_mic_active != Some(true);
    }

    let active_has_stable =
        active_key.starts_with("url::") || active_key.starts_with("cal::");
    let incoming_has_stable =
        incoming_key.starts_with("url::") || incoming_key.starts_with("cal::");
    if active_has_stable {
        incoming_has_stable
    } else {
        !incoming_has_stable && incoming_key.starts_with("title::")
    }
}

fn normalize_text(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut last_was_space = true;
    for ch in text.chars() {
        if ch.is_alphanumeric() {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
            last_was_space = false;
        } else if matches!(ch, '\'' | '\u{2019}') {
            continue;
        } else if !last_was_space {
            out.push(' ');
            last_was_space = true;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn contains_phrase(normalized: &str, phrases: &[&str]) -> bool {
    phrases.iter().any(|phrase| {
        normalized.match_indices(phrase).any(|(idx, _)| {
            let before_ok = idx == 0 || normalized.as_bytes()[idx - 1] == b' ';
            let end = idx + phrase.len();
            let after_ok = end == normalized.len() || normalized.as_bytes()[end] == b' ';
            before_ok && after_ok
        })
    })
}

fn is_farewell_text(normalized: &str) -> bool {
    let words: Vec<&str> = normalized.split_whitespace().collect();
    if words.is_empty() || words.len() > MAX_FAREWELL_WORDS {
        return false;
    }
    if contains_phrase(normalized, ANTI_FAREWELL_GUARD_PHRASES) {
        return false;
    }
    if contains_phrase(normalized, FAREWELL_PHRASES) {
        return true;
    }
    words.iter().any(|word| FAREWELL_WORDS.contains(word))
}

#[derive(Clone)]
struct WinEventCallbackState {
    generation: u64,
    notify: Arc<Notify>,
    last_notify_ms: Arc<AtomicU64>,
}

static ACTIVE_WINEVENT_STATE: OnceLock<Mutex<Option<WinEventCallbackState>>> = OnceLock::new();
static NEXT_WINEVENT_GENERATION: AtomicU64 = AtomicU64::new(1);

fn unix_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

unsafe extern "system" fn win_event_proc(
    _hook: HWINEVENTHOOK,
    event: u32,
    _hwnd: HWND,
    id_object: i32,
    _id_child: i32,
    _id_event_thread: u32,
    _event_time_ms: u32,
) {
    if event != EVENT_SYSTEM_FOREGROUND && id_object != OBJID_WINDOW.0 {
        return;
    }
    let Some(slot) = ACTIVE_WINEVENT_STATE.get() else {
        return;
    };
    let Ok(guard) = slot.try_lock() else {
        return;
    };
    let Some(state) = guard.as_ref() else {
        return;
    };
    let now_ms = unix_millis();
    let prev_ms = state.last_notify_ms.load(Ordering::Relaxed);
    if now_ms.saturating_sub(prev_ms) < WINEVENT_THROTTLE_MS {
        return;
    }
    if state
        .last_notify_ms
        .compare_exchange(prev_ms, now_ms, Ordering::Relaxed, Ordering::Relaxed)
        .is_ok()
    {
        state.notify.notify_one();
    }
}

/// Pushes a `tokio::sync::Notify` wakeup whenever Windows foreground focus,
/// top-level window titles, or top-level windows close (`EVENT_OBJECT_DESTROY`).
pub struct WinEventWakeup {
    notify: Arc<Notify>,
    generation: u64,
    stop_flag: Arc<AtomicBool>,
    thread_id: Arc<AtomicU32>,
    join: Option<JoinHandle<()>>,
}

impl WinEventWakeup {
    pub fn start() -> Self {
        let notify = Arc::new(Notify::new());
        let generation = NEXT_WINEVENT_GENERATION.fetch_add(1, Ordering::Relaxed);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let thread_id = Arc::new(AtomicU32::new(0));

        let slot = ACTIVE_WINEVENT_STATE.get_or_init(|| Mutex::new(None));
        if let Ok(mut guard) = slot.lock() {
            *guard = Some(WinEventCallbackState {
                generation,
                notify: Arc::clone(&notify),
                last_notify_ms: Arc::new(AtomicU64::new(0)),
            });
        }

        let stop_clone = Arc::clone(&stop_flag);
        let tid_clone = Arc::clone(&thread_id);
        let join = std::thread::Builder::new()
            .name("resonant-meeting-winevent".to_string())
            .spawn(move || unsafe {
                let mut msg = MSG::default();
                let _ = PeekMessageW(&mut msg, None, 0, 0, PM_NOREMOVE);

                let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
                let hooks = [
                    SetWinEventHook(
                        EVENT_SYSTEM_FOREGROUND,
                        EVENT_SYSTEM_FOREGROUND,
                        None,
                        Some(win_event_proc),
                        0,
                        0,
                        flags,
                    ),
                    SetWinEventHook(
                        EVENT_OBJECT_DESTROY,
                        EVENT_OBJECT_DESTROY,
                        None,
                        Some(win_event_proc),
                        0,
                        0,
                        flags,
                    ),
                    SetWinEventHook(
                        EVENT_OBJECT_NAMECHANGE,
                        EVENT_OBJECT_NAMECHANGE,
                        None,
                        Some(win_event_proc),
                        0,
                        0,
                        flags,
                    ),
                ];

                let tid = GetCurrentThreadId();
                tid_clone.store(tid, Ordering::SeqCst);

                if !stop_clone.load(Ordering::SeqCst) {
                    while !stop_clone.load(Ordering::SeqCst)
                        && GetMessageW(&mut msg, None, 0, 0).as_bool()
                    {
                        let _ = TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }

                for hook in hooks {
                    if !hook.is_invalid() {
                        let _ = UnhookWinEvent(hook);
                    }
                }
            })
            .ok();

        Self {
            notify,
            generation,
            stop_flag,
            thread_id,
            join,
        }
    }

    pub fn notify_handle(&self) -> Arc<Notify> {
        Arc::clone(&self.notify)
    }
}

impl Drop for WinEventWakeup {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(slot) = ACTIVE_WINEVENT_STATE.get() {
            if let Ok(mut guard) = slot.lock() {
                if guard.as_ref().is_some_and(|s| s.generation == self.generation) {
                    *guard = None;
                }
            }
        }
        let tid = self.thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn utterance(speaker: &str, source: &str, text: &str, offset_seconds: f64) -> MeetingUtterance {
        MeetingUtterance {
            speaker: speaker.to_string(),
            text: text.to_string(),
            offset_seconds,
            source: source.to_string(),
        }
    }

    #[test]
    fn mutual_farewell_requires_both_mic_and_remote_within_gap() {
        let utterances = vec![
            utterance("You", "mic", "Alright, talk soon, bye!", 100.0),
            utterance("Them", "system", "Thanks everyone, goodbye!", 104.0),
        ];
        let assessment = assess_transcript_closure(&utterances, 106.0);
        assert!(assessment.has_mutual_farewell);
        assert!(assessment.has_single_farewell);
        assert!(!assessment.has_glitch_veto);

        let single_only = vec![utterance("You", "mic", "Bye!", 100.0)];
        let single = assess_transcript_closure(&single_only, 102.0);
        assert!(!single.has_mutual_farewell);
        assert!(single.has_single_farewell);
    }

    #[test]
    fn anti_farewell_and_long_sentence_guards_prevent_false_farewells() {
        let guarded = vec![
            utterance("You", "mic", "Before we say bye, check Q4.", 100.0),
            utterance("Them", "system", "See ya later", 102.0),
        ];
        let guarded_res = assess_transcript_closure(&guarded, 104.0);
        assert!(!guarded_res.has_mutual_farewell);

        let long_sentence = vec![
            utterance(
                "You",
                "mic",
                "I told my manager bye yesterday before catching the early train back into the office",
                100.0,
            ),
            utterance("Them", "system", "Take care", 102.0),
        ];
        let long_res = assess_transcript_closure(&long_sentence, 104.0);
        assert!(!long_res.has_mutual_farewell);
    }

    #[test]
    fn glitch_veto_phrase_sets_veto_flag() {
        let utterances = vec![
            utterance("You", "mic", "Hold on, can you hear me? Let me rejoin.", 100.0),
            utterance("Them", "system", "Bye", 102.0),
        ];
        let res = assess_transcript_closure(&utterances, 104.0);
        assert!(res.has_glitch_veto);
    }

    #[test]
    fn auto_start_gating_rejects_lobbies_and_idle_windows() {
        assert!(!should_auto_start_windows_meeting("Google Meet - Ready to join", Some(true)));
        assert!(!should_auto_start_windows_meeting("Zoom Meeting", Some(false)));
        assert!(should_auto_start_windows_meeting("Zoom Meeting", Some(true)));
        assert!(should_auto_start_windows_meeting("Zoom Meeting", None));
    }

    fn cal_event(id: &str, title: &str, start: DateTime<Utc>, end: DateTime<Utc>, url: Option<&str>) -> CalendarEvent {
        CalendarEvent {
            id: id.to_string(),
            title: title.to_string(),
            start: start.to_rfc3339(),
            end: end.to_rfc3339(),
            url: url.map(String::from),
            organizer: None,
            location: None,
            calendar_name: Some("Work".to_string()),
            attendees: 2,
            attendee_names: vec![],
        }
    }

    #[test]
    fn normalize_meeting_url_canonicalizes_zoom_and_meet_rooms() {
        assert_eq!(
            normalize_meeting_url("https://us06web.zoom.us/j/123456789?pwd=xyz"),
            Some("https://zoom.us/meeting/123456789".to_string())
        );
        assert_eq!(
            normalize_meeting_url("https://meet.google.com/ABC-defg-hij?authuser=1"),
            Some("https://meet.google.com/abc-defg-hij".to_string())
        );
    }

    #[test]
    fn match_calendar_event_prefers_exact_url_uncompleted_and_closer_event() {
        let now = DateTime::parse_from_rfc3339("2026-12-09T10:30:10Z")
            .unwrap()
            .with_timezone(&Utc);
        let meet_a = cal_event(
            "evt-a",
            "10am Meet",
            now - Duration::minutes(30),
            now - Duration::seconds(10),
            Some("https://meet.google.com/aaa-bbbb-ccc"),
        );
        let meet_b = cal_event(
            "evt-b",
            "10:30 Meet",
            now - Duration::seconds(10),
            now + Duration::minutes(30),
            Some("https://meet.google.com/xyz-uvwx-rst"),
        );
        let detected_meet_b = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Meet - xyz-uvwx-rst".to_string(),
            process_hint: "chrome.exe".to_string(),
            conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
            can_start_room_mode: false,
        };
        let empty = HashSet::new();
        assert_eq!(
            match_calendar_event(&detected_meet_b, &[meet_a, meet_b], now, &empty).map(|e| e.id.as_str()),
            Some("evt-b")
        );

        // Conflicting room URL on same host must not match the earlier calendar event.
        let detected_meet_c = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Meet - qrs-tuvw-xyz".to_string(),
            process_hint: "chrome.exe".to_string(),
            conferencing_url: Some("https://meet.google.com/qrs-tuvw-xyz".to_string()),
            can_start_room_mode: false,
        };
        let meet_only_a = cal_event(
            "evt-a",
            "Google Meet Sync",
            now - Duration::minutes(10),
            now + Duration::minutes(20),
            Some("https://meet.google.com/aaa-bbbb-ccc"),
        );
        assert!(match_calendar_event(&detected_meet_c, &[meet_only_a], now, &empty).is_none());

        // Back-to-back native Zoom calls without browser URLs break ties by uncompleted & closest start.
        let zoom_a = cal_event(
            "zoom-a",
            "Morning Zoom",
            now - Duration::minutes(30),
            now + Duration::minutes(5),
            None,
        );
        let zoom_b = cal_event(
            "zoom-b",
            "Next Zoom",
            now - Duration::seconds(5),
            now + Duration::minutes(30),
            None,
        );
        let detected_zoom = DetectedMeetingApp {
            app_name: "Zoom".to_string(),
            window_title: "Zoom Meeting".to_string(),
            process_hint: "Zoom.exe".to_string(),
            conferencing_url: None,
            can_start_room_mode: false,
        };
        let mut completed = HashSet::new();
        completed.insert("zoom-a".to_string());
        assert_eq!(
            match_calendar_event(&detected_zoom, &[zoom_a, zoom_b], now, &completed).map(|e| e.id.as_str()),
            Some("zoom-b")
        );
    }

    #[test]
    fn call_identity_and_handoff_handle_back_to_back_transitions() {
        let meet_a = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Meet - aaa-bbbb-ccc".to_string(),
            process_hint: "chrome.exe".to_string(),
            conferencing_url: Some("https://meet.google.com/aaa-bbbb-ccc".to_string()),
            can_start_room_mode: false,
        };
        let meet_b = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Meet - xyz-uvwx-rst".to_string(),
            process_hint: "chrome.exe".to_string(),
            conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
            can_start_room_mode: false,
        };
        let key_a = call_identity_key(&meet_a, None);
        let key_b = call_identity_key(&meet_b, None);
        assert_ne!(key_a, key_b);
        assert!(key_a.starts_with("url::"));

        // Same-app distinct room URL triggers immediate handoff.
        assert!(should_handoff_windows_call(
            true,
            true,
            false,
            false,
            false,
            &key_a,
            Some("Google Meet"),
            Some(true),
            false,
            &meet_b,
            &key_b,
            Some(true),
        ));

        // Opening a lobby tab early never stops Meeting A.
        let lobby = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Google Meet - Ready to join".to_string(),
            process_hint: "chrome.exe".to_string(),
            conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
            can_start_room_mode: false,
        };
        assert!(!should_handoff_windows_call(
            true,
            true,
            false,
            false,
            false,
            &key_a,
            Some("Google Meet"),
            Some(false),
            true,
            &lobby,
            &key_b,
            Some(true),
        ));

        // Cross-app switch waits if previous app still owns mic without a pending stop,
        // and hands off once previous app released the mic.
        let teams = DetectedMeetingApp {
            app_name: "Microsoft Teams".to_string(),
            window_title: "Standup | Microsoft Teams".to_string(),
            process_hint: "ms-teams.exe".to_string(),
            conferencing_url: None,
            can_start_room_mode: false,
        };
        let key_t = call_identity_key(&teams, None);
        assert!(!should_handoff_windows_call(
            true,
            true,
            false,
            false,
            false,
            &key_a,
            Some("Google Meet"),
            Some(true),
            false,
            &teams,
            &key_t,
            Some(true),
        ));
        assert!(should_handoff_windows_call(
            true,
            true,
            false,
            false,
            false,
            &key_a,
            Some("Google Meet"),
            Some(false),
            false,
            &teams,
            &key_t,
            Some(true),
        ));
    }

    #[test]
    fn entry_decision_handles_fast_auto_start_join_prompt_fallback_and_lobbies() {
        let base = WindowsMeetingEntryInput {
            window_title: "Weekly Sync | Microsoft Teams",
            auto_start_enabled: true,
            join_prompt_enabled: true,
            is_dismissed: false,
            has_handoff: false,
            already_auto_started: false,
            allow_auto_rejoin: false,
            already_prompted: false,
            mic_active: Some(true),
            mic_veto_elapsed: std::time::Duration::ZERO,
        };

        // Non-lobby call holding mic auto-starts immediately (0ms fast path).
        assert_eq!(
            decide_windows_meeting_entry(base),
            WindowsMeetingEntryAction::AutoStart
        );

        // Non-lobby call without mic waits 1.5s for mic settle before falling back to join prompt once.
        let mut no_mic = base;
        no_mic.mic_active = Some(false);
        assert_eq!(
            decide_windows_meeting_entry(no_mic),
            WindowsMeetingEntryAction::WaitForMicSettle
        );
        no_mic.mic_veto_elapsed = std::time::Duration::from_millis(1400);
        assert_eq!(
            decide_windows_meeting_entry(no_mic),
            WindowsMeetingEntryAction::WaitForMicSettle
        );
        no_mic.mic_veto_elapsed = AUTO_START_MIC_SETTLE_DELAY;
        assert_eq!(
            decide_windows_meeting_entry(no_mic),
            WindowsMeetingEntryAction::ShowJoinPrompt
        );
        no_mic.already_prompted = true;
        assert_eq!(
            decide_windows_meeting_entry(no_mic),
            WindowsMeetingEntryAction::None
        );
        // Once the mic activates later, auto-start still triggers even after prompting.
        no_mic.mic_active = Some(true);
        assert_eq!(
            decide_windows_meeting_entry(no_mic),
            WindowsMeetingEntryAction::AutoStart
        );

        // Pre-join lobby stays silent even when auto-start is disabled (no unsolicited toast).
        let mut lobby = base;
        lobby.window_title = "Google Meet - Ready to join";
        assert_eq!(
            decide_windows_meeting_entry(lobby),
            WindowsMeetingEntryAction::None
        );
        lobby.auto_start_enabled = false;
        assert_eq!(
            decide_windows_meeting_entry(lobby),
            WindowsMeetingEntryAction::None
        );
        lobby.already_prompted = true;
        assert_eq!(
            decide_windows_meeting_entry(lobby),
            WindowsMeetingEntryAction::None
        );

        // Manually stopped call never restarts or prompts while window stays open;
        // auto-stopped call can fast-rejoin only when mic ownership returns.
        let mut stopped = base;
        stopped.already_auto_started = true;
        assert_eq!(
            decide_windows_meeting_entry(stopped),
            WindowsMeetingEntryAction::None
        );
        stopped.allow_auto_rejoin = true;
        assert_eq!(
            decide_windows_meeting_entry(stopped),
            WindowsMeetingEntryAction::AutoStart
        );
        stopped.mic_active = None;
        assert_eq!(
            decide_windows_meeting_entry(stopped),
            WindowsMeetingEntryAction::None
        );
        stopped.mic_active = Some(false);
        assert_eq!(
            decide_windows_meeting_entry(stopped),
            WindowsMeetingEntryAction::None
        );

        // Dismissed detection suppresses both auto-start and join prompts.
        let mut dismissed = base;
        dismissed.is_dismissed = true;
        assert_eq!(
            decide_windows_meeting_entry(dismissed),
            WindowsMeetingEntryAction::None
        );
    }

    #[test]
    fn poll_interval_matches_idle_mic_wait_and_fast_phases() {
        assert_eq!(
            windows_meeting_poll_interval(false, false, false, false, false),
            MEETING_POLL_IDLE
        );
        assert_eq!(
            windows_meeting_poll_interval(false, false, false, false, true),
            MEETING_POLL_MIC_WAIT
        );
        assert_eq!(
            windows_meeting_poll_interval(false, false, false, true, true),
            MEETING_POLL_FAST
        );
        assert_eq!(
            windows_meeting_poll_interval(true, false, false, false, false),
            MEETING_POLL_FAST
        );
        assert_eq!(
            windows_meeting_poll_interval(false, true, false, false, false),
            MEETING_POLL_FAST
        );
        assert_eq!(
            windows_meeting_poll_interval(false, false, true, false, false),
            MEETING_POLL_FAST
        );
    }

    #[test]
    fn normalize_window_title_strips_timers_and_counters_only() {
        let zoom_t1 = DetectedMeetingApp {
            app_name: "Zoom".into(),
            window_title: "Design Sync (04:12) • 4 participants".into(),
            process_hint: "zoom.exe".into(),
            conferencing_url: None,
            can_start_room_mode: false,
        };
        let zoom_t2 = DetectedMeetingApp {
            window_title: "Design Sync [04:13] - 5 participants".into(),
            ..zoom_t1.clone()
        };
        assert_eq!(
            call_identity_key(&zoom_t1, None),
            call_identity_key(&zoom_t2, None)
        );
        assert_eq!(
            call_identity_key(&zoom_t1, None),
            "title::zoom::design sync"
        );

        let one_on_one = DetectedMeetingApp {
            app_name: "Zoom".into(),
            window_title: "(2) 1:1 Alice - 12:34 • Recording".into(),
            process_hint: "zoom.exe".into(),
            conferencing_url: None,
            can_start_room_mode: false,
        };
        assert_eq!(
            normalize_window_title_for_identity(&one_on_one.window_title),
            "1 1 alice"
        );
    }

    #[test]
    fn prompt_tracker_suppresses_cooldown_tab_switch_mic_fallback_and_resets_on_mic_release() {
        let t0 = DateTime::parse_from_rfc3339("2026-12-15T10:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let mut tracker = CallPromptTracker::new();

        let zoom_det = DetectedMeetingApp {
            app_name: "Zoom".into(),
            window_title: "Weekly Sync 00:12".into(),
            process_hint: "zoom.exe".into(),
            conferencing_url: Some("https://zoom.us/j/123456789".into()),
            can_start_room_mode: false,
        };
        let zoom_id = PromptIdentity::from_detected(&zoom_det, None, false);
        assert!(tracker.try_acquire_prompt(&zoom_id, &|_| true, t0));
        // Same URL/identity suppressed within 15-minute cooldown
        assert!(!tracker.try_acquire_prompt(&zoom_id, &|_| true, t0 + Duration::minutes(5)));
        // After 15 minutes cooldown expires
        assert!(tracker.try_acquire_prompt(&zoom_id, &|_| true, t0 + Duration::minutes(16)));

        // Calendar-only dismissal -> visible browser Meet -> unreadable tab mic-only fallback
        let ev = CalendarEvent {
            id: "evt-cal-1".into(),
            title: "Design Review".into(),
            start: "2026-12-15T10:00:00Z".into(),
            end: "2026-12-15T11:00:00Z".into(),
            url: Some("https://meet.google.com/cal-room-1".into()),
            organizer: None,
            location: None,
            calendar_name: None,
            attendees: 0,
            attendee_names: Vec::new(),
        };
        let mut cal_tracker = CallPromptTracker::new();
        let cal_only = PromptIdentity::calendar_only(&ev);
        cal_tracker.record_dismissal(&cal_only, t0);

        let chrome_meet = PromptIdentity::from_detected(
            &DetectedMeetingApp {
                app_name: "Google Chrome".into(),
                window_title: "Meet - cal-room-1".into(),
                process_hint: "chrome.exe".into(),
                conferencing_url: Some("https://meet.google.com/cal-room-1".into()),
                can_start_room_mode: false,
            },
            None,
            false,
        );
        assert!(!cal_tracker.try_acquire_prompt(
            &chrome_meet,
            &|app| app == "google chrome",
            t0 + Duration::seconds(30)
        ));
        let chrome_fallback = PromptIdentity::from_detected(
            &DetectedMeetingApp {
                app_name: "Google Chrome".into(),
                window_title: "Google Docs".into(),
                process_hint: "chrome.exe".into(),
                conferencing_url: None,
                can_start_room_mode: false,
            },
            None,
            true,
        );
        assert!(!cal_tracker.try_acquire_prompt(
            &chrome_fallback,
            &|app| app == "google chrome",
            t0 + Duration::seconds(60)
        ));

        // Detection drops while Chrome holds mic -> fallback dismissal stays; releasing mic clears it
        cal_tracker.on_detection_cleared(&|app| app == "google chrome");
        assert!(!cal_tracker.try_acquire_prompt(
            &chrome_fallback,
            &|app| app == "google chrome",
            t0 + Duration::seconds(90)
        ));
        cal_tracker.on_apps_released_mic(&["Google Chrome".into()]);
        assert!(cal_tracker.try_acquire_prompt(
            &chrome_fallback,
            &|app| app == "google chrome",
            t0 + Duration::seconds(95)
        ));
    }

    #[test]
    fn prompt_tracker_dedupes_calendar_toasts_and_honors_dismissal() {
        let t0 = DateTime::parse_from_rfc3339("2026-12-15T10:00:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let ev = CalendarEvent {
            id: "cal-evt-9".into(),
            title: "Standup".into(),
            start: "2026-12-15T10:00:00Z".into(),
            end: "2026-12-15T10:30:00Z".into(),
            url: None,
            organizer: None,
            location: None,
            calendar_name: None,
            attendees: 0,
            attendee_names: Vec::new(),
        };
        let mut tracker = CallPromptTracker::new();
        assert!(tracker.should_send_calendar_toast(&ev, t0));
        assert!(!tracker.should_send_calendar_toast(&ev, t0 + Duration::seconds(15)));

        let mut tracker2 = CallPromptTracker::new();
        tracker2.suppress_calendar_event_toast(&ev, t0);
        assert!(!tracker2.should_send_calendar_toast(&ev, t0 + Duration::minutes(40)));
    }

    #[test]
    fn prompt_identity_infers_google_meet_room_url_without_join_url() {
        let meet_tab = DetectedMeetingApp {
            app_name: "Google Meet".into(),
            window_title: "Meet - abc-defg-hij - Microsoft Edge".into(),
            process_hint: "msedge.exe".into(),
            conferencing_url: None,
            can_start_room_mode: false,
        };
        let prompt_id = PromptIdentity::from_detected(&meet_tab, None, false);
        assert_eq!(prompt_id.url_key.as_deref(), Some("url::https://meet.google.com/abc-defg-hij"));
        assert_eq!(call_identity_key(&meet_tab, None), "url::https://meet.google.com/abc-defg-hij");

        let meet_with_url = DetectedMeetingApp {
            conferencing_url: Some("https://meet.google.com/abc-defg-hij".into()),
            ..meet_tab
        };
        let url_prompt_id = PromptIdentity::from_detected(&meet_with_url, None, false);
        assert_eq!(url_prompt_id.url_key, prompt_id.url_key);
    }

    #[test]
    fn match_calendar_event_rejects_conflicting_title_inferred_google_meet_room() {
        let now = DateTime::parse_from_rfc3339("2026-12-09T10:05:00Z")
            .unwrap()
            .with_timezone(&Utc);
        let ev_a = cal_event(
            "ev-a",
            "Google Meet Sync",
            now - Duration::minutes(5),
            now + Duration::minutes(25),
            Some("https://meet.google.com/aaa-bbbb-ccc"),
        );
        let meet_b = DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: "Meet - xyz-uvwx-rst - Microsoft Edge".to_string(),
            process_hint: "msedge.exe".to_string(),
            conferencing_url: None,
            can_start_room_mode: false,
        };

        let matched = match_calendar_event(&meet_b, std::slice::from_ref(&ev_a), now, &HashSet::new());
        assert!(matched.is_none());
        assert_eq!(
            normalized_detected_meeting_url(&meet_b, Some(&ev_a)),
            Some("https://meet.google.com/xyz-uvwx-rst".to_string())
        );

        let prompt_b = PromptIdentity::from_detected(&meet_b, matched, false);
        assert!(prompt_b.calendar_key.is_none());
        assert_eq!(
            prompt_b.url_key.as_deref(),
            Some("url::https://meet.google.com/xyz-uvwx-rst")
        );
    }
}
