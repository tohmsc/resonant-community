use serde::{Deserialize, Serialize};
use windows::Win32::Foundation::{HWND, LPARAM};
use windows::Win32::UI::WindowsAndMessaging::{EnumWindows, GetWindowThreadProcessId, IsWindowVisible};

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
        if lower_title.contains("| microsoft teams") || lower_title.contains("meeting") || lower_title.contains("call") {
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

/// Scans top-level Windows surfaces for an active call window using both process name and window title.
pub fn detect_running_meeting() -> Option<DetectedMeetingApp> {
    struct ScanState {
        hit: Option<DetectedMeetingApp>,
        self_pid: u32,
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
        let title = crate::win32::context::hwnd_window_title(hwnd);
        if title.trim().is_empty() {
            return true.into();
        }
        let proc_name = crate::win32::context::process_exe_name(pid).unwrap_or_default();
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

    let mut state = ScanState {
        hit: None,
        self_pid: std::process::id(),
    };
    unsafe {
        let _ = EnumWindows(Some(enum_proc), LPARAM(&mut state as *mut ScanState as isize));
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

        assert!(detect_meeting_from_window("Zoom.exe", "Zoom Workplace").is_none());
        assert!(detect_meeting_from_window("Zoom.exe", "Zoom Meeting").is_some());
        assert!(detect_meeting_from_window("notepad.exe", "notes.txt - Notepad").is_none());
    }
}
