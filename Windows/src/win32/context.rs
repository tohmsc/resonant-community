use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::{HashSet, VecDeque};
use std::ffi::OsString;
use std::mem::size_of;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::sync::OnceLock;
use url::Url;
use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT};
use windows::Win32::Graphics::Gdi::ClientToScreen;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
    COINIT_MULTITHREADED, SAFEARRAY,
};
use windows::Win32::System::Ole::{
    SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetDim, SafeArrayGetElemsize,
    SafeArrayGetLBound, SafeArrayGetUBound, SafeArrayUnaccessData,
};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
    PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern,
    IUIAutomationValuePattern, UIA_CONTROLTYPE_ID, UIA_DocumentControlTypeId,
    UIA_EditControlTypeId, UIA_TextPatternId, UIA_ValuePatternId,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetAncestor, GetForegroundWindow, GetGUIThreadInfo, GetWindowRect,
    GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, IsWindowVisible, GA_ROOT,
    GUITHREADINFO,
};
use windows::core::{Interface, PWSTR};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorPoint {
    pub x: i32,
    pub y: i32,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CaretAnchor {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FocusedControlIdentity {
    pub focus_hwnd: isize,
    pub uia_native_hwnd: isize,
    pub control_type: i32,
    pub automation_id: String,
    pub class_name: String,
    #[serde(default)]
    pub runtime_id: Vec<i32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveWindowContext {
    pub hwnd: isize,
    pub pid: u32,
    pub app_name: String,
    pub bundle_id: String,
    pub exe_path: Option<PathBuf>,
    pub window_title: String,
    pub selected_text: Option<String>,
    #[serde(default)]
    pub selected_text_unsafe_for_replacement: bool,
    #[serde(default)]
    pub selection_state_unreadable: bool,
    pub surrounding_text: Option<String>,
    #[serde(default)]
    pub surrounding_text_truncated: bool,
    pub url_hint: Option<String>,
    #[serde(default)]
    pub url_hint_verified: bool,
    pub caret_rect: Option<CaretAnchor>,
    #[serde(default)]
    pub focused_control: Option<FocusedControlIdentity>,
    pub is_excluded: bool,
}

/// Upper bound on UIA `GetText` reads for live selection verification (UTF-16 code units).
/// Selections larger than this, or spanning multiple disjoint ranges, are treated as unsafe
/// for destructive selection replacement so tails can never be truncated.
pub const MAX_SAFE_SELECTION_CHARS: i32 = 65_536;

/// Upper bound on UIA field-text snapshots used to isolate post-paste user edits (UTF-16 code units).
pub const MAX_SURROUNDING_TEXT_UTF16_UNITS: i32 = 2048;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextSelectionRead {
    Complete(String),
    UnsafeForReplacement { preview: Option<String> },
    Empty,
    Unreadable,
}

pub(crate) fn selection_fields_from_read(read: TextSelectionRead) -> (Option<String>, bool, bool) {
    match read {
        TextSelectionRead::Complete(s) => (Some(s), false, false),
        TextSelectionRead::UnsafeForReplacement { preview } => (preview, true, false),
        TextSelectionRead::Empty => (None, false, false),
        TextSelectionRead::Unreadable => (None, false, true),
    }
}

pub(crate) fn classify_uia_selection(
    range_count: i32,
    utf16_units: Option<&[u16]>,
    max_safe_units: usize,
) -> TextSelectionRead {
    if range_count <= 0 {
        return TextSelectionRead::Empty;
    }
    let preview_from = |units: &[u16]| -> Option<String> {
        let len = units.len().min(4096);
        let s = String::from_utf16_lossy(&units[..len]);
        (!s.trim().is_empty()).then_some(s)
    };
    if range_count > 1 {
        return TextSelectionRead::UnsafeForReplacement {
            preview: utf16_units.and_then(preview_from),
        };
    }
    // One range exists but its text can't be read: there may be a selection to damage.
    let Some(units) = utf16_units else {
        return TextSelectionRead::UnsafeForReplacement { preview: None };
    };
    if units.len() > max_safe_units {
        return TextSelectionRead::UnsafeForReplacement {
            preview: preview_from(units),
        };
    }
    let s = String::from_utf16_lossy(units);
    if s.trim().is_empty() {
        TextSelectionRead::Empty
    } else {
        TextSelectionRead::Complete(s)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RunningAppInfo {
    pub pid: u32,
    pub name: String,
    pub bundle_id: String,
    pub exe_path: PathBuf,
    pub window_title: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AmbientSnapshotSample {
    pub captured_at: String,
    pub app_name: String,
    pub bundle_id: String,
    pub window_title: String,
    pub url: Option<String>,
    pub text_snippet: Option<String>,
}

fn process_exe_path(pid: u32) -> Option<PathBuf> {
    if pid == 0 {
        return None;
    }
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = vec![0u16; 1024];
        let mut len = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_WIN32,
            PWSTR(buf.as_mut_ptr()),
            &mut len,
        )
        .is_ok();
        let _ = CloseHandle(handle);
        if ok && len > 0 {
            Some(PathBuf::from(OsString::from_wide(&buf[..len as usize])))
        } else {
            None
        }
    }
}

pub(crate) fn process_exe_name(pid: u32) -> Option<String> {
    process_exe_path(pid)
        .and_then(|p| p.file_name().and_then(|n| n.to_str()).map(String::from))
}

/// Returns the bounding rectangle in physical screen coordinates for `hwnd_raw` (or foreground window).
pub fn active_window_rect(hwnd_raw: isize) -> Option<IndicatorRect> {
    let hwnd = if hwnd_raw != 0 {
        HWND(hwnd_raw as *mut std::ffi::c_void)
    } else {
        unsafe { GetForegroundWindow() }
    };
    if hwnd.is_invalid() {
        return None;
    }
    let mut rect = RECT::default();
    if unsafe { GetWindowRect(hwnd, &mut rect) }.is_err() {
        return None;
    }
    let width = rect.right - rect.left;
    let height = rect.bottom - rect.top;
    if width <= 0 || height <= 0 {
        return None;
    }
    Some(IndicatorRect {
        x: rect.left,
        y: rect.top,
        width,
        height,
    })
}

/// Returns the active Win32 text caret position in physical screen coordinates (`GetGUIThreadInfo`), if available.
pub fn active_caret_point(hwnd_raw: isize) -> Option<IndicatorPoint> {
    let hwnd = if hwnd_raw != 0 {
        HWND(hwnd_raw as *mut std::ffi::c_void)
    } else {
        unsafe { GetForegroundWindow() }
    };
    if hwnd.is_invalid() {
        return None;
    }
    let tid = unsafe { GetWindowThreadProcessId(hwnd, None) };
    if tid == 0 {
        return None;
    }
    let mut gui = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    if unsafe { GetGUIThreadInfo(tid, &mut gui) }.is_err() {
        return None;
    }
    if gui.hwndCaret.is_invalid()
        || (gui.rcCaret.right <= gui.rcCaret.left && gui.rcCaret.bottom <= gui.rcCaret.top)
    {
        return None;
    }
    let mut pt = POINT {
        x: gui.rcCaret.right,
        y: gui.rcCaret.top,
    };
    if unsafe { ClientToScreen(gui.hwndCaret, &mut pt) }.as_bool() {
        Some(IndicatorPoint { x: pt.x, y: pt.y })
    } else {
        None
    }
}

/// Returns the focused child HWND reported by `GetGUIThreadInfo` for `hwnd_raw`
/// (or the current foreground window when `hwnd_raw == 0`), or `0` if unavailable.
pub(crate) fn window_focus_hwnd(hwnd_raw: isize) -> isize {
    let hwnd = if hwnd_raw != 0 {
        HWND(hwnd_raw as *mut std::ffi::c_void)
    } else {
        unsafe { GetForegroundWindow() }
    };
    if hwnd.is_invalid() {
        return 0;
    }
    let tid = unsafe { GetWindowThreadProcessId(hwnd, None) };
    if tid == 0 {
        return 0;
    }
    let mut gui = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    if unsafe { GetGUIThreadInfo(tid, &mut gui) }.is_ok() {
        gui.hwndFocus.0 as isize
    } else {
        0
    }
}

pub fn hwnd_window_title(hwnd: HWND) -> String {
    unsafe {
        let len = GetWindowTextLengthW(hwnd);
        if len <= 0 {
            return String::new();
        }
        let mut buf = vec![0u16; (len as usize) + 1];
        let copied = GetWindowTextW(hwnd, &mut buf);
        if copied <= 0 {
            return String::new();
        }
        String::from_utf16_lossy(&buf[..copied as usize])
    }
}

pub fn friendly_app_name_from_exe(exe_name: &str) -> String {
    let stem = exe_name
        .trim_end_matches(".exe")
        .trim_end_matches(".EXE");
    match stem.to_ascii_lowercase().as_str() {
        "code" => "VS Code".to_string(),
        "msedge" => "Microsoft Edge".to_string(),
        "chrome" => "Google Chrome".to_string(),
        "firefox" => "Firefox".to_string(),
        "slack" => "Slack".to_string(),
        "discord" => "Discord".to_string(),
        "zoom" => "Zoom".to_string(),
        "ms-teams" | "teams" => "Microsoft Teams".to_string(),
        "notepad" => "Notepad".to_string(),
        "explorer" => "File Explorer".to_string(),
        "windowsterminal" | "wt" => "Windows Terminal".to_string(),
        "outlook" | "olk" => "Outlook".to_string(),
        "emclient" | "em-client" => "eM Client".to_string(),
        "protonmail" | "proton-mail" | "proton mail" => "Proton Mail".to_string(),
        "tutanota-desktop" | "tutanota" => "Tutanota".to_string(),
        "tuta-desktop" | "tuta" => "Tuta".to_string(),
        "canarymail" | "canary-mail" => "Canary Mail".to_string(),
        "winword" => "Microsoft Word".to_string(),
        "excel" => "Microsoft Excel".to_string(),
        "powerpnt" => "Microsoft PowerPoint".to_string(),
        "onenote" => "Microsoft OneNote".to_string(),
        "notion" => "Notion".to_string(),
        "obsidian" => "Obsidian".to_string(),
        _ => {
            let mut chars = stem.chars();
            match chars.next() {
                None => "Unknown App".to_string(),
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
            }
        }
    }
}

pub fn is_excluded_app(bundle_id: &str, app_name: &str, excluded_ids: &[String]) -> bool {
    let lower_b = bundle_id.to_ascii_lowercase();
    let lower_a = app_name.to_ascii_lowercase();
    excluded_ids.iter().any(|ex| {
        let e = ex.to_ascii_lowercase();
        lower_b == e
            || lower_b.contains(&e)
            || lower_a.contains(&e)
            || (e.contains("1password") && (lower_b.contains("1password") || lower_a.contains("1password")))
            || (e.contains("bitwarden") && (lower_b.contains("bitwarden") || lower_a.contains("bitwarden")))
            || (e.contains("lastpass") && (lower_b.contains("lastpass") || lower_a.contains("lastpass")))
            || (e.contains("keepass") && (lower_b.contains("keepass") || lower_a.contains("keepass")))
    })
}

fn single_url_token(segment: &str) -> Option<String> {
    let trimmed = segment
        .trim()
        .trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | '<' | '>' | ','));
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    normalize_browser_url_for_context(trimmed, false)
}

pub(crate) fn is_browser_process(bundle_id: &str, app_name: &str) -> bool {
    let b = bundle_id.trim().to_ascii_lowercase();
    if b == "org.chromium.chromium" {
        return true;
    }
    let stem = b.strip_prefix("win.").unwrap_or(&b);
    let stem = stem.strip_suffix(".exe").unwrap_or(stem);
    if matches!(
        stem,
        "chrome"
            | "chrome_beta"
            | "chrome_dev"
            | "chrome_canary"
            | "chromium"
            | "msedge"
            | "msedge_beta"
            | "msedge_dev"
            | "msedge_canary"
            | "edge"
            | "firefox"
            | "firefox_nightly"
            | "firefox_developer_edition"
            | "brave"
            | "brave_beta"
            | "brave_nightly"
            | "vivaldi"
            | "opera"
            | "opera_gx"
            | "arc"
            | "dia"
            | "zen"
            | "waterfox"
            | "librewolf"
            | "duckduckgo"
            | "comet"
            | "airc"
            | "sigmaos"
            | "wavebox"
            | "sidekick"
            | "shift"
            | "tor"
            | "tor_browser"
            | "mullvad"
            | "mullvad_browser"
    ) {
        return true;
    }
    let app = app_name.trim().to_ascii_lowercase();
    matches!(
        app.as_str(),
        "chrome"
            | "google chrome"
            | "google chrome beta"
            | "google chrome dev"
            | "google chrome canary"
            | "chrome beta"
            | "chrome dev"
            | "chrome canary"
            | "chromium"
            | "edge"
            | "microsoft edge"
            | "microsoft edge beta"
            | "microsoft edge dev"
            | "microsoft edge canary"
            | "firefox"
            | "mozilla firefox"
            | "firefox developer edition"
            | "firefox nightly"
            | "brave"
            | "brave browser"
            | "brave beta"
            | "brave nightly"
            | "vivaldi"
            | "opera"
            | "opera gx"
            | "opera beta"
            | "opera developer"
            | "arc"
            | "dia"
            | "zen"
            | "zen browser"
            | "waterfox"
            | "librewolf"
            | "duckduckgo"
            | "comet"
            | "airc"
            | "sigmaos"
            | "wavebox"
            | "sidekick"
            | "shift"
            | "tor browser"
            | "mullvad browser"
    )
}

fn title_separator_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\s+(?:[-–—|·]|::)\s+").expect("valid title separator regex"))
}

fn unread_count_edge_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^(?:\(\d+\+?\)\s*)+|(?:\s*\(\d+\+?\))+$")
            .expect("valid unread count edge regex")
    })
}

