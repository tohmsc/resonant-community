use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{HWND, LPARAM};
use windows::Win32::UI::WindowsAndMessaging::{EnumWindows, GetWindowThreadProcessId, IsWindowVisible};

const PID_CACHE_MAX_ENTRIES: usize = 256;
const PID_CACHE_TTL: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
struct CachedProcName {
    name: Option<String>,
    cached_at: Instant,
}

#[derive(Debug)]
struct PidExeCache {
    entries: HashMap<u32, CachedProcName>,
    max_entries: usize,
    ttl: Duration,
}

impl PidExeCache {
    fn new(max_entries: usize, ttl: Duration) -> Self {
        Self {
            entries: HashMap::new(),
            max_entries,
            ttl,
        }
    }

    fn get(&mut self, pid: u32, now: Instant) -> Option<Option<String>> {
        if let Some(entry) = self.entries.get(&pid) {
            if now.saturating_duration_since(entry.cached_at) < self.ttl {
                return Some(entry.name.clone());
            }
        }
        self.entries.remove(&pid);
        None
    }

    fn insert(&mut self, pid: u32, name: Option<String>, now: Instant) {
        if self.entries.len() >= self.max_entries && !self.entries.contains_key(&pid) {
            self.entries
                .retain(|_, v| now.saturating_duration_since(v.cached_at) < self.ttl);
            if self.entries.len() >= self.max_entries {
                self.entries.clear();
            }
        }
        self.entries.insert(
            pid,
            CachedProcName {
                name,
                cached_at: now,
            },
        );
    }

    fn retain_seen(&mut self, seen: &HashSet<u32>, now: Instant) {
        self.entries.retain(|pid, v| {
            seen.contains(pid) && now.saturating_duration_since(v.cached_at) < self.ttl
        });
    }

    #[cfg(test)]
    fn get_or_lookup<F>(&mut self, pid: u32, now: Instant, lookup: F) -> Option<String>
    where
        F: FnOnce(u32) -> Option<String>,
    {
        if let Some(cached) = self.get(pid, now) {
            return cached;
        }
        let fresh = lookup(pid);
        self.insert(pid, fresh.clone(), now);
        fresh
    }
}

static PID_EXE_CACHE: OnceLock<Mutex<PidExeCache>> = OnceLock::new();

fn pid_exe_cache() -> &'static Mutex<PidExeCache> {
    PID_EXE_CACHE.get_or_init(|| Mutex::new(PidExeCache::new(PID_CACHE_MAX_ENTRIES, PID_CACHE_TTL)))
}

