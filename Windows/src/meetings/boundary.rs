//! Fast meeting boundary helpers for Windows:
//! 1. WinEvent-driven wakeup (`WinEventWakeup`) so foreground/title/destroy
//!    transitions wake the detector immediately instead of waiting for a 3s poll.
//! 2. Pre-join lobby + WASAPI capture gating (`should_auto_start_windows_meeting`)
//!    so idle browser tabs and waiting rooms never false-start.
//! 3. Tail-transcript closure & glitch-veto scoring (`assess_transcript_closure`)
//!    over the last 25s of `MeetingUtterance`s.
//! 4. Calendar disambiguation, call-identity tracking, and back-to-back handoff gating.

use std::collections::HashSet;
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
        return if !input.auto_start_enabled
            && input.join_prompt_enabled
            && !input.already_prompted
        {
            WindowsMeetingEntryAction::ShowJoinPrompt
        } else {
            WindowsMeetingEntryAction::None
        };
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

fn normalized_distinct_call_title(raw_title: &str) -> Option<String> {
    let normalized = normalize_text(raw_title);
    if normalized.is_empty() || GENERIC_CALL_TITLES.contains(&normalized.as_str()) {
        None
    } else {
        Some(normalized)
    }
}

fn calendar_event_score(detected: &DetectedMeetingApp, event: &CalendarEvent) -> i32 {
    let mut score = 0;

    if let (Some(det_raw), Some(ev_raw)) = (detected.conferencing_url.as_deref(), event.url.as_deref()) {
        if let (Some(det_norm), Some(ev_norm)) =
            (normalize_meeting_url(det_raw), normalize_meeting_url(ev_raw))
        {
            if det_norm == ev_norm {
                score += 30;
            } else if let (Some(dh), Some(eh)) = (extract_host(det_raw), extract_host(ev_raw)) {
                if hosts_match(&dh, &eh) {
                    return 0;
                }
            }
        } else if let (Some(dh), Some(eh)) = (extract_host(det_raw), extract_host(ev_raw)) {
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

/// Stable per-call key distinguishing back-to-back calls even inside the same app or browser.
pub fn call_identity_key(
    detected: &DetectedMeetingApp,
    matched_event: Option<&CalendarEvent>,
) -> String {
    if let Some(url) = detected
        .conferencing_url
        .as_deref()
        .and_then(normalize_meeting_url)
        .or_else(|| {
            matched_event
                .and_then(|ev| ev.url.as_deref())
                .and_then(normalize_meeting_url)
        })
    {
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

    incoming_key.starts_with("url::")
        || incoming_key.starts_with("cal::")
        || incoming_key.starts_with("title::")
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

        // Pre-join lobby stays silent while auto-start is enabled (mirrors macOS), and prompts once when disabled.
        let mut lobby = base;
        lobby.window_title = "Google Meet - Ready to join";
        assert_eq!(
            decide_windows_meeting_entry(lobby),
            WindowsMeetingEntryAction::None
        );
        lobby.auto_start_enabled = false;
        assert_eq!(
            decide_windows_meeting_entry(lobby),
            WindowsMeetingEntryAction::ShowJoinPrompt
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
}