fn browser_title_suffix_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:google\s+chrome(?:\s+(?:beta|dev|canary))?|chrome(?:\s+(?:beta|dev|canary))?|chromium|brave(?:\s+browser)?(?:\s+(?:beta|nightly))?|safari(?:\s+technology\s+preview)?|(?:mozilla\s+)?firefox(?:\s+(?:developer\s+edition|nightly))?|(?:microsoft\s+)?edge(?:\s+(?:beta|dev|canary))?|arc|dia|orion|opera(?:\s+(?:gx|beta|developer))?|vivaldi|duckduckgo|zen(?:\s+browser)?|comet|airc|sigmaos|wavebox|librewolf|mullvad\s+browser|waterfox|sidekick|shift|tor\s+browser)$",
        )
        .expect("valid browser title suffix regex")
    })
}

fn browser_status_suffix_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:pinned|(?:high\s+)?memory\s+usage|audio\s+playing|muted|\d+(?:\.\d+)?\s*[kmgt]?b)$",
        )
        .expect("valid browser status suffix regex")
    })
}

fn windows_browser_profile_suffix_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:inprivate|incognito|private\s+browsing|guest|work|personal|profile\s+\d+)$")
            .expect("valid windows browser profile suffix regex")
    })
}

fn edge_more_pages_suffix_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)\s+and\s+\d+\s+more\s+pages?$")
            .expect("valid edge more pages suffix regex")
    })
}

fn clean_title_segment(raw: &str, strip_unread_edges: bool) -> String {
    let trimmed = raw.trim();
    if strip_unread_edges {
        unread_count_edge_re()
            .replace_all(trimmed, "")
            .trim()
            .to_string()
    } else {
        trimmed.to_string()
    }
}

pub(crate) fn browser_page_title_segments(title: &str, strip_unread_edges: bool) -> Vec<String> {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }

    let mut segments: Vec<String> = title_separator_re()
        .split(trimmed)
        .map(|part| clean_title_segment(part, strip_unread_edges))
        .filter(|s| !s.is_empty())
        .collect();
    if segments.is_empty() {
        return Vec::new();
    }

    let mut stripped_browser_suffix = false;
    while segments.len() > 1 {
        let Some(last) = segments.last() else {
            break;
        };
        if browser_title_suffix_re().is_match(last) {
            segments.pop();
            stripped_browser_suffix = true;
        } else if browser_status_suffix_re().is_match(last)
            || (stripped_browser_suffix && windows_browser_profile_suffix_re().is_match(last))
        {
            segments.pop();
        } else {
            break;
        }
    }

    if stripped_browser_suffix {
        if let Some(last) = segments.last_mut() {
            let cleaned = clean_title_segment(
                &edge_more_pages_suffix_re().replace(last, ""),
                strip_unread_edges,
            );
            if cleaned.is_empty() {
                segments.pop();
            } else {
                *last = cleaned;
            }
        }
    }

    segments
}