fn cached_process_exe_name(pid: u32, now: Instant) -> Option<String> {
    if let Ok(mut cache) = pid_exe_cache().lock() {
        if let Some(hit) = cache.get(pid, now) {
            return hit;
        }
    }
    let name = crate::win32::context::process_exe_name(pid);
    if let Ok(mut cache) = pid_exe_cache().lock() {
        cache.insert(pid, name.clone(), now);
    }
    name
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DetectedMeetingApp {
    pub app_name: String,
    pub window_title: String,
    pub process_hint: String,
    pub conferencing_url: Option<String>,
    pub can_start_room_mode: bool,
}

const EXPLICIT_END_KEYWORDS: &[&str] = &[
    "meeting ended",
    "call ended",
    "you left the meeting",
    "you left the call",
    "left the meeting",
    "you've left the meeting",
    "this meeting has ended",
    "this call has ended",
    "huddle ended",
    "webinar has ended",
    "you have left",
    "return to home screen",
    "you were removed from the meeting",
];

const ACTIVE_CALL_CONTROL_HINTS: &[&str] = &[
    "mute",
    "unmute",
    "participants",
    "share screen",
    "screen share",
    "recording",
    "raise hand",
    "leave call",
    "end call",
    "disconnect",
    "deafen",
    "present now",
    "watch stream",
    "leave huddle",
];

fn is_browser_process_or_title(lower_proc: &str, lower_title: &str) -> bool {
    if lower_proc.contains("msedgewebview2") {
        return false;
    }
    const BROWSER_HINTS: &[&str] = &[
        "chrome",
        "msedge",
        "edge",
        "firefox",
        "brave",
        "opera",
        "vivaldi",
        "arc",
        "chromium",
        "browser",
    ];
    BROWSER_HINTS.iter().any(|b| lower_proc.contains(b))
        || lower_title.contains(" - google chrome")
        || lower_title.contains(" - microsoft edge")
        || lower_title.contains(" - mozilla firefox")
        || lower_title.contains(" - brave")
}

fn browser_process_hint(
    process_or_title: &str,
    lower_proc: &str,
    lower_title: &str,
) -> Option<String> {
    if lower_proc.contains("msedgewebview2") {
        return None;
    }
    const BROWSERS: &[(&str, &str, &str)] = &[
        ("msedge", "msedge.exe", " - microsoft edge"),
        ("chrome", "chrome.exe", " - google chrome"),
        ("firefox", "firefox.exe", " - mozilla firefox"),
        ("brave", "brave.exe", " - brave"),
        ("vivaldi", "vivaldi.exe", " - vivaldi"),
        ("opera", "opera.exe", " - opera"),
        ("arc", "arc.exe", " - arc"),
        ("chromium", "chromium.exe", " - chromium"),
    ];
    if !lower_proc.contains(" - ") {
        for &(needle, exe_hint, _) in BROWSERS {
            if lower_proc.contains(needle) {
                let trimmed = process_or_title.trim();
                if trimmed.to_ascii_lowercase().ends_with(".exe") {
                    return Some(trimmed.to_string());
                }
                return Some(exe_hint.to_string());
            }
        }
        if lower_proc.contains("edge") {
            let trimmed = process_or_title.trim();
            if trimmed.to_ascii_lowercase().ends_with(".exe") {
                return Some(trimmed.to_string());
            }
            return Some("msedge.exe".to_string());
        }
    }
    for &(_, exe_hint, title_suffix) in BROWSERS {
        if lower_title.contains(title_suffix) {
            return Some(exe_hint.to_string());
        }
    }
    None
}

/// Returns true when a detected meeting comes from a browser process/title
/// or a browser-hosted app (such as Google Meet).
pub fn is_browser_meeting(detected: &DetectedMeetingApp) -> bool {
    is_browser_process_or_title(
        &detected.process_hint.to_ascii_lowercase(),
        &detected.window_title.to_ascii_lowercase(),
    ) || detected.app_name.eq_ignore_ascii_case("Google Meet")
}

fn has_active_call_controls_hint(lower_title: &str) -> bool {
    ACTIVE_CALL_CONTROL_HINTS
        .iter()
        .any(|k| lower_title.contains(k))
}

fn has_explicit_end_signal(lower_title: &str) -> bool {
    EXPLICIT_END_KEYWORDS
        .iter()
        .any(|k| lower_title.contains(k))
}

pub(crate) fn extract_google_meet_code(lower_title: &str) -> Option<String> {
    for part in lower_title.split(|c: char| !c.is_ascii_lowercase() && c != '-') {
        let segs: Vec<&str> = part.split('-').collect();
        if segs.len() == 3
            && segs[0].len() == 3
            && segs[1].len() == 4
            && segs[2].len() == 3
            && segs.iter().all(|s| s.chars().all(|c| c.is_ascii_lowercase()))
        {
            return Some(part.to_string());
        }
    }
    None
}

fn contains_google_meet_code(lower_title: &str) -> bool {
    extract_google_meet_code(lower_title).is_some()
}

pub fn detect_meeting_from_window(process_or_title: &str, window_title: &str) -> Option<DetectedMeetingApp> {
    let lower_proc = process_or_title.to_ascii_lowercase();
    let lower_title = window_title.to_ascii_lowercase();
    let is_browser = is_browser_process_or_title(&lower_proc, &lower_title);
    let browser_hint = if is_browser {
        browser_process_hint(process_or_title, &lower_proc, &lower_title)
    } else {
        None
    };
    let hint_or = |native: &str| browser_hint.clone().unwrap_or_else(|| native.to_string());

    // Browser tabs showing an explicit "meeting ended" / "you left" banner without live
    // call controls must not be treated as an active call (PR #193).
    if is_browser && !has_active_call_controls_hint(&lower_title) && has_explicit_end_signal(&lower_title) {
        return None;
    }

    if lower_proc.contains("zoom") || lower_title.contains("zoom meeting") || lower_title.contains("zoom workplace") {
        if has_explicit_end_signal(&lower_title) && !has_active_call_controls_hint(&lower_title) {
            return None;
        }
        if lower_title.contains("zoom meeting")
            || lower_title.contains("webinar")
            || (lower_proc.contains("zoom") && lower_title.contains("meeting"))
        {
            return Some(DetectedMeetingApp {
                app_name: "Zoom".to_string(),
                window_title: window_title.to_string(),
                process_hint: hint_or("Zoom.exe"),
                conferencing_url: extract_meeting_url(window_title, "zoom.us"),
                can_start_room_mode: false,
            });
        }
    }

    if lower_proc.contains("teams") || lower_title.contains("microsoft teams") {
        let idle_teams_nav = lower_title == "microsoft teams"
            || lower_title.starts_with("chat |")
            || lower_title.starts_with("activity |")
            || lower_title.starts_with("calendar |")
            || lower_title.starts_with("files |")
            || lower_title.starts_with("calls |")
            || lower_title.starts_with("apps |")
            || lower_title.starts_with("assignments |")
            || lower_title.starts_with("teams and channels |");
        if !idle_teams_nav
            && (!has_explicit_end_signal(&lower_title) || has_active_call_controls_hint(&lower_title))
            && (lower_title.contains("meeting")
                || lower_title.contains("call")
                || lower_title.contains("huddle")
                || lower_title.contains("| microsoft teams"))
        {
            return Some(DetectedMeetingApp {
                app_name: "Microsoft Teams".to_string(),
                window_title: window_title.to_string(),
                process_hint: hint_or("ms-teams.exe"),
                conferencing_url: extract_meeting_url(window_title, "teams.microsoft.com"),
                can_start_room_mode: false,
            });
        }
    }

    if lower_title.starts_with("meet - ") || lower_title.contains("google meet") {
        // Reject bare Google Meet landing/home pages unless an active call title ("Meet - ...")
        // or room slug (`xxx-yyyy-zzz`) is present.
        let is_call_tab_title =
            lower_title.starts_with("meet - ") || lower_title.contains(" | meet - ");
        if is_call_tab_title || contains_google_meet_code(&lower_title) {
            return Some(DetectedMeetingApp {
                app_name: "Google Meet".to_string(),
                window_title: window_title.to_string(),
                process_hint: hint_or(process_or_title),
                conferencing_url: extract_meeting_url(window_title, "meet.google.com"),
                can_start_room_mode: false,
            });
        }
        return None;
    }

    if lower_proc.contains("webex") || lower_title.contains("webex") {
        return Some(DetectedMeetingApp {
            app_name: "Webex".to_string(),
            window_title: window_title.to_string(),
            process_hint: hint_or("Webex.exe"),
            conferencing_url: extract_meeting_url(window_title, "webex.com"),
            can_start_room_mode: false,
        });
    }

    if (lower_proc.contains("slack") || lower_title.contains("slack")) && lower_title.contains("huddle") {
        return Some(DetectedMeetingApp {
            app_name: "Slack Huddle".to_string(),
            window_title: window_title.to_string(),
            process_hint: hint_or("slack.exe"),
            conferencing_url: None,
            can_start_room_mode: false,
        });
    }

    if (lower_proc.contains("discord") || lower_title.contains("discord")) && (lower_title.contains("voice") || lower_title.contains("call")) {
        return Some(DetectedMeetingApp {
            app_name: "Discord".to_string(),
            window_title: window_title.to_string(),
            process_hint: hint_or("Discord.exe"),
            conferencing_url: None,
            can_start_room_mode: false,
        });
    }

    None
}

/// Returns true when a detected meeting window title looks like a pre-join lobby
/// or waiting room rather than an active live call.
pub fn is_likely_lobby_title(window_title: &str) -> bool {
    let lower = window_title.to_ascii_lowercase();
    let active_cues = [
        "leave call",
        "end call",
        "leave huddle",
        "share screen",
        "screen share",
        "present now",
        "raise hand",
        "participants",
        "call in progress",
        "return to call",
        "disconnect",
    ];
    if active_cues.iter().any(|cue| lower.contains(cue)) {
        return false;
    }
    let lobby_cues = [
        "ready to join",
        "ask to join",
        "join now",
        "join a meeting",
        "waiting for host",
        "waiting for the host",
        "waiting for the organizer",
        "waiting room",
        "choose your audio",
        "pre-join",
        "prejoin",
        "| lobby",
        "- lobby",
        "(lobby)",
    ];
    lobby_cues.iter().any(|cue| lower.contains(cue))
}

fn extract_meeting_url(title: &str, domain: &str) -> Option<String> {
    for tok in title.split_whitespace() {
        let clean = tok.trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | ','));
        if clean.starts_with("https://") && clean.contains(domain) {
            return Some(clean.to_string());
        }
    }
    None
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TrackedAppAudioActivity {
    pub mic_active: Option<bool>,
    pub output_active: Option<bool>,
}

