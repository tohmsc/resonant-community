use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::ffi::OsString;
use std::mem::size_of;
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT};
use windows::Win32::Graphics::Gdi::ClientToScreen;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
    COINIT_MULTITHREADED,
};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
    PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern,
    IUIAutomationValuePattern, UIA_TextPatternId, UIA_ValuePatternId,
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
    pub surrounding_text: Option<String>,
    pub url_hint: Option<String>,
    pub caret_rect: Option<CaretAnchor>,
    pub is_excluded: bool,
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
        "winword" => "Microsoft Word".to_string(),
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

fn extract_url_hint_from_title(title: &str) -> Option<String> {
    for token in title.split_whitespace() {
        let t = token.trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | '<' | '>' | ','));
        if t.starts_with("https://") || t.starts_with("http://") {
            return Some(t.to_string());
        }
    }
    None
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

fn read_uia_focus_info(
    expected_hwnd: HWND,
    expected_pid: u32,
) -> (Option<String>, Option<String>, Option<CaretAnchor>) {
    if expected_hwnd.is_invalid()
        || expected_pid == 0
        || unsafe { GetForegroundWindow() } != expected_hwnd
    {
        return (None, None, None);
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

    let Ok(uia): windows::core::Result<IUIAutomation> =
        (unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) })
    else {
        return (None, None, None);
    };

    let Ok(elem) = (unsafe { uia.GetFocusedElement() }) else {
        return (None, None, None);
    };

    // Require both matching PID and a provable HWND/ancestor chain owned by `expected_hwnd`.
    let ok_pid = unsafe { elem.CurrentProcessId() }
        .ok()
        .is_some_and(|p| p > 0 && p as u32 == expected_pid);
    if !ok_pid || !uia_element_belongs_to_hwnd(&uia, &elem, expected_hwnd) {
        return (None, None, None);
    }

    let caret_rect = unsafe { elem.CurrentBoundingRectangle() }.ok().and_then(|r: RECT| {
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

    let mut selected_text: Option<String> = None;
    let mut surrounding_text: Option<String> = None;

    if let Ok(unk) = unsafe { elem.GetCurrentPattern(UIA_TextPatternId) } {
        if let Ok(text_pat) = unk.cast::<IUIAutomationTextPattern>() {
            if let Ok(ranges) = unsafe { text_pat.GetSelection() } {
                if unsafe { ranges.Length() }.unwrap_or(0) > 0 {
                    if let Ok(first) = unsafe { ranges.GetElement(0) } {
                        if let Ok(bstr) = unsafe { first.GetText(4096) } {
                            let s = String::from_utf16_lossy(&bstr);
                            if !s.trim().is_empty() {
                                selected_text = Some(s);
                            }
                        }
                    }
                }
            }
            if let Ok(doc) = unsafe { text_pat.DocumentRange() } {
                if let Ok(bstr) = unsafe { doc.GetText(2048) } {
                    let s = String::from_utf16_lossy(&bstr);
                    if !s.trim().is_empty() {
                        surrounding_text = Some(s);
                    }
                }
            }
        }
    }

    if surrounding_text.is_none() {
        if let Ok(unk) = unsafe { elem.GetCurrentPattern(UIA_ValuePatternId) } {
            if let Ok(val_pat) = unk.cast::<IUIAutomationValuePattern>() {
                if let Ok(bstr) = unsafe { val_pat.CurrentValue() } {
                    let s = String::from_utf16_lossy(&bstr);
                    if !s.trim().is_empty() {
                        surrounding_text = Some(s.chars().take(2048).collect());
                    }
                }
            }
        }
    }

    if surrounding_text.is_none() {
        if let Ok(name) = unsafe { elem.CurrentName() } {
            let s = String::from_utf16_lossy(&name);
            if !s.trim().is_empty() && s.len() <= 512 {
                surrounding_text = Some(s);
            }
        }
    }

    if unsafe { GetForegroundWindow() } != expected_hwnd {
        return (None, None, None);
    }

    (selected_text, surrounding_text, caret_rect)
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

    let (selected_text, surrounding_text, caret_rect) = if !excluded && include_uia_text {
        read_uia_focus_info(hwnd, pid)
    } else {
        (None, None, None)
    };

    let url_hint = if !excluded {
        extract_url_hint_from_title(&window_title)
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
        surrounding_text,
        url_hint,
        caret_rect,
        is_excluded: excluded,
    }
}

pub fn collect_ambient_snapshot(excluded_ids: &[String]) -> Option<AmbientSnapshotSample> {
    let ctx = capture_active_window_context(excluded_ids, false);
    if ctx.is_excluded || (ctx.window_title.is_empty() && ctx.pid == 0) {
        return None;
    }
    Some(AmbientSnapshotSample {
        captured_at: chrono::Utc::now().to_rfc3339(),
        app_name: ctx.app_name,
        bundle_id: ctx.bundle_id,
        window_title: ctx.window_title,
        url: ctx.url_hint,
        text_snippet: None,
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
    pub fn start<F>(interval_secs: u64, on_sample: F) -> Self
    where
        F: Fn(AmbientSnapshotSample) + Send + Sync + 'static,
    {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_clone = stop.clone();
        std::thread::Builder::new()
            .name("resonant-ambient-collector".to_string())
            .spawn(move || {
                while !stop_clone.load(std::sync::atomic::Ordering::SeqCst) {
                    if let Some(sample) = collect_ambient_snapshot(&[]) {
                        on_sample(sample);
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
}