/// Resolves a URL hint only for recognized Windows browsers, prioritizing the
/// trailing web-app title segment over any arbitrary URL mentioned in a page title.
pub fn infer_browser_url_hint(bundle_id: &str, app_name: &str, window_title: &str) -> Option<String> {
    if !is_browser_process(bundle_id, app_name) {
        return None;
    }

    // Inspect only the final title segment so email subjects or doc titles like
    // "Link https://app.slack.com - Google Docs" resolve to Google Docs, not Slack.
    let segments = browser_page_title_segments(window_title, false);
    let Some(final_segment) = segments.last().map(String::as_str) else {
        return None;
    };

    let url = match final_segment.to_ascii_lowercase().as_str() {
        "gmail" => "https://mail.google.com",
        "outlook" | "outlook mail" | "outlook on the web" => "https://outlook.office.com",
        "proton mail" => "https://mail.proton.me",
        "fastmail" => "https://app.fastmail.com",
        "superhuman" => "https://mail.superhuman.com",
        "slack" => "https://app.slack.com",
        "discord" => "https://discord.com",
        "microsoft teams" => "https://teams.microsoft.com",
        "whatsapp" | "whatsapp web" => "https://web.whatsapp.com",
        "linear" => "https://linear.app",
        "notion" => "https://www.notion.so",
        "github" => "https://github.com",
        "figma" => "https://www.figma.com",
        "google docs" => "https://docs.google.com",
        "google sheets" => "https://sheets.google.com",
        _ => return single_url_token(final_segment),
    };
    Some(url.to_string())
}

fn uia_element_belongs_to_hwnd(
    uia: &IUIAutomation,
    elem: &IUIAutomationElement,
    expected_hwnd: HWND,
) -> bool {
    let Ok(walker) = (unsafe { uia.RawViewWalker() }) else {
        return false;
    };
    let mut curr = elem.clone();
    for _ in 0..64 {
        if let Ok(elem_hwnd) = unsafe { curr.CurrentNativeWindowHandle() } {
            if !elem_hwnd.is_invalid() {
                let root = unsafe { GetAncestor(elem_hwnd, GA_ROOT) };
                return elem_hwnd == expected_hwnd || root == expected_hwnd;
            }
        }
        curr = match unsafe { walker.GetParentElement(&curr) } {
            Ok(parent) => parent,
            Err(_) => return false,
        };
    }
    false
}

fn path_has_prefix_segment(path_lower: &str, prefix: &str) -> bool {
    path_lower == prefix
        || path_lower
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with('/'))
}

fn safe_static_url_suffix(host: &str, path: &str) -> &'static str {
    let lower = path.to_ascii_lowercase();
    if path_has_prefix_segment(&lower, "/search") {
        return "/search";
    }
    if matches!(
        host,
        "icloud.com" | "www.icloud.com" | "fastmail.com" | "www.fastmail.com"
    ) && path_has_prefix_segment(&lower, "/mail")
    {
        return "/mail";
    }
    if matches!(host, "mailfence.com" | "www.mailfence.com") {
        if path_has_prefix_segment(&lower, "/flat") {
            return "/flat";
        }
        if path_has_prefix_segment(&lower, "/sw") {
            return "/sw";
        }
    }
    if path_has_prefix_segment(&lower, "/owa") {
        return "/owa";
    }
    if path_has_prefix_segment(&lower, "/roundcube") {
        return "/roundcube";
    }
    if path_has_prefix_segment(&lower, "/webmail") {
        return "/webmail";
    }
    ""
}

pub(crate) fn normalize_browser_url_for_context(
    raw: &str,
    allow_schemeless: bool,
) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let has_http_scheme = lower.starts_with("http://") || lower.starts_with("https://");
    let to_parse = if has_http_scheme {
        trimmed.to_string()
    } else {
        if !allow_schemeless || lower.contains("://") {
            return None;
        }
        let authority = trimmed.split(['/', '?', '#']).next().unwrap_or("");
        if let Some((_, after_colon)) = authority.split_once(':') {
            if after_colon.is_empty() || !after_colon.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
        }
        let host_only_raw = authority.split(':').next().unwrap_or("");
        let host_only = host_only_raw.strip_suffix('.').unwrap_or(host_only_raw);
        if host_only.is_empty()
            || host_only.starts_with('.')
            || host_only.ends_with('.')
            || host_only.contains("..")
            || (!host_only.contains('.') && !host_only.eq_ignore_ascii_case("localhost"))
        {
            return None;
        }
        format!("https://{trimmed}")
    };

    let parsed = Url::parse(&to_parse).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let raw_host = parsed.host_str()?.to_ascii_lowercase();
    let host = raw_host.strip_suffix('.').unwrap_or(&raw_host);
    if host.is_empty()
        || host.starts_with('.')
        || host.ends_with('.')
        || host.contains("..")
        || (!host.contains('.') && host != "localhost")
    {
        return None;
    }
    let suffix = safe_static_url_suffix(host, parsed.path());
    Some(format!("{}://{}{}", parsed.scheme(), host, suffix))
}

pub(crate) fn is_browser_address_bar_control(
    automation_id: &str,
    class_name: &str,
    access_key: &str,
) -> bool {
    let id_lower = automation_id.trim().to_ascii_lowercase();
    let class_lower = class_name.trim().to_ascii_lowercase();
    let key_lower = access_key.trim().to_ascii_lowercase();
    matches!(id_lower.as_str(), "addresseditbox" | "urlbar-input")
        || class_lower == "omniboxviewviews"
        || key_lower.contains("ctrl+l")
        || key_lower.contains("alt+d")
}

fn uia_element_belongs_to_target(
    uia: &IUIAutomation,
    elem: &IUIAutomationElement,
    expected_hwnd: HWND,
    expected_pid: u32,
) -> bool {
    let ok_pid = unsafe { elem.CurrentProcessId() }
        .ok()
        .is_some_and(|p| p > 0 && p as u32 == expected_pid);
    ok_pid && uia_element_belongs_to_hwnd(uia, elem, expected_hwnd)
}

fn with_uia_session<T>(
    expected_hwnd: HWND,
    expected_pid: u32,
    f: impl FnOnce(&IUIAutomation) -> T,
) -> Option<T> {
    if expected_hwnd.is_invalid()
        || expected_pid == 0
        || unsafe { GetForegroundWindow() } != expected_hwnd
    {
        return None;
    }
    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }
    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let uia: IUIAutomation =
        unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }.ok()?;
    let out = f(&uia);
    if unsafe { GetForegroundWindow() } != expected_hwnd {
        return None;
    }
    Some(out)
}

fn with_focused_uia_element<T>(
    expected_hwnd: HWND,
    expected_pid: u32,
    f: impl FnOnce(&IUIAutomationElement) -> T,
) -> Option<T> {
    with_uia_session(expected_hwnd, expected_pid, |uia| {
        let elem = unsafe { uia.GetFocusedElement() }.ok()?;
        if !uia_element_belongs_to_target(uia, &elem, expected_hwnd, expected_pid) {
            return None;
        }
        Some(f(&elem))
    })
    .flatten()
}

fn read_uia_element_value(elem: &IUIAutomationElement) -> Option<String> {
    let unk = unsafe { elem.GetCurrentPattern(UIA_ValuePatternId) }.ok()?;
    let val_pat = unk.cast::<IUIAutomationValuePattern>().ok()?;
    let bstr = unsafe { val_pat.CurrentValue() }.ok()?;
    let s = String::from_utf16_lossy(&bstr);
    let trimmed = s.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

pub(crate) fn resolve_outermost_document_url_from_chain<'a>(
    document_values: impl IntoIterator<Item = Option<&'a str>>,
) -> Option<String> {
    let mut outermost_url = None;
    for raw in document_values {
        // Every enclosing Document clears any inner iframe candidate before accepting
        // a valid outer origin, so a third-party iframe cannot bypass chrome fallback.
        outermost_url = raw.and_then(|val| normalize_browser_url_for_context(val, false));
    }
    outermost_url
}