/// Returns true when a running Windows process exe belongs to the tracked meeting app/browser.
pub fn matches_tracked_process_exe(tracked_hint: &str, exe_name: &str) -> bool {
    let hint = tracked_hint.trim().to_ascii_lowercase();
    let exe = exe_name.trim().to_ascii_lowercase();
    if hint.is_empty() || exe.is_empty() {
        return false;
    }
    let hint_stem = hint.strip_suffix(".exe").unwrap_or(&hint);
    let exe_stem = exe.strip_suffix(".exe").unwrap_or(&exe);
    if hint == exe || hint_stem == exe_stem {
        return true;
    }
    if hint.contains("zoom") {
        return exe_stem.contains("zoom") || exe_stem == "caphost" || exe_stem == "cpthost";
    }
    if hint.contains("teams") {
        return exe_stem.contains("teams") || exe_stem == "msedgewebview2";
    }
    if hint.contains("webex") {
        return exe_stem.contains("webex") || exe_stem.contains("ciscocollabhost");
    }
    if hint.contains("slack") {
        return exe_stem.contains("slack");
    }
    if hint.contains("discord") {
        return exe_stem.contains("discord");
    }
    if hint.contains("google meet") {
        return matches!(
            exe_stem,
            "chrome" | "msedge" | "firefox" | "brave" | "arc" | "opera" | "vivaldi"
        );
    }
    false
}

