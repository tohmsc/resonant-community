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

pub fn detect_meeting_from_window(process_or_title: &str, window_title: &str) -> Option<DetectedMeetingApp> {
    let lower_proc = process_or_title.to_ascii_lowercase();
    let lower_title = window_title.to_ascii_lowercase();

    if lower_proc.contains("zoom") || lower_title.contains("zoom meeting") || lower_title.contains("zoom workplace") {
        if lower_title.contains("zoom meeting")
            || lower_title.contains("webinar")
            || (lower_proc.contains("zoom") && lower_title.contains("meeting"))
        {
            return Some(DetectedMeetingApp {
                app_name: "Zoom".to_string(),
                window_title: window_title.to_string(),
                process_hint: "Zoom.exe".to_string(),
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
            && (lower_title.contains("meeting")
                || lower_title.contains("call")
                || lower_title.contains("huddle")
                || lower_title.contains("| microsoft teams"))
        {
            return Some(DetectedMeetingApp {
                app_name: "Microsoft Teams".to_string(),
                window_title: window_title.to_string(),
                process_hint: "ms-teams.exe".to_string(),
                conferencing_url: extract_meeting_url(window_title, "teams.microsoft.com"),
                can_start_room_mode: false,
            });
        }
    }

    if lower_title.contains("meet - ") || lower_title.contains("google meet") {
        return Some(DetectedMeetingApp {
            app_name: "Google Meet".to_string(),
            window_title: window_title.to_string(),
            process_hint: process_or_title.to_string(),
            conferencing_url: extract_meeting_url(window_title, "meet.google.com"),
            can_start_room_mode: false,
        });
    }

    if lower_proc.contains("webex") || lower_title.contains("webex") {
        return Some(DetectedMeetingApp {
            app_name: "Webex".to_string(),
            window_title: window_title.to_string(),
            process_hint: "Webex.exe".to_string(),
            conferencing_url: extract_meeting_url(window_title, "webex.com"),
            can_start_room_mode: false,
        });
    }

    if (lower_proc.contains("slack") || lower_title.contains("slack")) && lower_title.contains("huddle") {
        return Some(DetectedMeetingApp {
            app_name: "Slack Huddle".to_string(),
            window_title: window_title.to_string(),
            process_hint: "slack.exe".to_string(),
            conferencing_url: None,
            can_start_room_mode: false,
        });
    }

    if (lower_proc.contains("discord") || lower_title.contains("discord")) && (lower_title.contains("voice") || lower_title.contains("call")) {
        return Some(DetectedMeetingApp {
            app_name: "Discord".to_string(),
            window_title: window_title.to_string(),
            process_hint: "Discord.exe".to_string(),
            conferencing_url: None,
            can_start_room_mode: false,
        });
    }

    None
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

/// Inspects active WASAPI capture (`eCapture`) and render (`eRender`) audio sessions to report
/// whether the tracked meeting process currently holds a mic or audio output session.
pub fn inspect_tracked_app_audio_activity(process_hint: &str) -> TrackedAppAudioActivity {
    if process_hint.trim().is_empty() {
        return TrackedAppAudioActivity::default();
    }
    let (capture_pids, render_pids) = crate::audio::cues::active_capture_and_render_pids();
    let now = Instant::now();
    let any_match = |pids: HashSet<u32>| -> bool {
        pids.into_iter().any(|pid| {
            cached_process_exe_name(pid, now)
                .is_some_and(|exe| matches_tracked_process_exe(process_hint, &exe))
        })
    };
    TrackedAppAudioActivity {
        mic_active: capture_pids.map(any_match),
        output_active: render_pids.map(any_match),
    }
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
}