fn read_outermost_document_url(
    uia: &IUIAutomation,
    focused: &IUIAutomationElement,
    expected_hwnd: HWND,
) -> Option<String> {
    let walker = unsafe { uia.RawViewWalker() }.ok()?;
    let mut curr = focused.clone();
    let mut reached_top_hwnd = false;
    let mut doc_values: Vec<Option<String>> = Vec::new();

    for _ in 0..64 {
        let Ok(control_type) = (unsafe { curr.CurrentControlType() }) else {
            return None;
        };
        if control_type == UIA_DocumentControlTypeId {
            doc_values.push(read_uia_element_value(&curr));
        }
        if let Ok(elem_hwnd) = unsafe { curr.CurrentNativeWindowHandle() } {
            if !elem_hwnd.is_invalid() {
                if elem_hwnd == expected_hwnd {
                    reached_top_hwnd = true;
                    break;
                }
                if unsafe { GetAncestor(elem_hwnd, GA_ROOT) } != expected_hwnd {
                    return None;
                }
            }
        }
        curr = match unsafe { walker.GetParentElement(&curr) } {
            Ok(parent) => parent,
            Err(_) => return None,
        };
    }
    if !reached_top_hwnd || unsafe { GetForegroundWindow() } != expected_hwnd {
        return None;
    }
    resolve_outermost_document_url_from_chain(doc_values.iter().map(Option::as_deref))
}

fn should_skip_chrome_uia_node(control_type: Option<UIA_CONTROLTYPE_ID>) -> bool {
    // Fail closed: if UIA cannot report the node's control type, do not traverse
    // into it because it could be an unidentified web Document subtree.
    control_type.is_none() || control_type == Some(UIA_DocumentControlTypeId)
}

fn should_read_chrome_edit_address_bar(has_keyboard_focus: Option<bool>) -> bool {
    // Fail closed: only read the address bar when UIA explicitly confirms it
    // does not currently have keyboard focus (the user is not typing a new URL).
    matches!(has_keyboard_focus, Some(false))
}

fn read_browser_chrome_address_bar_url(
    uia: &IUIAutomation,
    expected_hwnd: HWND,
    expected_pid: u32,
) -> Option<String> {
    const MAX_NODES: usize = 128;
    const MAX_DEPTH: usize = 10;

    let root = unsafe { uia.ElementFromHandle(expected_hwnd) }.ok()?;
    let root_pid = unsafe { root.CurrentProcessId() }.ok()?;
    if root_pid <= 0 || root_pid as u32 != expected_pid {
        return None;
    }
    let walker = unsafe { uia.ControlViewWalker() }.ok()?;

    let mut queue = VecDeque::new();
    queue.push_back((root, 0usize));
    let mut visited = 0usize;

    while let Some((elem, depth)) = queue.pop_front() {
        if visited >= MAX_NODES {
            break;
        }
        visited += 1;
        if unsafe { GetForegroundWindow() } != expected_hwnd {
            return None;
        }

        let control_type = unsafe { elem.CurrentControlType() }.ok();
        if should_skip_chrome_uia_node(control_type) {
            continue;
        }
        if control_type == Some(UIA_EditControlTypeId) {
            let has_focus = unsafe { elem.CurrentHasKeyboardFocus() }
                .ok()
                .map(|b| b.as_bool());
            if should_read_chrome_edit_address_bar(has_focus) {
                let auto_id = unsafe { elem.CurrentAutomationId() }
                    .ok()
                    .map(|b| String::from_utf16_lossy(&b))
                    .unwrap_or_default();
                let class_name = unsafe { elem.CurrentClassName() }
                    .ok()
                    .map(|b| String::from_utf16_lossy(&b))
                    .unwrap_or_default();
                let access_key = unsafe { elem.CurrentAccessKey() }
                    .ok()
                    .map(|b| String::from_utf16_lossy(&b))
                    .unwrap_or_default();
                if is_browser_address_bar_control(&auto_id, &class_name, &access_key) {
                    if let Some(val) = read_uia_element_value(&elem) {
                        if let Some(norm) = normalize_browser_url_for_context(&val, true) {
                            if unsafe { GetForegroundWindow() } == expected_hwnd {
                                return Some(norm);
                            }
                        }
                    }
                }
            }
        }

        if depth < MAX_DEPTH {
            if let Ok(mut child) = unsafe { walker.GetFirstChildElement(&elem) } {
                loop {
                    if visited + queue.len() >= MAX_NODES {
                        break;
                    }
                    queue.push_back((child.clone(), depth + 1));
                    match unsafe { walker.GetNextSiblingElement(&child) } {
                        Ok(next) => child = next,
                        Err(_) => break,
                    }
                }
            }
        }
    }
    None
}

fn read_uia_browser_url_in_session(
    uia: &IUIAutomation,
    expected_hwnd: HWND,
    expected_pid: u32,
    focused: Option<&IUIAutomationElement>,
) -> Option<String> {
    focused
        .and_then(|elem| read_outermost_document_url(uia, elem, expected_hwnd))
        .or_else(|| read_browser_chrome_address_bar_url(uia, expected_hwnd, expected_pid))
}

fn read_uia_browser_url(expected_hwnd: HWND, expected_pid: u32) -> Option<String> {
    with_uia_session(expected_hwnd, expected_pid, |uia| {
        let focused = unsafe { uia.GetFocusedElement() }
            .ok()
            .filter(|elem| uia_element_belongs_to_target(uia, elem, expected_hwnd, expected_pid));
        read_uia_browser_url_in_session(uia, expected_hwnd, expected_pid, focused.as_ref())
    })
    .flatten()
}

fn read_text_pattern_selection_detailed(elem: &IUIAutomationElement) -> TextSelectionRead {
    let Ok(unk) = (unsafe { elem.GetCurrentPattern(UIA_TextPatternId) }) else {
        return TextSelectionRead::Unreadable;
    };
    let Ok(text_pat) = unk.cast::<IUIAutomationTextPattern>() else {
        return TextSelectionRead::Unreadable;
    };
    let Ok(ranges) = (unsafe { text_pat.GetSelection() }) else {
        return TextSelectionRead::Unreadable;
    };
    let Ok(len) = (unsafe { ranges.Length() }) else {
        return TextSelectionRead::Unreadable;
    };
    if len <= 0 {
        return TextSelectionRead::Empty;
    }
    let first_bstr = unsafe { ranges.GetElement(0) }.ok().and_then(|first| {
        let cap = if len == 1 {
            MAX_SAFE_SELECTION_CHARS + 1
        } else {
            4096
        };
        unsafe { first.GetText(cap) }.ok()
    });
    classify_uia_selection(
        len,
        first_bstr.as_ref().map(|b| &**b),
        MAX_SAFE_SELECTION_CHARS as usize,
    )
}

/// Re-reads the live UIA text selection for `expected_hwnd`/`expected_pid` without
/// falling back to `DocumentRange` (returns `None` if focus moved, unreadable, multi-range,
/// or oversized beyond [`MAX_SAFE_SELECTION_CHARS`]).
pub fn read_live_selected_text(expected_hwnd: isize, expected_pid: u32) -> Option<String> {
    if expected_hwnd == 0 || expected_pid == 0 {
        return None;
    }
    let hwnd = HWND(expected_hwnd as *mut std::ffi::c_void);
    with_focused_uia_element(hwnd, expected_pid, |elem| {
        match read_text_pattern_selection_detailed(elem) {
            TextSelectionRead::Complete(s) => Some(s),
            TextSelectionRead::UnsafeForReplacement { .. }
            | TextSelectionRead::Empty
            | TextSelectionRead::Unreadable => None,
        }
    })
    .flatten()
}

fn read_uia_runtime_id(elem: &IUIAutomationElement) -> Vec<i32> {
    let Ok(arr) = (unsafe { elem.GetRuntimeId() }) else {
        return Vec::new();
    };
    let arr_ptr: *mut SAFEARRAY = arr;
    if arr_ptr.is_null() {
        return Vec::new();
    }
    let mut out = Vec::new();
    if unsafe { SafeArrayGetDim(arr_ptr) } == 1
        && unsafe { SafeArrayGetElemsize(arr_ptr) } == size_of::<i32>() as u32
    {
        if let (Ok(lbound), Ok(ubound)) = unsafe {
            (
                SafeArrayGetLBound(arr_ptr, 1),
                SafeArrayGetUBound(arr_ptr, 1),
            )
        } {
            let count_i64 = i64::from(ubound) - i64::from(lbound) + 1;
            if (1..=64).contains(&count_i64) {
                let count = count_i64 as usize;
                let mut data_ptr: *mut std::ffi::c_void = std::ptr::null_mut();
                if unsafe { SafeArrayAccessData(arr_ptr, &mut data_ptr) }.is_ok()
                    && !data_ptr.is_null()
                {
                    let slice =
                        unsafe { std::slice::from_raw_parts(data_ptr as *const i32, count) };
                    out.extend_from_slice(slice);
                    let _ = unsafe { SafeArrayUnaccessData(arr_ptr) };
                }
            }
        }
    }
    let _ = unsafe { SafeArrayDestroy(arr_ptr) };
    out
}