fn any_pid_matches_with<F>(
    pids: Option<&HashSet<u32>>,
    process_hint: &str,
    mut lookup: F,
) -> Option<bool>
where
    F: FnMut(u32) -> Option<String>,
{
    if process_hint.trim().is_empty() {
        return None;
    }
    pids.map(|set| {
        set.iter().any(|&pid| {
            lookup(pid).is_some_and(|exe| matches_tracked_process_exe(process_hint, &exe))
        })
    })
}

fn any_pid_matches(pids: Option<&HashSet<u32>>, process_hint: &str, now: Instant) -> Option<bool> {
    any_pid_matches_with(pids, process_hint, |pid| cached_process_exe_name(pid, now))
}

/// Inspects active WASAPI capture (`eCapture`) and render (`eRender`) audio sessions to report
/// whether the tracked meeting process currently holds a mic or audio output session.
pub fn inspect_tracked_app_audio_activity(process_hint: &str) -> TrackedAppAudioActivity {
    inspect_tracked_app_audio_and_endpoints(Some(process_hint), false).0
}

/// Inspects only active WASAPI capture (`eCapture`) sessions for a single tracked process hint.
pub fn inspect_tracked_app_mic_activity(process_hint: &str) -> Option<bool> {
    if process_hint.trim().is_empty() {
        return None;
    }
    let probe = crate::audio::cues::inspect_audio_sessions_and_endpoints(true, false, false);
    any_pid_matches(probe.capture_pids.as_ref(), process_hint, Instant::now())
}