fn read_focused_control_identity(
    expected_hwnd: HWND,
    elem: &IUIAutomationElement,
) -> FocusedControlIdentity {
    let focus_hwnd = window_focus_hwnd(expected_hwnd.0 as isize);
    let uia_native_hwnd = unsafe { elem.CurrentNativeWindowHandle() }
        .ok()
        .map(|h| h.0 as isize)
        .unwrap_or(0);
    let control_type = unsafe { elem.CurrentControlType() }.map(|c| c.0).unwrap_or(0);
    let automation_id = unsafe { elem.CurrentAutomationId() }
        .ok()
        .map(|b| String::from_utf16_lossy(&b))
        .unwrap_or_default();
    let class_name = unsafe { elem.CurrentClassName() }
        .ok()
        .map(|b| String::from_utf16_lossy(&b))
        .unwrap_or_default();
    let runtime_id = read_uia_runtime_id(elem);
    FocusedControlIdentity {
        focus_hwnd,
        uia_native_hwnd,
        control_type,
        automation_id,
        class_name,
        runtime_id,
    }
}

/// Reads the live UIA focused-control identity for `expected_hwnd`/`expected_pid`,
/// returning `None` if foreground focus changed or UIA inspection failed.
pub fn read_live_focused_control(
    expected_hwnd: isize,
    expected_pid: u32,
) -> Option<FocusedControlIdentity> {
    if expected_hwnd == 0 || expected_pid == 0 {
        return None;
    }
    let hwnd = HWND(expected_hwnd as *mut std::ffi::c_void);
    with_focused_uia_element(hwnd, expected_pid, |elem| {
        read_focused_control_identity(hwnd, elem)
    })
}

/// Where the user was when they pressed the trigger: the foreground window and its focused
/// child. Holds no content, so it is captured even when app context is off.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TriggerTarget {
    pub hwnd: isize,
    pub focus_hwnd: isize,
}

pub fn capture_trigger_target() -> Option<TriggerTarget> {
    let hwnd = unsafe { GetForegroundWindow() }.0 as isize;
    (hwnd != 0).then(|| TriggerTarget {
        hwnd,
        focus_hwnd: window_focus_hwnd(hwnd),
    })
}

/// Whether `live` is still the window and field `expected` was captured in. An unknown
/// original target never matches, so Enter is not pressed somewhere unverified. Windows may not
/// report the focused child; then `control_verified` (a matching UIA control) has to vouch for it.
pub fn trigger_target_matches(
    expected: Option<TriggerTarget>,
    live: Option<TriggerTarget>,
    control_verified: bool,
) -> bool {
    match (expected, live) {
        (Some(exp), Some(live)) if exp.hwnd == live.hwnd => {
            if exp.focus_hwnd == 0 {
                control_verified
            } else {
                exp.focus_hwnd == live.focus_hwnd
            }
        }
        _ => false,
    }
}

/// Compares control identity. `class_name` is left out: browsers and Electron apps report the HTML
/// class list there, which changes once text is inserted (e.g. an editor's "blank" class).
pub fn focused_control_matches(
    expected: Option<&FocusedControlIdentity>,
    live: Option<&FocusedControlIdentity>,
) -> bool {
    match expected {
        Some(exp) => live.is_some_and(|live| {
            let runtime_ok = if !exp.runtime_id.is_empty() && !live.runtime_id.is_empty() {
                exp.runtime_id == live.runtime_id
            } else {
                true
            };
            live.focus_hwnd == exp.focus_hwnd
                && live.uia_native_hwnd == exp.uia_native_hwnd
                && live.control_type == exp.control_type
                && live.automation_id == exp.automation_id
                && runtime_ok
        }),
        None => true,
    }
}

pub fn has_stable_post_paste_identity(ctrl: &FocusedControlIdentity) -> bool {
    !ctrl.runtime_id.is_empty()
        || !ctrl.automation_id.trim().is_empty()
        || ctrl.uia_native_hwnd != 0
}

pub fn focused_control_matches_for_post_paste_learning(
    expected: Option<&FocusedControlIdentity>,
    live: Option<&FocusedControlIdentity>,
) -> bool {
    match (expected, live) {
        (Some(exp), Some(live)) => {
            has_stable_post_paste_identity(exp)
                && has_stable_post_paste_identity(live)
                && focused_control_matches(Some(exp), Some(live))
                && exp.runtime_id == live.runtime_id
        }
        _ => false,
    }
}

pub(crate) fn classify_uia_surrounding_text(
    utf16_units: &[u16],
    max_units: usize,
) -> (String, bool) {
    if utf16_units.len() > max_units {
        let mut end = max_units;
        if end > 0 && (0xD800..=0xDBFF).contains(&utf16_units[end - 1]) {
            end -= 1;
        }
        (String::from_utf16_lossy(&utf16_units[..end]), true)
    } else {
        (String::from_utf16_lossy(utf16_units), false)
    }
}

fn read_uia_focus_info_from_element(
    expected_hwnd: HWND,
    elem: &IUIAutomationElement,
) -> (
    Option<String>,
    bool,
    bool,
    Option<String>,
    bool,
    Option<CaretAnchor>,
    Option<FocusedControlIdentity>,
) {
    let focused_control = Some(read_focused_control_identity(expected_hwnd, elem));
    let caret_rect = unsafe { elem.CurrentBoundingRectangle() }
        .ok()
        .and_then(|r: RECT| {
            if r.right > r.left && r.bottom > r.top {
                Some(CaretAnchor {
                    x: r.left,
                    y: r.top,
                    width: r.right - r.left,
                    height: r.bottom - r.top,
                })
            } else {
                None
            }
        });

    let (selected_text, selected_text_unsafe, selection_state_unreadable) =
        selection_fields_from_read(read_text_pattern_selection_detailed(elem));
    let mut surrounding_text: Option<String> = None;
    let mut surrounding_text_truncated = false;

    if let Ok(unk) = unsafe { elem.GetCurrentPattern(UIA_TextPatternId) } {
        if let Ok(text_pat) = unk.cast::<IUIAutomationTextPattern>() {
            if let Ok(doc) = unsafe { text_pat.DocumentRange() } {
                if let Ok(bstr) =
                    unsafe { doc.GetText(MAX_SURROUNDING_TEXT_UTF16_UNITS + 2) }
                {
                    let (text, truncated) = classify_uia_surrounding_text(
                        &*bstr,
                        MAX_SURROUNDING_TEXT_UTF16_UNITS as usize,
                    );
                    surrounding_text = Some(text);
                    surrounding_text_truncated = truncated;
                }
            }
        }
    }

    if surrounding_text.is_none() {
        if let Ok(unk) = unsafe { elem.GetCurrentPattern(UIA_ValuePatternId) } {
            if let Ok(val_pat) = unk.cast::<IUIAutomationValuePattern>() {
                if let Ok(bstr) = unsafe { val_pat.CurrentValue() } {
                    let (text, truncated) = classify_uia_surrounding_text(
                        &*bstr,
                        MAX_SURROUNDING_TEXT_UTF16_UNITS as usize,
                    );
                    surrounding_text = Some(text);
                    surrounding_text_truncated = truncated;
                }
            }
        }
    }

    (
        selected_text,
        selected_text_unsafe,
        selection_state_unreadable,
        surrounding_text,
        surrounding_text_truncated,
        caret_rect,
        focused_control,
    )
}

fn read_uia_focus_info(
    expected_hwnd: HWND,
    expected_pid: u32,
) -> (
    Option<String>,
    bool,
    bool,
    Option<String>,
    bool,
    Option<CaretAnchor>,
    Option<FocusedControlIdentity>,
) {
    with_focused_uia_element(expected_hwnd, expected_pid, |elem| {
        read_uia_focus_info_from_element(expected_hwnd, elem)
    })
    .unwrap_or((None, false, true, None, false, None, None))
}

/// Resolves the active browser window's origin via UI Automation when `hwnd_raw`
/// is still the foreground window and belongs to a known browser process.
pub fn resolve_browser_url_for_window(
    hwnd_raw: isize,
    pid: u32,
    bundle_id: &str,
    app_name: &str,
) -> Option<String> {
    if hwnd_raw == 0 || pid == 0 || !is_browser_process(bundle_id, app_name) {
        return None;
    }
    read_uia_browser_url(HWND(hwnd_raw as *mut std::ffi::c_void), pid)
}

/// Captures active foreground window metadata + UIA text selection & caret rect.
pub fn capture_active_window_context(
    excluded_ids: &[String],
    include_uia_text: bool,
) -> ActiveWindowContext {
    let hwnd = unsafe { GetForegroundWindow() };
    let mut pid: u32 = 0;
    if !hwnd.is_invalid() {
        unsafe {
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
        }
    }
    let exe_path = process_exe_path(pid);
    let exe_name = exe_path
        .as_ref()
        .and_then(|p| p.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("unknown.exe")
        .to_string();
    let bundle_id = format!("win.{}", exe_name.to_ascii_lowercase());
    let app_name = friendly_app_name_from_exe(&exe_name);
    let window_title = if hwnd.is_invalid() {
        String::new()
    } else {
        hwnd_window_title(hwnd)
    };
    let excluded = is_excluded_app(&bundle_id, &app_name, excluded_ids);

    let (
        selected_text,
        selected_text_unsafe_for_replacement,
        selection_state_unreadable,
        surrounding_text,
        surrounding_text_truncated,
        caret_rect,
        focused_control,
    ) = if !excluded && include_uia_text {
        read_uia_focus_info(hwnd, pid)
    } else {
        (None, false, true, None, false, None, None)
    };

    let url_hint = if !excluded {
        infer_browser_url_hint(&bundle_id, &app_name, &window_title)
    } else {
        None
    };

    ActiveWindowContext {
        hwnd: hwnd.0 as isize,
        pid,
        app_name,
        bundle_id,
        exe_path,
        window_title: if excluded { String::new() } else { window_title },
        selected_text,
        selected_text_unsafe_for_replacement,
        selection_state_unreadable,
        surrounding_text,
        surrounding_text_truncated,
        url_hint,
        url_hint_verified: false,
        caret_rect,
        focused_control,
        is_excluded: excluded,
    }
}

pub(crate) fn collect_ambient_snapshot_from_context(
    ctx: ActiveWindowContext,
    resolve_url: impl FnOnce(&ActiveWindowContext) -> Option<String>,
) -> Option<AmbientSnapshotSample> {
    if ctx.is_excluded || (ctx.window_title.is_empty() && ctx.pid == 0) {
        return None;
    }
    let resolved_url = resolve_url(&ctx).or(ctx.url_hint);
    Some(AmbientSnapshotSample {
        captured_at: chrono::Utc::now().to_rfc3339(),
        app_name: ctx.app_name,
        bundle_id: ctx.bundle_id,
        window_title: ctx.window_title,
        url: resolved_url,
        text_snippet: None,
    })
}

pub fn collect_ambient_snapshot(excluded_ids: &[String]) -> Option<AmbientSnapshotSample> {
    let ctx = capture_active_window_context(excluded_ids, false);
    collect_ambient_snapshot_from_context(ctx, |c| {
        resolve_browser_url_for_window(c.hwnd, c.pid, &c.bundle_id, &c.app_name)
    })
}

/// Enumerates visible top-level desktop applications (matching Privacy excluded-app picker).
pub fn list_running_apps() -> Vec<RunningAppInfo> {
    struct EnumState {
        seen: HashSet<String>,
        apps: Vec<RunningAppInfo>,
        self_pid: u32,
    }

    unsafe extern "system" fn enum_proc(hwnd: HWND, lparam: LPARAM) -> windows::core::BOOL {
        let state = unsafe { &mut *(lparam.0 as *mut EnumState) };
        if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
            return true.into();
        }
        let title = hwnd_window_title(hwnd);
        if title.trim().is_empty() {
            return true.into();
        }
        let mut pid: u32 = 0;
        unsafe {
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
        }
        if pid == 0 || pid == state.self_pid {
            return true.into();
        }
        if let Some(exe_path) = process_exe_path(pid) {
            let exe_name = exe_path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            if exe_name.is_empty() {
                return true.into();
            }
            let bundle_id = format!("win.{}", exe_name.to_ascii_lowercase());
            if state.seen.insert(bundle_id.clone()) {
                state.apps.push(RunningAppInfo {
                    pid,
                    name: friendly_app_name_from_exe(&exe_name),
                    bundle_id,
                    exe_path,
                    window_title: title,
                });
            }
        }
        true.into()
    }

    let mut state = EnumState {
        seen: HashSet::new(),
        apps: Vec::new(),
        self_pid: std::process::id(),
    };
    unsafe {
        let _ = EnumWindows(Some(enum_proc), LPARAM(&mut state as *mut EnumState as isize));
    }
    state
        .apps
        .sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    state.apps
}

pub struct AmbientCollectorHandle {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl AmbientCollectorHandle {
    pub fn start<G, F>(interval_secs: u64, collect_exclusions: G, on_sample: F) -> Self
    where
        G: Fn() -> Option<Vec<String>> + Send + Sync + 'static,
        F: Fn(AmbientSnapshotSample) + Send + Sync + 'static,
    {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_clone = stop.clone();
        std::thread::Builder::new()
            .name("resonant-ambient-collector".to_string())
            .spawn(move || {
                while !stop_clone.load(std::sync::atomic::Ordering::SeqCst) {
                    if let Some(excluded_ids) = collect_exclusions() {
                        if let Some(sample) = collect_ambient_snapshot(&excluded_ids) {
                            on_sample(sample);
                        }
                    }
                    for _ in 0..interval_secs.max(1) {
                        if stop_clone.load(std::sync::atomic::Ordering::SeqCst) {
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_secs(1));
                    }
                }
            })
            .ok();
        Self { stop }
    }
}

impl Drop for AmbientCollectorHandle {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn password_managers_are_excluded() {
        let excluded = vec!["1password".to_string(), "bitwarden".to_string()];
        assert!(is_excluded_app("win.1password.exe", "1Password", &excluded));
        assert!(is_excluded_app("win.bitwarden.exe", "Bitwarden", &excluded));
        assert!(!is_excluded_app("win.notepad.exe", "Notepad", &excluded));
    }

    #[test]
    fn friendly_names_map_cleanly() {
        assert_eq!(friendly_app_name_from_exe("Code.exe"), "VS Code");
        assert_eq!(friendly_app_name_from_exe("msedge.exe"), "Microsoft Edge");
    }

    #[test]
    fn uia_selection_classification_rejects_multirange_and_oversized() {
        assert_eq!(classify_uia_selection(0, None, 100), TextSelectionRead::Empty);
        assert_eq!(
            classify_uia_selection(1, None, 100),
            TextSelectionRead::UnsafeForReplacement { preview: None }
        );
        // A bare caret reads as an empty range, which is safe.
        assert_eq!(classify_uia_selection(1, Some(&[]), 100), TextSelectionRead::Empty);

        let blank: Vec<u16> = "   \r\n\t ".encode_utf16().collect();
        assert_eq!(
            classify_uia_selection(1, Some(&blank), 100),
            TextSelectionRead::Empty
        );

        let five_k: Vec<u16> = "a".repeat(5_000).encode_utf16().collect();
        assert_eq!(
            classify_uia_selection(1, Some(&five_k), MAX_SAFE_SELECTION_CHARS as usize),
            TextSelectionRead::Complete("a".repeat(5_000))
        );

        let exact_cap: Vec<u16> = "b".repeat(MAX_SAFE_SELECTION_CHARS as usize)
            .encode_utf16()
            .collect();
        assert_eq!(
            classify_uia_selection(1, Some(&exact_cap), MAX_SAFE_SELECTION_CHARS as usize),
            TextSelectionRead::Complete("b".repeat(MAX_SAFE_SELECTION_CHARS as usize))
        );

        let oversized: Vec<u16> = "c".repeat(MAX_SAFE_SELECTION_CHARS as usize + 1)
            .encode_utf16()
            .collect();
        assert_eq!(
            classify_uia_selection(1, Some(&oversized), MAX_SAFE_SELECTION_CHARS as usize),
            TextSelectionRead::UnsafeForReplacement {
                preview: Some("c".repeat(4096)),
            }
        );

        let multi: Vec<u16> = "hello".encode_utf16().collect();
        assert_eq!(
            classify_uia_selection(2, Some(&multi), MAX_SAFE_SELECTION_CHARS as usize),
            TextSelectionRead::UnsafeForReplacement {
                preview: Some("hello".to_string()),
            }
        );
        assert_eq!(
            classify_uia_selection(2, None, MAX_SAFE_SELECTION_CHARS as usize),
            TextSelectionRead::UnsafeForReplacement { preview: None }
        );
        assert_eq!(
            selection_fields_from_read(TextSelectionRead::Empty),
            (None, false, false)
        );
        assert_eq!(
            selection_fields_from_read(TextSelectionRead::Unreadable),
            (None, false, true)
        );
        assert_eq!(
            selection_fields_from_read(TextSelectionRead::Complete("Jo".to_string())),
            (Some("Jo".to_string()), false, false)
        );
        assert_eq!(
            selection_fields_from_read(TextSelectionRead::UnsafeForReplacement {
                preview: Some("big".to_string()),
            }),
            (Some("big".to_string()), true, false)
        );
    }