/// Inspects active WASAPI capture (`eCapture`) sessions once and checks both `hint_a` and `hint_b`.
pub fn inspect_two_apps_mic_activity(
    hint_a: &str,
    hint_b: Option<&str>,
) -> (Option<bool>, Option<bool>) {
    if hint_a.trim().is_empty() && hint_b.is_none_or(|b| b.trim().is_empty()) {
        return (None, None);
    }
    let probe = crate::audio::cues::inspect_audio_sessions_and_endpoints(true, false, false);
    let now = Instant::now();
    let cap_ref = probe.capture_pids.as_ref();
    let a = any_pid_matches(cap_ref, hint_a, now);
    let b = match hint_b {
        Some(hb) if hb.eq_ignore_ascii_case(hint_a) => a,
        Some(hb) => any_pid_matches(cap_ref, hb, now),
        None => None,
    };
    (a, b)
}

/// Inspects tracked app capture/render audio activity and/or default audio endpoint fingerprint
/// in a single COM/WASAPI pass.
pub fn inspect_tracked_app_audio_and_endpoints(
    process_hint: Option<&str>,
    include_fingerprint: bool,
) -> (
    TrackedAppAudioActivity,
    Option<crate::audio::cues::AudioEndpointFingerprint>,
) {
    let hint = process_hint.filter(|h| !h.trim().is_empty());
    let need_audio = hint.is_some();
    let probe = crate::audio::cues::inspect_audio_sessions_and_endpoints(
        need_audio,
        need_audio,
        include_fingerprint,
    );
    let now = Instant::now();
    let activity = match hint {
        Some(h) => TrackedAppAudioActivity {
            mic_active: any_pid_matches(probe.capture_pids.as_ref(), h, now),
            output_active: any_pid_matches(probe.render_pids.as_ref(), h, now),
        },
        None => TrackedAppAudioActivity::default(),
    };
    (activity, probe.endpoint_fingerprint)
}

/// Scans top-level Windows surfaces for an active call window using both process name and window title.
pub fn detect_running_meeting() -> Option<DetectedMeetingApp> {
    struct ScanState {
        hit: Option<DetectedMeetingApp>,
        self_pid: u32,
        now: Instant,
        seen_pids: HashSet<u32>,
    }

    unsafe extern "system" fn enum_proc(hwnd: HWND, lparam: LPARAM) -> windows::core::BOOL {
        let state = unsafe { &mut *(lparam.0 as *mut ScanState) };
        if state.hit.is_some() {
            return false.into();
        }
        if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
            return true.into();
        }
        let mut pid: u32 = 0;
        unsafe {
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
        }
        if pid == 0 || pid == state.self_pid {
            return true.into();
        }
        state.seen_pids.insert(pid);
        let title = crate::win32::context::hwnd_window_title(hwnd);
        if title.trim().is_empty() {
            return true.into();
        }
        let proc_name = cached_process_exe_name(pid, state.now).unwrap_or_default();
        let proc_or_title = if proc_name.is_empty() {
            title.as_str()
        } else {
            proc_name.as_str()
        };
        if let Some(detected) = detect_meeting_from_window(proc_or_title, &title) {
            state.hit = Some(detected);
            return false.into();
        }
        true.into()
    }

    let now = Instant::now();
    let mut state = ScanState {
        hit: None,
        self_pid: std::process::id(),
        now,
        seen_pids: HashSet::new(),
    };
    unsafe {
        let _ = EnumWindows(Some(enum_proc), LPARAM(&mut state as *mut ScanState as isize));
    }
    if state.hit.is_none() {
        if let Ok(mut cache) = pid_exe_cache().lock() {
            cache.retain_seen(&state.seen_pids, now);
        }
    }
    state.hit
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_google_meet_and_teams_titles() {
        let meet = detect_meeting_from_window("msedge.exe", "Meet - abc-defg-hij - Microsoft Edge").unwrap();
        assert_eq!(meet.app_name, "Google Meet");
        assert!(meet.conferencing_url.is_none());
        assert_eq!(
            extract_google_meet_code(&meet.window_title.to_ascii_lowercase()).as_deref(),
            Some("abc-defg-hij")
        );

        let teams = detect_meeting_from_window("ms-teams.exe", "Weekly Sync | Microsoft Teams").unwrap();
        assert_eq!(teams.app_name, "Microsoft Teams");
        assert!(detect_meeting_from_window("ms-teams.exe", "Microsoft Teams").is_none());
        assert!(detect_meeting_from_window("ms-teams.exe", "Chat | Sara | Microsoft Teams").is_none());
        assert!(detect_meeting_from_window("ms-teams.exe", "Activity | Microsoft Teams").is_none());
        assert!(detect_meeting_from_window("ms-teams.exe", "Calendar | Microsoft Teams").is_none());
        assert!(detect_meeting_from_window("ms-teams.exe", "Calls | Microsoft Teams").is_none());

        assert!(detect_meeting_from_window("Zoom.exe", "Zoom Workplace").is_none());
        assert!(detect_meeting_from_window("Zoom.exe", "Zoom Meeting").is_some());
        assert!(detect_meeting_from_window("notepad.exe", "notes.txt - Notepad").is_none());
    }

    #[test]
    fn ignores_ended_browser_meeting_pages_and_bare_landing_pages() {
        assert!(detect_meeting_from_window(
            "msedge.exe",
            "Google Meet - You left the meeting - Microsoft Edge"
        )
        .is_none());
        assert!(detect_meeting_from_window(
            "chrome.exe",
            "Meet - abc-defg-hij - The meeting ended - Google Chrome"
        )
        .is_none());
        assert!(detect_meeting_from_window(
            "chrome.exe",
            "Google Meet - Online Video Calls - Google Chrome"
        )
        .is_none());
        // Ended wording alongside active call controls remains eligible.
        assert!(detect_meeting_from_window(
            "chrome.exe",
            "Meet - abc-defg-hij (You left the meeting banner dismissed, Mute) - Google Chrome"
        )
        .is_some());
        // Ended Teams web call without controls is ignored.
        assert!(detect_meeting_from_window(
            "msedge.exe",
            "Call ended | Microsoft Teams - Microsoft Edge"
        )
        .is_none());
    }

    #[test]
    fn pid_exe_cache_hits_expires_bounds_and_prunes_exited_pids() {
        let t0 = Instant::now();
        let mut cache = PidExeCache::new(2, Duration::from_secs(30));
        let mut lookups = 0usize;

        assert_eq!(
            cache.get_or_lookup(101, t0, |_| {
                lookups += 1;
                Some("Zoom.exe".to_string())
            }),
            Some("Zoom.exe".to_string())
        );
        assert_eq!(lookups, 1);

        // Cache hit within TTL does not invoke lookup again.
        assert_eq!(
            cache.get_or_lookup(101, t0 + Duration::from_secs(5), |_| {
                lookups += 1;
                Some("Other.exe".to_string())
            }),
            Some("Zoom.exe".to_string())
        );
        assert_eq!(lookups, 1);

        // None values are cached as well to avoid repeated OpenProcess failures.
        assert_eq!(
            cache.get_or_lookup(102, t0 + Duration::from_secs(5), |_| {
                lookups += 1;
                None
            }),
            None
        );
        assert_eq!(
            cache.get_or_lookup(102, t0 + Duration::from_secs(10), |_| {
                lookups += 1;
                Some("Unexpected.exe".to_string())
            }),
            None
        );
        assert_eq!(lookups, 2);

        // Bounded capacity evicts when exceeding max_entries=2.
        assert_eq!(
            cache.get_or_lookup(103, t0 + Duration::from_secs(10), |_| {
                lookups += 1;
                Some("ms-teams.exe".to_string())
            }),
            Some("ms-teams.exe".to_string())
        );
        assert!(cache.entries.len() <= 2);

        // Expiry after TTL triggers fresh lookup.
        assert_eq!(
            cache.get_or_lookup(103, t0 + Duration::from_secs(45), |_| {
                lookups += 1;
                Some("Slack.exe".to_string())
            }),
            Some("Slack.exe".to_string())
        );
        assert_eq!(lookups, 4);

        // Pruning exited PIDs drops entries absent from seen set.
        let mut seen = HashSet::new();
        seen.insert(103);
        cache.retain_seen(&seen, t0 + Duration::from_secs(46));
        assert_eq!(cache.entries.len(), 1);
        assert!(cache.entries.contains_key(&103));
    }

    #[test]
    fn tracked_process_matching_handles_helpers_and_browsers() {
        assert!(matches_tracked_process_exe("Zoom.exe", "Zoom.exe"));
        assert!(matches_tracked_process_exe("Zoom", "CptHost.exe"));
        assert!(matches_tracked_process_exe("Zoom", "caphost.exe"));
        assert!(matches_tracked_process_exe("ms-teams.exe", "msedgewebview2.exe"));
        assert!(matches_tracked_process_exe("Google Meet", "msedge.exe"));
        assert!(!matches_tracked_process_exe("Zoom.exe", "Spotify.exe"));
    }

    #[test]
    fn lobby_title_detection_matches_join_now_and_active_overrides() {
        assert!(is_likely_lobby_title("Google Meet - Join now"));
        assert!(is_likely_lobby_title("Weekly Sync | Lobby | Microsoft Teams"));
        assert!(!is_likely_lobby_title("Present now - Google Meet - Join now"));
        assert!(!is_likely_lobby_title("Raise hand | Microsoft Teams - Join now"));
        assert!(!is_likely_lobby_title("Weekly Sync | Microsoft Teams"));
    }

    #[test]
    fn pid_matching_handles_none_empty_blank_and_helper_processes() {
        let mut pids = HashSet::new();
        pids.insert(10);
        pids.insert(20);
        let lookup = |pid: u32| match pid {
            10 => Some("Spotify.exe".to_string()),
            20 => Some("CptHost.exe".to_string()),
            _ => None,
        };

        assert_eq!(any_pid_matches_with(None, "Zoom.exe", lookup), None);
        assert_eq!(any_pid_matches_with(Some(&pids), "   ", lookup), None);
        assert_eq!(any_pid_matches_with(Some(&pids), "Zoom.exe", lookup), Some(true));
        assert_eq!(any_pid_matches_with(Some(&pids), "Slack.exe", lookup), Some(false));
    }

    #[test]
    fn browser_meeting_check_separates_browsers_from_native_desktop_apps() {
        let meet_chrome = detect_meeting_from_window("chrome.exe", "Meet - Daily Sync").unwrap();
        assert!(is_browser_meeting(&meet_chrome));

        let meet_edge =
            detect_meeting_from_window("msedge.exe", "Meet - abc-defg-hij - Microsoft Edge")
                .unwrap();
        assert!(is_browser_meeting(&meet_edge));

        let teams_browser = detect_meeting_from_window(
            "chrome.exe",
            "Weekly Sync | Microsoft Teams - Google Chrome",
        )
        .unwrap();
        assert!(is_browser_meeting(&teams_browser));
        assert_eq!(teams_browser.process_hint, "chrome.exe");
        assert!(matches_tracked_process_exe(&teams_browser.process_hint, "chrome.exe"));
        assert!(!matches_tracked_process_exe(&teams_browser.process_hint, "ms-teams.exe"));

        let zoom_browser = detect_meeting_from_window(
            "msedge.exe",
            "Zoom Meeting - Microsoft Edge",
        )
        .unwrap();
        assert!(is_browser_meeting(&zoom_browser));
        assert_eq!(zoom_browser.process_hint, "msedge.exe");
        assert!(matches_tracked_process_exe(&zoom_browser.process_hint, "msedge.exe"));
        assert!(!matches_tracked_process_exe(&zoom_browser.process_hint, "Zoom.exe"));

        let teams_desktop =
            detect_meeting_from_window("ms-teams.exe", "Weekly Sync | Microsoft Teams").unwrap();
        assert!(!is_browser_meeting(&teams_desktop));
        assert_eq!(teams_desktop.process_hint, "ms-teams.exe");

        let zoom_desktop = detect_meeting_from_window("Zoom.exe", "Zoom Meeting").unwrap();
        assert!(!is_browser_meeting(&zoom_desktop));
        assert_eq!(zoom_desktop.process_hint, "Zoom.exe");
    }
}