    #[test]
    fn trigger_target_must_be_known_and_unchanged() {
        let at = |hwnd, focus_hwnd| Some(TriggerTarget { hwnd, focus_hwnd });
        assert!(trigger_target_matches(at(1, 2), at(1, 2), false));
        assert!(!trigger_target_matches(at(1, 0), at(1, 5), false));
        assert!(trigger_target_matches(at(1, 0), at(1, 5), true));
        assert!(!trigger_target_matches(at(1, 2), at(1, 3), true));
        assert!(!trigger_target_matches(at(1, 2), at(9, 2), true));
        assert!(!trigger_target_matches(None, at(1, 2), true));
        assert!(!trigger_target_matches(at(1, 2), None, true));
    }

    #[test]
    fn focused_control_identity_detects_intra_window_focus_drift() {
        let base = FocusedControlIdentity {
            focus_hwnd: 1001,
            uia_native_hwnd: 1001,
            control_type: 50004,
            automation_id: "BodyEditor".into(),
            class_name: "_WwG".into(),
            runtime_id: vec![42, 1001, 7],
        };
        assert!(focused_control_matches(Some(&base), Some(&base)));
        assert!(focused_control_matches_for_post_paste_learning(
            Some(&base),
            Some(&base)
        ));
        assert!(!focused_control_matches(Some(&base), None));

        let restyled = FocusedControlIdentity {
            class_name: "ql-editor".into(),
            ..base.clone()
        };
        assert!(focused_control_matches(Some(&base), Some(&restyled)));
        assert!(focused_control_matches_for_post_paste_learning(
            Some(&base),
            Some(&restyled)
        ));

        let shifted_control = FocusedControlIdentity {
            automation_id: "SearchBox".into(),
            ..base.clone()
        };
        assert!(!focused_control_matches(Some(&base), Some(&shifted_control)));

        let shifted_child_hwnd = FocusedControlIdentity {
            focus_hwnd: 1002,
            ..base.clone()
        };
        assert!(!focused_control_matches(
            Some(&base),
            Some(&shifted_child_hwnd)
        ));

        let shifted_runtime = FocusedControlIdentity {
            runtime_id: vec![42, 1001, 8],
            ..base.clone()
        };
        assert!(!focused_control_matches_for_post_paste_learning(
            Some(&base),
            Some(&shifted_runtime)
        ));

        // Anonymous sibling browser controls with zero native HWND and no AutomationId
        // must fail stability checks unless RuntimeId distinguishes and matches them.
        let anon_zero = FocusedControlIdentity {
            focus_hwnd: 0,
            uia_native_hwnd: 0,
            control_type: 50004,
            automation_id: String::new(),
            class_name: String::new(),
            runtime_id: Vec::new(),
        };
        assert!(!has_stable_post_paste_identity(&anon_zero));
        assert!(!focused_control_matches_for_post_paste_learning(
            Some(&anon_zero),
            Some(&anon_zero)
        ));

        let anon_with_runtime_a = FocusedControlIdentity {
            runtime_id: vec![42, 999, 1],
            ..anon_zero.clone()
        };
        let anon_with_runtime_b = FocusedControlIdentity {
            runtime_id: vec![42, 999, 2],
            ..anon_zero.clone()
        };
        assert!(focused_control_matches_for_post_paste_learning(
            Some(&anon_with_runtime_a),
            Some(&anon_with_runtime_a)
        ));
        assert!(!focused_control_matches_for_post_paste_learning(
            Some(&anon_with_runtime_a),
            Some(&anon_with_runtime_b)
        ));
        assert!(!focused_control_matches_for_post_paste_learning(
            Some(&anon_with_runtime_a),
            Some(&anon_zero)
        ));
    }

    #[test]
    fn infer_browser_url_hint_resolves_web_app_titles_and_ignores_subjects() {
        assert_eq!(
            infer_browser_url_hint(
                "win.chrome.exe",
                "Google Chrome",
                "Inbox (3) - alex@company.com - Gmail - Google Chrome"
            )
            .as_deref(),
            Some("https://mail.google.com")
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.msedge.exe",
                "Microsoft Edge",
                "Re: Gmail thread - Q4 Roadmap - Google Docs - Microsoft Edge"
            )
            .as_deref(),
            Some("https://docs.google.com")
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.chrome.exe",
                "Google Chrome",
                "Link https://app.slack.com - Google Docs - Google Chrome"
            )
            .as_deref(),
            Some("https://docs.google.com")
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.chrome.exe",
                "Google Chrome",
                "https://linear.app/example-workspace - Google Chrome"
            )
            .as_deref(),
            Some("https://linear.app")
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.chrome.exe",
                "Google Chrome",
                "https://portal.example.com/account?token=secret - Google Chrome"
            )
            .as_deref(),
            Some("https://portal.example.com")
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.chrome.exe",
                "Google Chrome",
                "Re: https://app.slack.com - Custom Portal - Google Chrome"
            ),
            None
        );
        assert_eq!(
            infer_browser_url_hint(
                "win.olk.exe",
                "Outlook",
                "Check https://app.slack.com - Outlook"
            ),
            None
        );
        assert_eq!(
            infer_browser_url_hint("win.notepad.exe", "Notepad", "Gmail notes - Notepad"),
            None
        );
    }

    #[test]
    fn outermost_document_chain_clears_inner_iframe_when_outer_lacks_valid_url() {
        assert_eq!(
            resolve_outermost_document_url_from_chain([
                Some("https://embed.thirdparty.com/editor"),
                None,
            ]),
            None
        );
        assert_eq!(
            resolve_outermost_document_url_from_chain([
                Some("https://embed.thirdparty.com/editor"),
                Some("about:blank"),
            ]),
            None
        );
        assert_eq!(
            resolve_outermost_document_url_from_chain([
                Some("https://embed.thirdparty.com/editor"),
                Some("https://portal.example.com/doc?id=1"),
            ])
            .as_deref(),
            Some("https://portal.example.com")
        );
    }

    #[test]
    fn normalize_browser_url_for_context_strips_secrets_and_allows_schemeless_omnibox() {
        assert_eq!(
            normalize_browser_url_for_context(
                "https://alice:secret@portal.example.com/accounts/42?token=xyz#tab",
                false
            )
            .as_deref(),
            Some("https://portal.example.com")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://www.google.com/search?q=confidential",
                false
            )
            .as_deref(),
            Some("https://www.google.com/search")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://www.icloud.com/mail/message/42?token=secret",
                false
            )
            .as_deref(),
            Some("https://www.icloud.com/mail")
        );
        assert_eq!(
            normalize_browser_url_for_context("https://www.icloud.com/notes/private", false)
                .as_deref(),
            Some("https://www.icloud.com")
        );
        assert_eq!(
            normalize_browser_url_for_context("https://mail.company.com/owa/auth?s=1", false)
                .as_deref(),
            Some("https://mail.company.com/owa")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.example.com/account?token=secret",
                false
            )
            .as_deref(),
            Some("https://portal.example.com")
        );
        assert_eq!(
            normalize_browser_url_for_context("portal.example.com/dashboard?view=1", true)
                .as_deref(),
            Some("https://portal.example.com")
        );
        assert_eq!(
            normalize_browser_url_for_context("localhost:3000/chat", true).as_deref(),
            Some("https://localhost")
        );
        assert_eq!(
            normalize_browser_url_for_context("chrome://settings/privacy", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("edge://newtab", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("about:blank", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("file:///C:/Users/example/notes.html", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("javascript:alert(1)", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("customer portal search", true),
            None
        );
        assert_eq!(
            normalize_browser_url_for_context("https://example.com./", false).as_deref(),
            Some("https://example.com")
        );
        assert_eq!(
            normalize_browser_url_for_context("https://bücher.de./shop", false).as_deref(),
            Some("https://xn--bcher-kva.de")
        );
        assert_eq!(
            normalize_browser_url_for_context("example.com./dashboard", true).as_deref(),
            Some("https://example.com")
        );
        assert_eq!(
            normalize_browser_url_for_context("bücher.de./shop", true).as_deref(),
            Some("https://xn--bcher-kva.de")
        );
        assert_eq!(
            normalize_browser_url_for_context("localhost.:3000/chat", true).as_deref(),
            Some("https://localhost")
        );
        assert_eq!(normalize_browser_url_for_context("https://example.com../", false), None);
        assert_eq!(normalize_browser_url_for_context("example.com../dashboard", true), None);
        assert_eq!(normalize_browser_url_for_context("https://.example.com/", false), None);
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.corp.example/owa/mail/inbox?id=42&secret=xyz",
                false
            )
            .as_deref(),
            Some("https://portal.corp.example/owa")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.corp.example/roundcube/?_task=mail",
                false
            )
            .as_deref(),
            Some("https://portal.corp.example/roundcube")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.corp.example/webmail/inbox",
                false
            )
            .as_deref(),
            Some("https://portal.corp.example/webmail")
        );
        assert_eq!(
            normalize_browser_url_for_context("portal.corp.example/owa/inbox", true).as_deref(),
            Some("https://portal.corp.example/owa")
        );
        assert_eq!(
            normalize_browser_url_for_context("https://portal.corp.example/owasp/top10", false)
                .as_deref(),
            Some("https://portal.corp.example")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.corp.example/webmail-docs/setup",
                false
            )
            .as_deref(),
            Some("https://portal.corp.example")
        );
        assert_eq!(
            normalize_browser_url_for_context(
                "https://portal.corp.example/roundcube-theme",
                false
            )
            .as_deref(),
            Some("https://portal.corp.example")
        );
    }

    #[test]
    fn browser_address_bar_detection_and_portal_verbatim_rule_resolution() {
        assert!(is_browser_address_bar_control("addressEditBox", "", ""));
        assert!(is_browser_address_bar_control("urlbar-input", "", ""));
        assert!(is_browser_address_bar_control("", "OmniboxViewViews", ""));
        assert!(is_browser_address_bar_control("", "Edit", "Ctrl+L"));
        assert!(is_browser_address_bar_control("", "Edit", "Alt+D"));
        assert!(!is_browser_address_bar_control("composer-input", "RichEditD2DPT", ""));

        let portal_rule = crate::text_processing::writing_style::WritingStyleRule {
            id: "app-portal".to_string(),
            scope: crate::text_processing::writing_style::WritingStyleScope::App,
            app_match: Some("portal.example.com".to_string()),
            label: "Customer Portal".to_string(),
            polish_level: Some("verbatim".to_string()),
            opening_case: Default::default(),
            trailing_period: Default::default(),
            auto_bullets: Default::default(),
            instruction: String::new(),
            enabled: true,
        };
        let normalized_url =
            normalize_browser_url_for_context("portal.example.com/dashboard", true);
        let ctx = ActiveWindowContext {
            hwnd: 1,
            pid: 42,
            app_name: "Google Chrome".to_string(),
            bundle_id: "win.chrome.exe".to_string(),
            exe_path: None,
            window_title: "Dashboard - Customer Portal - Google Chrome".to_string(),
            selected_text: None,
            selected_text_unsafe_for_replacement: false,
            selection_state_unreadable: false,
            surrounding_text: None,
            surrounding_text_truncated: false,
            url_hint: normalized_url,
            url_hint_verified: true,
            caret_rect: None,
            focused_control: None,
            is_excluded: false,
        };
        let rules = [portal_rule];
        let matched = crate::text_processing::writing_style::resolve_writing_style_rule(
            &rules,
            Some(&ctx),
        );
        assert_eq!(matched.and_then(|r| r.resolved_polish_level()), Some("verbatim"));
    }

    #[test]
    fn excluded_ambient_app_skips_uia_browser_url_lookup() {
        let excluded_ctx = ActiveWindowContext {
            hwnd: 99,
            pid: 123,
            app_name: "Google Chrome".to_string(),
            bundle_id: "win.chrome.exe".to_string(),
            exe_path: None,
            window_title: "".to_string(),
            selected_text: None,
            selected_text_unsafe_for_replacement: false,
            selection_state_unreadable: false,
            surrounding_text: None,
            surrounding_text_truncated: false,
            url_hint: None,
            url_hint_verified: false,
            caret_rect: None,
            focused_control: None,
            is_excluded: is_excluded_app(
                "win.chrome.exe",
                "Google Chrome",
                &["win.chrome.exe".to_string()],
            ),
        };
        assert!(excluded_ctx.is_excluded);
        let mut called_for_excluded = false;
        let sample = collect_ambient_snapshot_from_context(excluded_ctx, |_| {
            called_for_excluded = true;
            Some("https://portal.example.com".to_string())
        });
        assert!(sample.is_none());
        assert!(!called_for_excluded);

        let allowed_ctx = ActiveWindowContext {
            hwnd: 100,
            pid: 124,
            app_name: "Google Chrome".to_string(),
            bundle_id: "win.chrome.exe".to_string(),
            exe_path: None,
            window_title: "Dashboard - Google Chrome".to_string(),
            selected_text: None,
            selected_text_unsafe_for_replacement: false,
            selection_state_unreadable: false,
            surrounding_text: None,
            surrounding_text_truncated: false,
            url_hint: None,
            url_hint_verified: false,
            caret_rect: None,
            focused_control: None,
            is_excluded: false,
        };
        let mut called_for_allowed = false;
        let allowed_sample = collect_ambient_snapshot_from_context(allowed_ctx, |_| {
            called_for_allowed = true;
            Some("https://portal.example.com".to_string())
        })
        .unwrap();
        assert!(called_for_allowed);
        assert_eq!(
            allowed_sample.url.as_deref(),
            Some("https://portal.example.com")
        );
    }

    #[test]
    fn browser_chrome_bfs_fails_closed_on_uia_errors() {
        assert!(should_skip_chrome_uia_node(None));
        assert!(should_skip_chrome_uia_node(Some(UIA_DocumentControlTypeId)));
        assert!(!should_skip_chrome_uia_node(Some(UIA_EditControlTypeId)));

        assert!(should_read_chrome_edit_address_bar(Some(false)));
        assert!(!should_read_chrome_edit_address_bar(Some(true)));
        assert!(!should_read_chrome_edit_address_bar(None));
    }

    #[test]
    fn classify_uia_surrounding_text_detects_truncation_and_surrogate_boundaries() {
        let exact = vec![b'a' as u16; 2048];
        let (text_exact, trunc_exact) = classify_uia_surrounding_text(&exact, 2048);
        assert!(!trunc_exact);
        assert_eq!(text_exact.len(), 2048);

        let over = vec![b'a' as u16; 2049];
        let (text_over, trunc_over) = classify_uia_surrounding_text(&over, 2048);
        assert!(trunc_over);
        assert_eq!(text_over.len(), 2048);

        let mut straddle = vec![b'a' as u16; 2047];
        straddle.push(0xD83D); // High surrogate at index 2047
        straddle.push(0xDE00); // Low surrogate at index 2048
        let (text_straddle, trunc_straddle) = classify_uia_surrounding_text(&straddle, 2048);
        assert!(trunc_straddle);
        assert_eq!(text_straddle.len(), 2047);
        assert!(!text_straddle.contains('\u{FFFD}'));
    }

    #[test]
    fn recognizes_chromium_and_webui_browsers_for_host_isolation() {
        assert!(is_browser_process("win.chromium.exe", "Chromium"));
        assert!(is_browser_process("chromium.exe", "Chromium"));
        assert!(is_browser_process("org.chromium.chromium", "Chromium"));
        assert!(is_browser_process("win.chrome.exe", "Chrome"));
        assert!(is_browser_process("win.msedge.exe", "Microsoft Edge"));
        assert!(is_browser_process("win.duckduckgo.exe", "DuckDuckGo"));
        assert!(!is_browser_process("win.slack.exe", "Slack"));
        assert!(!is_browser_process("win.tuta.exe", "Tuta"));
    }
}
