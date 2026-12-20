use anyhow::Context;
use image::RgbaImage;
use std::collections::HashMap;
use std::ffi::{c_void, OsStr};
use std::mem::size_of;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use windows::core::{BOOL, PCWSTR};
use windows::Win32::Foundation::{HMODULE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{
    DwmExtendFrameIntoClientArea, DwmGetWindowAttribute, DwmSetWindowAttribute,
    DWMWA_EXTENDED_FRAME_BOUNDS, DWMSBT_MAINWINDOW, DWMSBT_NONE,
    DWMSBT_TRANSIENTWINDOW, DWMWA_SYSTEMBACKDROP_TYPE, DWMWA_USE_IMMERSIVE_DARK_MODE,
    DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_DONOTROUND, DWMWCP_ROUND, DWMWCP_ROUNDSMALL,
};
use windows::Win32::Graphics::Gdi::{
    BitBlt, CAPTUREBLT, SRCCOPY, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject,
    DISPLAY_DEVICEW, EnumDisplayDevicesW, EnumDisplayMonitors, GetDC, GetMonitorInfoW, HDC,
    MonitorFromPoint, MonitorFromWindow, ReleaseDC, ScreenToClient, SelectObject, BITMAPINFO,
    BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBITMAP, HMONITOR, MONITORINFO, MONITORINFOEXW,
    MONITOR_DEFAULTTONEAREST, MONITOR_DEFAULTTONULL, MONITOR_DEFAULTTOPRIMARY,
};
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows::Win32::UI::Controls::MARGINS;
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, GetDpiForWindow, GetSystemMetricsForDpi, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::Input::KeyboardAndMouse::{TrackMouseEvent, TME_LEAVE, TME_NONCLIENT, TRACKMOUSEEVENT};
use windows::Win32::UI::Shell::{
    DefSubclassProc, RemoveWindowSubclass, SHAppBarMessage, SHQueryUserNotificationState,
    SetWindowSubclass, ABE_BOTTOM, ABE_LEFT, ABE_RIGHT, ABE_TOP, ABM_GETAUTOHIDEBAREX,
    ABM_GETSTATE, ABS_AUTOHIDE, APPBARDATA, QUNS_RUNNING_D3D_FULL_SCREEN,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EnableMenuItem, EnumChildWindows, GetClassNameW, GetClientRect, GetCursorPos,
    GetForegroundWindow, GetSystemMenu, GetWindowLongPtrW, GetWindowRect, IsIconic,
    IsWindowVisible, IsZoomed, MessageBoxW, PostMessageW, SetForegroundWindow,
    SetWindowDisplayAffinity, SetWindowLongPtrW, SetWindowPos, ShowWindow, TrackPopupMenu,
    EVENT_SYSTEM_FOREGROUND, GWL_EXSTYLE, GWL_STYLE, HTBOTTOM, HTBOTTOMLEFT, HTBOTTOMRIGHT,
    HTLEFT, HTMAXBUTTON, HTRIGHT, HTTOP, HTTOPLEFT, HTTOPRIGHT, HTTRANSPARENT, HWND_TOPMOST,
    MB_ICONERROR, MB_OK, MF_BYCOMMAND, MF_ENABLED, MF_GRAYED, NCCALCSIZE_PARAMS,
    PW_RENDERFULLCONTENT, SC_CLOSE, SC_KEYMENU, SC_MAXIMIZE, SC_MINIMIZE, SC_MOVE, SC_RESTORE,
    SC_SIZE, SM_CXPADDEDBORDER, SM_CXSIZEFRAME, SM_CYSIZEFRAME, SWP_FRAMECHANGED, SWP_NOACTIVATE,
    SWP_NOMOVE, SWP_NOOWNERZORDER, SWP_NOSIZE, SWP_NOZORDER, SW_MAXIMIZE, SW_RESTORE, SW_SHOW,
    SW_SHOWNOACTIVATE, TPM_LEFTALIGN, TPM_RETURNCMD, TPM_TOPALIGN, WDA_EXCLUDEFROMCAPTURE,
    WDA_NONE, WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WM_ENDSESSION, WM_LBUTTONUP,
    WM_NCCALCSIZE, WM_NCDESTROY, WM_NCHITTEST, WM_NCLBUTTONDOWN, WM_NCLBUTTONUP, WM_NCMOUSELEAVE,
    WM_NCMOUSEMOVE, WM_POWERBROADCAST, WM_QUERYENDSESSION, WM_SETTINGCHANGE, WM_SYSCOMMAND,
    WM_WTSSESSION_CHANGE,
    WS_CAPTION, WS_EX_LAYERED,
    WS_EX_TRANSPARENT, WS_MAXIMIZEBOX, WS_MINIMIZEBOX, WS_SYSMENU, WS_THICKFRAME,
};
use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
use winreg::RegKey;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowCornerStyle {
    Round,
    RoundSmall,
    DoNotRound,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowBackdropStyle {
    None,
    Mica,
    Acrylic,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MonitorWorkArea {
    pub monitor_x_phys: i32,
    pub monitor_y_phys: i32,
    pub monitor_w_phys: i32,
    pub monitor_h_phys: i32,
    pub work_x_phys: i32,
    pub work_y_phys: i32,
    pub work_w_phys: i32,
    pub work_h_phys: i32,
    pub work_x: f64,
    pub work_y: f64,
    pub work_w: f64,
    pub work_h: f64,
    pub full_x: f64,
    pub full_y: f64,
    pub full_w: f64,
    pub full_h: f64,
    pub scale: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MonitorDragBounds {
    pub display_id: i64,
    pub full_x: i32,
    pub full_y: i32,
    pub full_w: i32,
    pub full_h: i32,
    pub work_x: i32,
    pub work_y: i32,
    pub work_w: i32,
    pub work_h: i32,
    pub scale: f64,
}

/// Returns the Windows NT build number from `CurrentBuildNumber` (cached per process).
pub fn windows_build_number() -> u32 {
    static BUILD: OnceLock<u32> = OnceLock::new();
    *BUILD.get_or_init(|| {
        let hklm = RegKey::predef(HKEY_LOCAL_MACHINE);
        let Ok(key) = hklm.open_subkey(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion") else {
            return 0;
        };
        let s: String = key.get_value("CurrentBuildNumber").unwrap_or_default();
        s.trim().parse::<u32>().unwrap_or(0)
    })
}

/// Returns `true` on Windows 11 (build >= 22000).
pub fn is_windows_11() -> bool {
    windows_build_number() >= 22000
}

/// Returns `true` on Windows 11 22H2+ (build >= 22621) supporting `DWMWA_SYSTEMBACKDROP_TYPE`.
pub fn supports_system_backdrop() -> bool {
    windows_build_number() >= 22621
}

pub(crate) fn format_windows_os_version(
    build: u32,
    display_version: Option<&str>,
    ubr: Option<u32>,
    product_name: Option<&str>,
) -> String {
    if build == 0 {
        return "Windows".to_string();
    }
    let is_server = product_name.is_some_and(|p| p.trim_start().starts_with("Windows Server"));
    let os_label = if build >= 10240 && is_server {
        // Server 2022/2025 share client build numbers (20348, 26100), so check this first.
        "Windows Server"
    } else if build >= 22000 {
        "Windows 11"
    } else if build >= 10240 {
        "Windows 10"
    } else {
        "Windows"
    };
    let display = display_version
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let build_part = match ubr {
        Some(rev) => format!("Build {build}.{rev}"),
        None => format!("Build {build}"),
    };
    match display {
        Some(dv) => format!("{os_label} {dv} ({build_part})"),
        None => format!("{os_label} ({build_part})"),
    }
}

/// Returns a sanitized human-readable Windows OS version string (cached per process),
/// normalizing Windows 11's `ProductName` registry quirk (`build >= 22000`).
pub fn windows_os_version_string() -> String {
    static OS_VERSION: OnceLock<String> = OnceLock::new();
    OS_VERSION
        .get_or_init(|| {
            let build = windows_build_number();
            let hklm = RegKey::predef(HKEY_LOCAL_MACHINE);
            let Ok(key) = hklm.open_subkey(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion") else {
                return format_windows_os_version(build, None, None, None);
            };
            let display_version: Option<String> = key
                .get_value::<String, _>("DisplayVersion")
                .ok()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    key.get_value::<String, _>("ReleaseId")
                        .ok()
                        .filter(|s| !s.trim().is_empty())
                });
            let ubr: Option<u32> = key.get_value::<u32, _>("UBR").ok();
            let product_name: Option<String> = key.get_value::<String, _>("ProductName").ok();
            format_windows_os_version(
                build,
                display_version.as_deref(),
                ubr,
                product_name.as_deref(),
            )
        })
        .clone()
}

/// Returns WebView2 initial/dynamic background RGBA matching WebUI's exact dark/light `--bg`.
pub fn theme_background_rgba(dark_mode: bool) -> (u8, u8, u8, u8) {
    if dark_mode {
        // Exact sRGB conversion of `oklch(0.215 0.013 256)`.
        (22, 26, 31, 255)
    } else {
        (255, 255, 255, 255)
    }
}

/// Applies DWM dark mode, Windows 11 rounded corners, and optional Mica/Acrylic backdrop
/// with clean solid fallback on Windows 10. Returns `true` if a system backdrop was applied.
pub fn apply_window_chrome(
    hwnd_raw: isize,
    dark_mode: bool,
    corners: WindowCornerStyle,
    backdrop: WindowBackdropStyle,
) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let dark: i32 = if dark_mode { 1 } else { 0 };
    unsafe {
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            (&dark as *const i32).cast::<c_void>(),
            size_of::<i32>() as u32,
        );

        if is_windows_11() {
            let corner_val: i32 = match corners {
                WindowCornerStyle::Round => DWMWCP_ROUND.0,
                WindowCornerStyle::RoundSmall => DWMWCP_ROUNDSMALL.0,
                WindowCornerStyle::DoNotRound => DWMWCP_DONOTROUND.0,
            };
            let _ = DwmSetWindowAttribute(
                hwnd,
                DWMWA_WINDOW_CORNER_PREFERENCE,
                (&corner_val as *const i32).cast::<c_void>(),
                size_of::<i32>() as u32,
            );
        }

        if supports_system_backdrop() && backdrop != WindowBackdropStyle::None {
            let margins = MARGINS {
                cxLeftWidth: -1,
                cxRightWidth: -1,
                cyTopHeight: -1,
                cyBottomHeight: -1,
            };
            let _ = DwmExtendFrameIntoClientArea(hwnd, &margins);
            let sb_type: i32 = match backdrop {
                WindowBackdropStyle::Mica => DWMSBT_MAINWINDOW.0,
                WindowBackdropStyle::Acrylic => DWMSBT_TRANSIENTWINDOW.0,
                WindowBackdropStyle::None => DWMSBT_NONE.0,
            };
            let ok = DwmSetWindowAttribute(
                hwnd,
                DWMWA_SYSTEMBACKDROP_TYPE,
                (&sb_type as *const i32).cast::<c_void>(),
                size_of::<i32>() as u32,
            )
            .is_ok();
            return ok;
        } else if supports_system_backdrop() {
            let none = DWMSBT_NONE.0;
            let _ = DwmSetWindowAttribute(
                hwnd,
                DWMWA_SYSTEMBACKDROP_TYPE,
                (&none as *const i32).cast::<c_void>(),
                size_of::<i32>() as u32,
            );
            if corners == WindowCornerStyle::DoNotRound {
                let zero_margins = MARGINS {
                    cxLeftWidth: 0,
                    cxRightWidth: 0,
                    cyTopHeight: 0,
                    cyBottomHeight: 0,
                };
                let _ = DwmExtendFrameIntoClientArea(hwnd, &zero_margins);
            }
        }

        if corners != WindowCornerStyle::DoNotRound {
            // Preserve subtle DWM shadow on frameless non-transparent windows.
            let shadow_margins = MARGINS {
                cxLeftWidth: 0,
                cxRightWidth: 0,
                cyTopHeight: 1,
                cyBottomHeight: 0,
            };
            let _ = DwmExtendFrameIntoClientArea(hwnd, &shadow_margins);
        }
    }
    false
}

/// Applies Windows 11 DWM rounded corners and dark/light caption hint.
pub fn apply_rounded_corners_and_theme(hwnd_raw: isize, dark_mode: bool) {
    let _ = apply_window_chrome(
        hwnd_raw,
        dark_mode,
        WindowCornerStyle::Round,
        WindowBackdropStyle::None,
    );
}

/// Requests Windows dark/light titlebar attribute when theme changes dynamically.
pub fn set_window_dark_attribute(hwnd_raw: isize, dark_mode: bool) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let dark: i32 = if dark_mode { 1 } else { 0 };
    unsafe {
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            (&dark as *const i32).cast::<c_void>(),
            size_of::<i32>() as u32,
        );
    }
}

/// Excludes or includes a window (such as overlays and Companion) from screen capture/sharing.
pub fn set_exclude_from_capture(hwnd_raw: isize, exclude: bool) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let affinity = if exclude {
        WDA_EXCLUDEFROMCAPTURE
    } else {
        WDA_NONE
    };
    unsafe { SetWindowDisplayAffinity(hwnd, affinity).is_ok() }
}

/// Toggles Win32 `WS_EX_TRANSPARENT` + `WS_EX_LAYERED` so non-interactive overlays pass mouse
/// clicks cleanly through to underlying applications.
pub fn set_window_click_through(hwnd_raw: isize, click_through: bool) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        let ex_style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        let layered = WS_EX_LAYERED.0 as isize;
        let transparent = WS_EX_TRANSPARENT.0 as isize;
        let next_style = if click_through {
            ex_style | layered | transparent
        } else {
            ex_style & !(layered | transparent)
        };
        if next_style != ex_style {
            SetWindowLongPtrW(hwnd, GWL_EXSTYLE, next_style);
            let _ = SetWindowPos(
                hwnd,
                None,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            );
        }
    }
    true
}

/// Ensures an overlay window stays topmost without stealing keyboard focus, moving, or resizing.
pub fn set_topmost_noactivate(hwnd_raw: isize) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        let _ = SetWindowPos(
            hwnd,
            Some(HWND_TOPMOST),
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
        );
    }
}

/// Returns the current Win32 foreground `HWND` as `isize` (`0` if none).
pub fn current_foreground_hwnd() -> isize {
    unsafe { GetForegroundWindow().0 as isize }
}

/// Returns true while Windows reports an exclusive Direct3D full-screen game/application
/// (`QUNS_RUNNING_D3D_FULL_SCREEN`), so overlays do not fight full-screen exclusive swaps.
pub fn is_exclusive_fullscreen_game_active() -> bool {
    unsafe { SHQueryUserNotificationState().is_ok_and(|s| s == QUNS_RUNNING_D3D_FULL_SCREEN) }
}

/// Pure policy deciding whether an always-on-top overlay should re-assert `HWND_TOPMOST`
/// on a foreground window transition without polling or fighting exclusive fullscreen games.
pub fn should_reassert_overlay_topmost(
    overlay_hwnd: isize,
    overlay_visible: bool,
    foreground_hwnd: isize,
    last_reasserted_fg: Option<isize>,
    own_overlay_hwnds: &[isize],
    exclusive_fullscreen: bool,
) -> bool {
    overlay_hwnd != 0
        && overlay_visible
        && foreground_hwnd != 0
        && !exclusive_fullscreen
        && last_reasserted_fg != Some(foreground_hwnd)
        && !own_overlay_hwnds.contains(&foreground_hwnd)
}

/// Tracks foreground-triggered topmost reassertion while deferring fullscreen recovery so an app
/// that enters and exits exclusive fullscreen with the same HWND still reasserts once afterward.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TopmostReassertTracker {
    last_reasserted_fg: Option<isize>,
    deferred_fullscreen_fg: Option<isize>,
}

impl TopmostReassertTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset(&mut self) {
        self.last_reasserted_fg = None;
        self.deferred_fullscreen_fg = None;
    }

    pub fn needs_immediate_check(&self, fg_hwnd: isize) -> bool {
        fg_hwnd != 0
            && self.last_reasserted_fg != Some(fg_hwnd)
            && self.deferred_fullscreen_fg != Some(fg_hwnd)
    }

    pub fn evaluate(
        &mut self,
        fg_hwnd: isize,
        any_overlay_visible: bool,
        own_overlay_hwnds: &[isize],
        exclusive_fullscreen: bool,
    ) -> bool {
        if fg_hwnd == 0 || !any_overlay_visible || own_overlay_hwnds.contains(&fg_hwnd) {
            return false;
        }
        if exclusive_fullscreen {
            self.deferred_fullscreen_fg = Some(fg_hwnd);
            return false;
        }
        let should_reassert = self.deferred_fullscreen_fg == Some(fg_hwnd)
            || self.last_reasserted_fg != Some(fg_hwnd);
        self.deferred_fullscreen_fg = None;
        if should_reassert {
            self.last_reasserted_fg = Some(fg_hwnd);
        }
        should_reassert
    }
}

static FOREGROUND_WINEVENT_CB: OnceLock<Mutex<Option<Arc<dyn Fn(isize) + Send + Sync>>>> =
    OnceLock::new();

unsafe extern "system" fn foreground_win_event_proc(
    _hook: HWINEVENTHOOK,
    event: u32,
    hwnd: HWND,
    id_object: i32,
    _id_child: i32,
    _thread_id: u32,
    _time_ms: u32,
) {
    if event != EVENT_SYSTEM_FOREGROUND || id_object != 0 {
        return;
    }
    let hwnd_raw = hwnd.0 as isize;
    if hwnd_raw == 0 {
        return;
    }
    let cb = FOREGROUND_WINEVENT_CB
        .get()
        .and_then(|cell| cell.try_lock().ok())
        .and_then(|guard| guard.as_ref().map(Arc::clone));
    if let Some(cb) = cb {
        cb(hwnd_raw);
    }
}

/// RAII guard for an out-of-context `EVENT_SYSTEM_FOREGROUND` WinEvent hook.
pub struct ForegroundWinEventGuard {
    hook: HWINEVENTHOOK,
}

impl ForegroundWinEventGuard {
    /// Installs `EVENT_SYSTEM_FOREGROUND` on the current GUI thread's message loop.
    pub fn install<F>(on_foreground: F) -> Option<Self>
    where
        F: Fn(isize) + Send + Sync + 'static,
    {
        let cell = FOREGROUND_WINEVENT_CB.get_or_init(|| Mutex::new(None));
        if let Ok(mut g) = cell.lock() {
            *g = Some(Arc::new(on_foreground));
        }
        let hook = unsafe {
            SetWinEventHook(
                EVENT_SYSTEM_FOREGROUND,
                EVENT_SYSTEM_FOREGROUND,
                None,
                Some(foreground_win_event_proc),
                0,
                0,
                WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS,
            )
        };
        if hook.is_invalid() {
            if let Ok(mut g) = cell.lock() {
                *g = None;
            }
            return None;
        }
        Some(Self { hook })
    }
}

impl Drop for ForegroundWinEventGuard {
    fn drop(&mut self) {
        if !self.hook.is_invalid() {
            unsafe {
                let _ = UnhookWinEvent(self.hook);
            }
        }
        if let Some(cell) = FOREGROUND_WINEVENT_CB.get() {
            if let Ok(mut g) = cell.lock() {
                *g = None;
            }
        }
    }
}

/// Restores if minimized and brings a window to the foreground.
pub fn restore_or_focus_hwnd(hwnd_raw: isize) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        if IsIconic(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        } else {
            let _ = ShowWindow(hwnd, SW_SHOW);
        }
        let _ = SetForegroundWindow(hwnd);
    }
}

/// Shows a window without activating or stealing keyboard focus from the user's current app.
pub fn show_hwnd_noactivate(hwnd_raw: isize) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        if !IsWindowVisible(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        }
    }
}

// ---------------------------------------------------------------------------
// Work-area-aware multi-monitor + PerMonitorV2 DPI resolution
// ---------------------------------------------------------------------------

fn monitor_work_area_from_hmonitor(hmon: HMONITOR) -> Option<MonitorWorkArea> {
    if hmon.0.is_null() {
        return None;
    }
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    if !unsafe { GetMonitorInfoW(hmon, &mut info) }.as_bool() {
        return None;
    }
    let mut dpi_x: u32 = 96;
    let mut dpi_y: u32 = 96;
    let _ = unsafe { GetDpiForMonitor(hmon, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y) };
    let scale = (dpi_x as f64 / 96.0).max(1.0);

    let mr = info.rcMonitor;
    let wr = info.rcWork;
    Some(MonitorWorkArea {
        monitor_x_phys: mr.left,
        monitor_y_phys: mr.top,
        monitor_w_phys: (mr.right - mr.left).max(1),
        monitor_h_phys: (mr.bottom - mr.top).max(1),
        work_x_phys: wr.left,
        work_y_phys: wr.top,
        work_w_phys: (wr.right - wr.left).max(1),
        work_h_phys: (wr.bottom - wr.top).max(1),
        work_x: wr.left as f64 / scale,
        work_y: wr.top as f64 / scale,
        work_w: (wr.right - wr.left).max(1) as f64 / scale,
        work_h: (wr.bottom - wr.top).max(1) as f64 / scale,
        full_x: mr.left as f64 / scale,
        full_y: mr.top as f64 / scale,
        full_w: (mr.right - mr.left).max(1) as f64 / scale,
        full_h: (mr.bottom - mr.top).max(1) as f64 / scale,
        scale,
    })
}

/// Returns the active HMONITOR from the foreground window (excluding `ignore_hwnd`),
/// falling back to cursor monitor, then primary display.
fn active_hmonitor(ignore_hwnd: isize) -> HMONITOR {
    unsafe {
        let fg = GetForegroundWindow();
        if !fg.0.is_null() && (fg.0 as isize) != ignore_hwnd && IsWindowVisible(fg).as_bool() {
            let hmon = MonitorFromWindow(fg, MONITOR_DEFAULTTONULL);
            if !hmon.0.is_null() {
                return hmon;
            }
        }
        let mut pt = POINT::default();
        if GetCursorPos(&mut pt).is_ok() {
            let hmon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
            if !hmon.0.is_null() {
                return hmon;
            }
        }
        MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY)
    }
}

/// Returns the monitor work area (`rcWork`, respecting taskbar position/auto-hide and DPI) for `hwnd`.
pub fn monitor_work_area_for_hwnd(hwnd_raw: isize) -> Option<MonitorWorkArea> {
    if hwnd_raw == 0 {
        return None;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let hmon = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
    monitor_work_area_from_hmonitor(hmon)
}

/// Resolves the active user monitor work area from the foreground window (skipping `ignore_hwnd`),
/// falling back to cursor monitor, then primary display.
pub fn monitor_work_area_for_active_context(ignore_hwnd: isize) -> Option<MonitorWorkArea> {
    monitor_work_area_from_hmonitor(active_hmonitor(ignore_hwnd))
}

const MONITORINFOF_PRIMARY_FLAG: u32 = 1;

fn decode_wide_z(buf: &[u16]) -> String {
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..len])
}

pub fn stable_display_id(device_name: &str) -> i64 {
    let mut hash: u32 = 0x811c_9dc5;
    for b in device_name.trim().to_ascii_uppercase().as_bytes() {
        hash ^= u32::from(*b);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    if hash == 0 {
        1
    } else {
        i64::from(hash)
    }
}

pub fn normalize_display_names(
    raw: Vec<(i64, String, bool)>,
) -> Vec<crate::settings::DisplayOption> {
    let base_names: Vec<String> = raw
        .iter()
        .enumerate()
        .map(|(idx, (_, name, _))| {
            let trimmed = name.trim();
            if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("Generic PnP Monitor") {
                format!("Display {}", idx + 1)
            } else {
                trimmed.to_string()
            }
        })
        .collect();

    let mut total_counts: HashMap<String, usize> = HashMap::new();
    for base in &base_names {
        *total_counts.entry(base.to_ascii_lowercase()).or_insert(0) += 1;
    }

    let mut seen_counts: HashMap<String, usize> = HashMap::new();
    raw.into_iter()
        .zip(base_names)
        .map(|((id, _, is_primary), base)| {
            let key = base.to_ascii_lowercase();
            let final_name = if total_counts.get(&key).copied().unwrap_or(0) > 1 {
                let next = seen_counts.get(&key).copied().unwrap_or(0) + 1;
                seen_counts.insert(key, next);
                format!("{base} ({next})")
            } else {
                base
            };
            crate::settings::DisplayOption {
                id,
                name: final_name,
                is_primary,
            }
        })
        .collect()
}

fn enumerate_monitors_raw() -> Vec<(HMONITOR, i64, String, bool)> {
    unsafe extern "system" fn enum_monitors_proc(
        hmon: HMONITOR,
        _hdc: HDC,
        _rect: *mut RECT,
        lparam: LPARAM,
    ) -> BOOL {
        let out = unsafe { &mut *(lparam.0 as *mut Vec<HMONITOR>) };
        out.push(hmon);
        true.into()
    }

    let mut hmonitors: Vec<HMONITOR> = Vec::new();
    unsafe {
        let _ = EnumDisplayMonitors(
            None,
            None,
            Some(enum_monitors_proc),
            LPARAM(&mut hmonitors as *mut Vec<HMONITOR> as isize),
        );
    }

    let mut entries: Vec<(HMONITOR, i64, String, bool)> = Vec::with_capacity(hmonitors.len());
    for hmon in hmonitors {
        let mut info: MONITORINFOEXW = unsafe { std::mem::zeroed() };
        info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
        if !unsafe { GetMonitorInfoW(hmon, (&mut info as *mut MONITORINFOEXW).cast::<MONITORINFO>()) }
            .as_bool()
        {
            continue;
        }
        let device_name = decode_wide_z(&info.szDevice);
        let id = stable_display_id(&device_name);
        let is_primary = (info.monitorInfo.dwFlags & MONITORINFOF_PRIMARY_FLAG) != 0;

        let mut dd: DISPLAY_DEVICEW = unsafe { std::mem::zeroed() };
        dd.cb = size_of::<DISPLAY_DEVICEW>() as u32;
        let friendly_name = if unsafe {
            EnumDisplayDevicesW(PCWSTR(info.szDevice.as_ptr()), 0, &mut dd, 0)
        }
        .as_bool()
        {
            decode_wide_z(&dd.DeviceString)
        } else {
            String::new()
        };

        entries.push((hmon, id, friendly_name, is_primary));
    }

    entries.sort_by_key(|m| !m.3);
    entries
}

pub fn enumerate_displays() -> Vec<crate::settings::DisplayOption> {
    let raw = enumerate_monitors_raw()
        .into_iter()
        .map(|(_, id, name, is_primary)| (id, name, is_primary))
        .collect();
    normalize_display_names(raw)
}

pub fn monitor_work_area_for_display_id(display_id: i64) -> Option<MonitorWorkArea> {
    enumerate_monitors_raw()
        .into_iter()
        .find(|(_, id, _, _)| *id == display_id)
        .and_then(|(hmon, _, _, _)| monitor_work_area_from_hmonitor(hmon))
}

pub fn monitor_work_area_for_display_or_active_context(
    pinned_display_id: Option<i64>,
    ignore_hwnd: isize,
) -> Option<(MonitorWorkArea, bool)> {
    if let Some(display_id) = pinned_display_id {
        if let Some(area) = monitor_work_area_for_display_id(display_id) {
            return Some((area, true));
        }
    }
    monitor_work_area_for_active_context(ignore_hwnd).map(|area| (area, false))
}

pub fn cursor_position_phys() -> Option<(i32, i32)> {
    let mut pt = POINT::default();
    unsafe { GetCursorPos(&mut pt) }
        .ok()
        .map(|_| (pt.x, pt.y))
}

pub fn active_display_id(ignore_hwnd: isize) -> Option<i64> {
    let target = active_hmonitor(ignore_hwnd);
    if target.0.is_null() {
        return None;
    }
    enumerate_monitors_raw()
        .into_iter()
        .find(|(hmon, _, _, _)| hmon.0 == target.0)
        .map(|(_, id, _, _)| id)
}

pub fn display_id_for_hwnd(hwnd_raw: isize) -> Option<i64> {
    if hwnd_raw == 0 {
        return None;
    }
    let hmon = unsafe { MonitorFromWindow(HWND(hwnd_raw as *mut c_void), MONITOR_DEFAULTTONEAREST) };
    if hmon.0.is_null() {
        return None;
    }
    enumerate_monitors_raw()
        .into_iter()
        .find(|(m, _, _, _)| m.0 == hmon.0)
        .map(|(_, id, _, _)| id)
}

pub fn enumerate_monitor_drag_bounds() -> Vec<MonitorDragBounds> {
    enumerate_monitors_raw()
        .into_iter()
        .filter_map(|(hmon, display_id, _, _)| {
            let wa = monitor_work_area_from_hmonitor(hmon)?;
            Some(MonitorDragBounds {
                display_id,
                full_x: wa.monitor_x_phys,
                full_y: wa.monitor_y_phys,
                full_w: wa.monitor_w_phys,
                full_h: wa.monitor_h_phys,
                work_x: wa.work_x_phys,
                work_y: wa.work_y_phys,
                work_w: wa.work_w_phys,
                work_h: wa.work_h_phys,
                scale: wa.scale,
            })
        })
        .collect()
}

/// Clamps physical window `(origin_x, origin_y)` of `(width, height)` to `screen`'s work area
/// inset by `edge_inset_phys`, leaving edges bordering another monitor in `all_screens`
/// within the dragged indicator's span unclamped so drags glide across monitors.
pub fn clamped_drag_origin_phys(
    origin_x: i32,
    origin_y: i32,
    width: i32,
    height: i32,
    edge_inset_phys: i32,
    screen: &MonitorDragBounds,
    all_screens: &[MonitorDragBounds],
) -> (i32, i32) {
    let half_w = width / 2;
    let half_h = height / 2;
    let min_x = (screen.work_x + edge_inset_phys).min(screen.work_x + screen.work_w / 2 - half_w);
    let max_x = (screen.work_x + screen.work_w - edge_inset_phys - width)
        .max(screen.work_x + screen.work_w / 2 - half_w);
    let min_y = (screen.work_y + edge_inset_phys).min(screen.work_y + screen.work_h / 2 - half_h);
    let max_y = (screen.work_y + screen.work_h - edge_inset_phys - height)
        .max(screen.work_y + screen.work_h / 2 - half_h);

    let desired_right = origin_x + width;
    let desired_bottom = origin_y + height;
    let screen_right = screen.full_x + screen.full_w;
    let screen_bottom = screen.full_y + screen.full_h;
    const SEAM_TOLERANCE: i32 = 2;

    let others = all_screens.iter().filter(|other| {
        other.display_id != screen.display_id
            || (other.full_x, other.full_y, other.full_w, other.full_h)
                != (screen.full_x, screen.full_y, screen.full_w, screen.full_h)
    });

    let mut has_left = false;
    let mut has_right = false;
    let mut has_top = false;
    let mut has_bottom = false;

    for other in others {
        let other_right = other.full_x + other.full_w;
        let other_bottom = other.full_y + other.full_h;
        let overlap_y_min = other.full_y.max(screen.full_y);
        let overlap_y_max = other_bottom.min(screen_bottom);
        let vertical_seam_hit = overlap_y_max > overlap_y_min
            && desired_bottom > overlap_y_min
            && origin_y < overlap_y_max;

        if vertical_seam_hit && (other_right - screen.full_x).abs() <= SEAM_TOLERANCE {
            has_left = true;
        }
        if vertical_seam_hit && (other.full_x - screen_right).abs() <= SEAM_TOLERANCE {
            has_right = true;
        }

        let overlap_x_min = other.full_x.max(screen.full_x);
        let overlap_x_max = other_right.min(screen_right);
        let horizontal_seam_hit = overlap_x_max > overlap_x_min
            && desired_right > overlap_x_min
            && origin_x < overlap_x_max;

        if horizontal_seam_hit && (other_bottom - screen.full_y).abs() <= SEAM_TOLERANCE {
            has_top = true;
        }
        if horizontal_seam_hit && (other.full_y - screen_bottom).abs() <= SEAM_TOLERANCE {
            has_bottom = true;
        }
    }

    let mut x = origin_x;
    if !has_left {
        x = x.max(min_x);
    }
    if !has_right {
        x = x.min(max_x);
    }
    let mut y = origin_y;
    if !has_top {
        y = y.max(min_y);
    }
    if !has_bottom {
        y = y.min(max_y);
    }
    (x, y)
}

/// Resolves which monitor receives a dropped indicator rectangle using center-point containment,
/// falling back to largest overlap and then nearest center.
pub fn resolve_drop_monitor_phys(
    origin_x: i32,
    origin_y: i32,
    width: i32,
    height: i32,
    screens: &[MonitorDragBounds],
) -> Option<&MonitorDragBounds> {
    let cx = origin_x + width / 2;
    let cy = origin_y + height / 2;
    if let Some(hit) = screens.iter().find(|s| {
        cx >= s.full_x && cx < s.full_x + s.full_w && cy >= s.full_y && cy < s.full_y + s.full_h
    }) {
        return Some(hit);
    }
    let right = origin_x + width;
    let bottom = origin_y + height;
    let best_overlap = screens
        .iter()
        .map(|s| {
            let ox = (right.min(s.full_x + s.full_w) - origin_x.max(s.full_x)).max(0) as i64;
            let oy = (bottom.min(s.full_y + s.full_h) - origin_y.max(s.full_y)).max(0) as i64;
            (ox * oy, s)
        })
        .filter(|(area, _)| *area > 0)
        .max_by_key(|(area, _)| *area)
        .map(|(_, s)| s);
    if best_overlap.is_some() {
        return best_overlap;
    }
    screens.iter().min_by_key(|s| {
        let sx = (s.full_x + s.full_w / 2) as i64 - cx as i64;
        let sy = (s.full_y + s.full_h / 2) as i64 - cy as i64;
        sx * sx + sy * sy
    })
}

/// Mirrors Mac's cross-screen re-pinning rule: if pinned to a connected display and dropped on a
/// different display, returns `Some(dropped_display_id)`. Leaves "Follow active screen" (`None`)
/// or unavailable pins untouched.
pub fn repin_decision_on_drag_drop(
    current_pinned: Option<i64>,
    dropped_display_id: i64,
    connected_display_ids: &[i64],
) -> Option<i64> {
    let pinned = current_pinned?;
    if pinned != dropped_display_id && connected_display_ids.contains(&pinned) {
        Some(dropped_display_id)
    } else {
        None
    }
}

// ---------------------------------------------------------------------------
// Frameless Win32 subclassing: resize borders, HTMAXBUTTON, Alt+Space, theme
// ---------------------------------------------------------------------------

type HoverCb = Arc<dyn Fn(bool) + Send + Sync>;
type ThemeCb = Arc<dyn Fn(bool) + Send + Sync>;
type SessionEndCb = Arc<dyn Fn() + Send + Sync>;
pub type SessionPowerCb =
    Arc<dyn Fn(crate::win32::session_power::SessionPowerEvent) + Send + Sync>;
pub type SessionPowerDestroyCb = Arc<dyn Fn(isize) + Send + Sync>;

struct FramelessChromeState {
    resizable: bool,
    max_btn_rect_dip: Option<(f64, f64, f64, f64)>,
    pressing_max: bool,
    max_hovered: bool,
    on_max_hover: Option<HoverCb>,
    on_theme_changed: Option<ThemeCb>,
    on_session_end: Option<SessionEndCb>,
    session_power_cb: Option<SessionPowerCb>,
    on_session_power_destroy: Option<SessionPowerDestroyCb>,
    wts_registered: bool,
}

static CHROME_STATES: OnceLock<Mutex<HashMap<isize, Arc<Mutex<FramelessChromeState>>>>> =
    OnceLock::new();

fn chrome_map() -> &'static Mutex<HashMap<isize, Arc<Mutex<FramelessChromeState>>>> {
    CHROME_STATES.get_or_init(|| Mutex::new(HashMap::new()))
}

const SUBCLASS_ID_MAIN: usize = 0x5245_5301;
const SUBCLASS_ID_CHILD: usize = 0x5245_5302;

#[inline]
fn signed_x_lparam(lp: LPARAM) -> i32 {
    ((lp.0 as u32) & 0xFFFF) as i16 as i32
}

#[inline]
fn signed_y_lparam(lp: LPARAM) -> i32 {
    (((lp.0 as u32) >> 16) & 0xFFFF) as i16 as i32
}

/// Pure, unit-testable frameless window non-client hit-test helper.
pub fn hit_test_frameless_rect(
    client_x: i32,
    client_y: i32,
    client_w: i32,
    client_h: i32,
    border_px: i32,
    is_maximized: bool,
    resizable: bool,
    max_btn_rect: Option<(i32, i32, i32, i32)>,
) -> Option<isize> {
    if client_w <= 0 || client_h <= 0 {
        return None;
    }
    if resizable && !is_maximized && border_px > 0 {
        let b = border_px;
        // Over caption controls, keep top resize hit sliver tighter so Close/Max stay easy to hit.
        let top_b = max_btn_rect
            .map(|(l, t, r, _)| if client_x >= l && client_x <= r + 52 && t <= b + 2 { (b / 2).max(3) } else { b })
            .unwrap_or(b);
        let left = client_x < b;
        let right = client_x >= client_w - b;
        let top = client_y < top_b;
        let bottom = client_y >= client_h - b;
        match (left, top, right, bottom) {
            (true, true, _, _) => return Some(HTTOPLEFT as isize),
            (_, true, true, _) => return Some(HTTOPRIGHT as isize),
            (true, _, _, true) => return Some(HTBOTTOMLEFT as isize),
            (_, _, true, true) => return Some(HTBOTTOMRIGHT as isize),
            (true, _, _, _) => return Some(HTLEFT as isize),
            (_, _, true, _) => return Some(HTRIGHT as isize),
            (_, true, _, _) => return Some(HTTOP as isize),
            (_, _, _, true) => return Some(HTBOTTOM as isize),
            _ => {}
        }
    }
    if let Some((l, t, r, b)) = max_btn_rect {
        if client_x >= l && client_x < r && client_y >= t && client_y < b {
            return Some(HTMAXBUTTON as isize);
        }
    }
    None
}

fn scaled_max_rect(
    hwnd: HWND,
    rect_dip: Option<(f64, f64, f64, f64)>,
) -> Option<(i32, i32, i32, i32)> {
    let (x, y, w, h) = rect_dip?;
    if w <= 0.0 || h <= 0.0 {
        return None;
    }
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    let scale = if dpi > 0 { dpi as f64 / 96.0 } else { 1.0 };
    let l = (x * scale).round() as i32;
    let t = (y * scale).round() as i32;
    let r = ((x + w) * scale).round() as i32;
    let b = ((y + h) * scale).round() as i32;
    Some((l, t, r, b))
}

fn compute_hit_test(hwnd: HWND, state: &FramelessChromeState, lparam: LPARAM) -> Option<isize> {
    let mut pt = POINT {
        x: signed_x_lparam(lparam),
        y: signed_y_lparam(lparam),
    };
    if !unsafe { ScreenToClient(hwnd, &mut pt) }.as_bool() {
        return None;
    }
    let mut rc = RECT::default();
    if unsafe { GetClientRect(hwnd, &mut rc) }.is_err() {
        return None;
    }
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    let scale = if dpi > 0 { dpi as f64 / 96.0 } else { 1.0 };
    let border_px = (6.0 * scale).round() as i32;
    let is_max = unsafe { IsZoomed(hwnd) }.as_bool();
    let max_rect = scaled_max_rect(hwnd, state.max_btn_rect_dip);
    hit_test_frameless_rect(
        pt.x,
        pt.y,
        rc.right - rc.left,
        rc.bottom - rc.top,
        border_px,
        is_max,
        state.resizable,
        max_rect,
    )
}

fn adjust_maximized_client_rect(hwnd: HWND, rect: &mut RECT) {
    unsafe {
        let dpi = GetDpiForWindow(hwnd);
        let eff_dpi = if dpi > 0 { dpi } else { 96 };
        let padded = GetSystemMetricsForDpi(SM_CXPADDEDBORDER, eff_dpi);
        let cx = GetSystemMetricsForDpi(SM_CXSIZEFRAME, eff_dpi) + padded;
        let cy = GetSystemMetricsForDpi(SM_CYSIZEFRAME, eff_dpi) + padded;
        rect.left += cx;
        rect.top += cy;
        rect.right -= cx;
        rect.bottom -= cy;

        // If the taskbar auto-hides on this monitor, reserve 1px on that edge so moving
        // the cursor to the edge still reveals the taskbar cleanly.
        let mut abd = APPBARDATA {
            cbSize: size_of::<APPBARDATA>() as u32,
            ..Default::default()
        };
        let state_flags = SHAppBarMessage(ABM_GETSTATE, &mut abd);
        if (state_flags & (ABS_AUTOHIDE as usize)) != 0 {
            let hmon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            let mut mi = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetMonitorInfoW(hmon, &mut mi).as_bool() {
                let mut edge_data = APPBARDATA {
                    cbSize: size_of::<APPBARDATA>() as u32,
                    rc: mi.rcMonitor,
                    uEdge: ABE_BOTTOM,
                    ..Default::default()
                };
                if SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &mut edge_data) != 0 {
                    rect.bottom -= 1;
                }
                edge_data.uEdge = ABE_TOP;
                if SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &mut edge_data) != 0 {
                    rect.top += 1;
                }
                edge_data.uEdge = ABE_LEFT;
                if SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &mut edge_data) != 0 {
                    rect.left += 1;
                }
                edge_data.uEdge = ABE_RIGHT;
                if SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &mut edge_data) != 0 {
                    rect.right -= 1;
                }
            }
        }
    }
}

unsafe extern "system" fn main_subclass_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    uid_subclass: usize,
    _dw_ref_data: usize,
) -> LRESULT {
    let key = hwnd.0 as isize;
    let entry = chrome_map()
        .lock()
        .ok()
        .and_then(|m| m.get(&key).cloned());

    match msg {
        WM_NCCALCSIZE => {
            let resizable = entry
                .as_ref()
                .and_then(|s| s.lock().ok().map(|g| g.resizable))
                .unwrap_or(false);
            if resizable && wparam.0 != 0 {
                let params = unsafe { &mut *(lparam.0 as *mut NCCALCSIZE_PARAMS) };
                if unsafe { IsZoomed(hwnd) }.as_bool() {
                    adjust_maximized_client_rect(hwnd, &mut params.rgrc[0]);
                }
                return LRESULT(0);
            }
        }
        WM_NCHITTEST => {
            if let Some(ref st_arc) = entry {
                if let Ok(st) = st_arc.lock() {
                    if let Some(ht) = compute_hit_test(hwnd, &st, lparam) {
                        return LRESULT(ht);
                    }
                }
            }
        }
        WM_NCMOUSEMOVE => {
            if wparam.0 as u32 == HTMAXBUTTON {
                if let Some(ref st_arc) = entry {
                    let cb = st_arc.lock().ok().and_then(|mut st| {
                        if !st.max_hovered {
                            st.max_hovered = true;
                            st.on_max_hover.clone()
                        } else {
                            None
                        }
                    });
                    if let Some(cb) = cb {
                        cb(true);
                    }
                }
                let mut tme = TRACKMOUSEEVENT {
                    cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                    dwFlags: TME_NONCLIENT | TME_LEAVE,
                    hwndTrack: hwnd,
                    dwHoverTime: 0,
                };
                unsafe {
                    let _ = TrackMouseEvent(&mut tme);
                }
            } else if let Some(ref st_arc) = entry {
                let cb = st_arc.lock().ok().and_then(|mut st| {
                    if st.max_hovered {
                        st.max_hovered = false;
                        st.on_max_hover.clone()
                    } else {
                        None
                    }
                });
                if let Some(cb) = cb {
                    cb(false);
                }
            }
        }
        WM_NCMOUSELEAVE => {
            if let Some(ref st_arc) = entry {
                let cb = st_arc.lock().ok().and_then(|mut st| {
                    st.pressing_max = false;
                    if st.max_hovered {
                        st.max_hovered = false;
                        st.on_max_hover.clone()
                    } else {
                        None
                    }
                });
                if let Some(cb) = cb {
                    cb(false);
                }
            }
        }
        WM_NCLBUTTONDOWN => {
            if wparam.0 as u32 == HTMAXBUTTON {
                if let Some(ref st_arc) = entry {
                    if let Ok(mut st) = st_arc.lock() {
                        st.pressing_max = true;
                    }
                }
                return LRESULT(0);
            }
        }
        WM_NCLBUTTONUP => {
            if wparam.0 as u32 == HTMAXBUTTON {
                let should_toggle = entry
                    .as_ref()
                    .and_then(|s| {
                        s.lock().ok().map(|mut st| {
                            let p = st.pressing_max;
                            st.pressing_max = false;
                            p
                        })
                    })
                    .unwrap_or(false);
                if should_toggle {
                    let cmd = if unsafe { IsZoomed(hwnd) }.as_bool() {
                        SW_RESTORE
                    } else {
                        SW_MAXIMIZE
                    };
                    unsafe {
                        let _ = ShowWindow(hwnd, cmd);
                    }
                    return LRESULT(0);
                }
            }
        }
        WM_LBUTTONUP => {
            if let Some(ref st_arc) = entry {
                if let Ok(mut st) = st_arc.lock() {
                    st.pressing_max = false;
                }
            }
        }
        WM_SYSCOMMAND => {
            if (wparam.0 & 0xFFF0) == SC_KEYMENU as usize && lparam.0 == (' ' as isize) {
                show_window_system_menu(key);
                return LRESULT(0);
            }
        }
        WM_SETTINGCHANGE => {
            if lparam.0 != 0 {
                if let Ok(changed_key) = unsafe { PCWSTR(lparam.0 as *const u16).to_string() } {
                    if changed_key.eq_ignore_ascii_case("ImmersiveColorSet") {
                        if let Some(ref st_arc) = entry {
                            if let Some(cb) = st_arc.lock().ok().and_then(|s| s.on_theme_changed.clone()) {
                                cb(is_windows_dark_mode());
                            }
                        }
                    }
                }
            }
        }
        WM_QUERYENDSESSION => {
            if let Some(ref st_arc) = entry {
                if let Some(cb) = st_arc.lock().ok().and_then(|s| s.on_session_end.clone()) {
                    cb();
                }
            }
            return LRESULT(1);
        }
        WM_ENDSESSION => {
            if wparam.0 != 0 {
                if let Some(ref st_arc) = entry {
                    if let Some(cb) = st_arc.lock().ok().and_then(|s| s.on_session_end.clone()) {
                        cb();
                    }
                }
                return LRESULT(0);
            }
        }
        WM_WTSSESSION_CHANGE => {
            if let Some(ev) = crate::win32::session_power::parse_wts_session_change(wparam.0) {
                if let Some(cb) = entry
                    .as_ref()
                    .and_then(|s| s.lock().ok().and_then(|st| st.session_power_cb.clone()))
                {
                    cb(ev);
                }
            }
        }
        WM_POWERBROADCAST => {
            if let Some(ev) = crate::win32::session_power::parse_power_broadcast(wparam.0) {
                if let Some(cb) = entry
                    .as_ref()
                    .and_then(|s| s.lock().ok().and_then(|st| st.session_power_cb.clone()))
                {
                    cb(ev);
                }
            }
        }
        WM_NCDESTROY => {
            let (was_wts, on_destroy) = entry
                .as_ref()
                .and_then(|s| {
                    s.lock().ok().map(|mut st| {
                        let reg = st.wts_registered;
                        st.wts_registered = false;
                        (reg, st.on_session_power_destroy.take())
                    })
                })
                .unwrap_or((false, None));
            if was_wts {
                crate::win32::session_power::unregister_session_notifications(key);
            }
            if let Ok(mut m) = chrome_map().lock() {
                m.remove(&key);
            }
            if let Some(cb) = on_destroy {
                cb(key);
            }
            unsafe {
                let _ = RemoveWindowSubclass(hwnd, Some(main_subclass_proc), uid_subclass);
            }
        }
        _ => {}
    }
    unsafe { DefSubclassProc(hwnd, msg, wparam, lparam) }
}

unsafe extern "system" fn child_webview_subclass_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
    uid_subclass: usize,
    parent_raw: usize,
) -> LRESULT {
    if msg == WM_NCHITTEST {
        let parent_key = parent_raw as isize;
        let entry = chrome_map()
            .lock()
            .ok()
            .and_then(|m| m.get(&parent_key).cloned());
        if let Some(st_arc) = entry {
            if let Ok(st) = st_arc.lock() {
                let parent_hwnd = HWND(parent_raw as *mut c_void);
                if compute_hit_test(parent_hwnd, &st, lparam).is_some() {
                    return LRESULT(HTTRANSPARENT as isize);
                }
            }
        }
    } else if msg == WM_NCDESTROY {
        unsafe {
            let _ = RemoveWindowSubclass(hwnd, Some(child_webview_subclass_proc), uid_subclass);
        }
    }
    unsafe { DefSubclassProc(hwnd, msg, wparam, lparam) }
}

/// Installs Win32 frameless chrome subclassing on `hwnd_raw` (resize borders, `HTMAXBUTTON`
/// Snap Layouts, taskbar-safe maximize, `Alt+Space` system menu, and live theme change events).
pub fn install_frameless_window_chrome(
    hwnd_raw: isize,
    resizable: bool,
    on_max_hover: Option<HoverCb>,
    on_theme_changed: Option<ThemeCb>,
) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let state = Arc::new(Mutex::new(FramelessChromeState {
        resizable,
        max_btn_rect_dip: None,
        pressing_max: false,
        max_hovered: false,
        on_max_hover,
        on_theme_changed,
        on_session_end: None,
        session_power_cb: None,
        on_session_power_destroy: None,
        wts_registered: false,
    }));
    if let Ok(mut m) = chrome_map().lock() {
        m.insert(hwnd_raw, state);
    }

    unsafe {
        let mut style = GetWindowLongPtrW(hwnd, GWL_STYLE);
        style |= (WS_SYSMENU.0 | WS_MINIMIZEBOX.0 | WS_CAPTION.0) as isize;
        if resizable {
            style |= (WS_THICKFRAME.0 | WS_MAXIMIZEBOX.0) as isize;
        }
        SetWindowLongPtrW(hwnd, GWL_STYLE, style);
        let _ = SetWindowPos(
            hwnd,
            None,
            0,
            0,
            0,
            0,
            SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
        );
        let _ = SetWindowSubclass(hwnd, Some(main_subclass_proc), SUBCLASS_ID_MAIN, 0);
    }
}

/// Registers an OS session-end / shutdown callback triggered on `WM_QUERYENDSESSION`
/// and `WM_ENDSESSION` so live meeting recordings and notes flush before logoff.
pub fn set_session_end_handler(hwnd_raw: isize, cb: SessionEndCb) {
    if hwnd_raw == 0 {
        return;
    }
    if let Ok(m) = chrome_map().lock() {
        if let Some(st_arc) = m.get(&hwnd_raw) {
            if let Ok(mut st) = st_arc.lock() {
                st.on_session_end = Some(cb);
            }
        }
    }
}

/// Attaches a session/power event listener to an already-subclassed window and registers
/// it for `WM_WTSSESSION_CHANGE` notifications (automatically unregistered on `WM_NCDESTROY`).
/// Returns `true` only when `WM_WTSSESSION_CHANGE` registration succeeded or was already active.
pub fn install_session_power_listener(
    hwnd_raw: isize,
    cb: SessionPowerCb,
    on_destroy: Option<SessionPowerDestroyCb>,
) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let Some(st_arc) = chrome_map()
        .lock()
        .ok()
        .and_then(|m| m.get(&hwnd_raw).cloned())
    else {
        return false;
    };
    let need_register = {
        let Ok(mut st) = st_arc.lock() else {
            return false;
        };
        st.session_power_cb = Some(cb);
        st.on_session_power_destroy = on_destroy;
        !st.wts_registered
    };
    if need_register {
        let ok = crate::win32::session_power::register_session_notifications(hwnd_raw);
        if ok {
            if let Ok(mut st) = st_arc.lock() {
                st.wts_registered = true;
            }
        }
        return ok;
    }
    true
}

/// Retries `WTSRegisterSessionNotification` on a previously installed listener window
/// if an earlier registration attempt failed.
pub fn retry_session_power_registration(hwnd_raw: isize) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let Some(st_arc) = chrome_map()
        .lock()
        .ok()
        .and_then(|m| m.get(&hwnd_raw).cloned())
    else {
        return false;
    };
    if st_arc.lock().ok().is_some_and(|st| st.wts_registered) {
        return true;
    }
    let ok = crate::win32::session_power::register_session_notifications(hwnd_raw);
    if ok {
        if let Ok(mut st) = st_arc.lock() {
            st.wts_registered = true;
        }
    }
    ok
}

/// Subclasses WebView2 `Chrome_WidgetWin_*` child windows so edge resize hits and `HTMAXBUTTON`
/// delegate cleanly up to the parent window without interfering with normal web clicks/drags.
pub fn subclass_webview_children_for_nchittest(parent_hwnd_raw: isize) {
    if parent_hwnd_raw == 0 {
        return;
    }
    unsafe extern "system" fn enum_child_proc(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let parent_raw = lparam.0 as usize;
        let mut cls = [0u16; 64];
        let len = unsafe { GetClassNameW(hwnd, &mut cls) };
        if len > 0 {
            let name = String::from_utf16_lossy(&cls[..len as usize]);
            if name.starts_with("Chrome_WidgetWin_") || name.contains("D3D Window") {
                unsafe {
                    let _ = SetWindowSubclass(
                        hwnd,
                        Some(child_webview_subclass_proc),
                        SUBCLASS_ID_CHILD,
                        parent_raw,
                    );
                }
            }
        }
        true.into()
    }

    let parent = HWND(parent_hwnd_raw as *mut c_void);
    unsafe {
        let _ = EnumChildWindows(Some(parent), Some(enum_child_proc), LPARAM(parent_hwnd_raw));
    }
}

/// Updates the Maximize button client rect (in logical DIPs) used by `WM_NCHITTEST` -> `HTMAXBUTTON`.
pub fn update_maximize_button_rect(
    hwnd_raw: isize,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
) {
    if hwnd_raw == 0 {
        return;
    }
    if let Ok(m) = chrome_map().lock() {
        if let Some(st_arc) = m.get(&hwnd_raw) {
            if let Ok(mut st) = st_arc.lock() {
                st.max_btn_rect_dip = if width > 0.0 && height > 0.0 {
                    Some((x, y, width, height))
                } else {
                    None
                };
            }
        }
    }
    subclass_webview_children_for_nchittest(hwnd_raw);
}

/// Shows the native Win32 Alt+Space system menu for a frameless window.
pub fn show_window_system_menu(hwnd_raw: isize) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        let hmenu = GetSystemMenu(hwnd, false);
        if hmenu.0.is_null() {
            return;
        }
        let zoomed = IsZoomed(hwnd).as_bool();
        let resizable = chrome_map()
            .lock()
            .ok()
            .and_then(|m| m.get(&hwnd_raw).and_then(|s| s.lock().ok().map(|g| g.resizable)))
            .unwrap_or(false);

        let _ = EnableMenuItem(
            hmenu,
            SC_RESTORE,
            MF_BYCOMMAND | if zoomed { MF_ENABLED } else { MF_GRAYED },
        );
        let _ = EnableMenuItem(
            hmenu,
            SC_MOVE,
            MF_BYCOMMAND | if zoomed { MF_GRAYED } else { MF_ENABLED },
        );
        let _ = EnableMenuItem(
            hmenu,
            SC_SIZE,
            MF_BYCOMMAND | if resizable && !zoomed { MF_ENABLED } else { MF_GRAYED },
        );
        let _ = EnableMenuItem(
            hmenu,
            SC_MAXIMIZE,
            MF_BYCOMMAND | if resizable && !zoomed { MF_ENABLED } else { MF_GRAYED },
        );
        let _ = EnableMenuItem(hmenu, SC_MINIMIZE, MF_BYCOMMAND | MF_ENABLED);
        let _ = EnableMenuItem(hmenu, SC_CLOSE, MF_BYCOMMAND | MF_ENABLED);

        let mut wr = RECT::default();
        if GetWindowRect(hwnd, &mut wr).is_err() {
            return;
        }
        let dpi = GetDpiForWindow(hwnd);
        let scale = if dpi > 0 { dpi as f64 / 96.0 } else { 1.0 };
        let x = wr.left + (8.0 * scale).round() as i32;
        let y = wr.top + (34.0 * scale).round() as i32;
        let cmd = TrackPopupMenu(hmenu, TPM_LEFTALIGN | TPM_TOPALIGN | TPM_RETURNCMD, x, y, Some(0), hwnd, None);
        if cmd.0 != 0 {
            let _ = PostMessageW(Some(hwnd), WM_SYSCOMMAND, WPARAM(cmd.0 as usize), LPARAM(0));
        }
    }
}

/// Captures an HWND's rendered content (including WebView2 / DirectComposition layers) to PNG.
pub fn capture_hwnd_png(hwnd_raw: isize, out_path: &Path) -> anyhow::Result<()> {
    anyhow::ensure!(hwnd_raw != 0, "Cannot capture null HWND");
    let hwnd = HWND(hwnd_raw as *mut c_void);

    let mut rect = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut rect) }.context("GetWindowRect failed")?;
    let width = (rect.right - rect.left).max(1);
    let height = (rect.bottom - rect.top).max(1);

    let screen_dc = unsafe { GetDC(None) };
    let mem_dc = unsafe { CreateCompatibleDC(Some(screen_dc)) };
    if mem_dc.is_invalid() {
        unsafe {
            ReleaseDC(None, screen_dc);
        }
        anyhow::bail!("CreateCompatibleDC failed");
    }

    let mut bmi = BITMAPINFO::default();
    bmi.bmiHeader = BITMAPINFOHEADER {
        biSize: size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: width,
        biHeight: -height, // top-down DIB
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB.0,
        ..Default::default()
    };

    let mut bits_ptr: *mut c_void = std::ptr::null_mut();
    let dib: HBITMAP = unsafe {
        CreateDIBSection(Some(mem_dc), &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0)
    }
    .context("CreateDIBSection failed")?;

    let old_obj = unsafe { SelectObject(mem_dc, dib.into()) };
    let printed = unsafe { PrintWindow(hwnd, mem_dc, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT)) };

    let byte_len = (width as usize) * (height as usize) * 4;
    let rgba = if !bits_ptr.is_null() {
        let raw = unsafe { std::slice::from_raw_parts(bits_ptr as *const u8, byte_len) };
        let mut out = vec![0u8; byte_len];
        for (dst, src) in out.chunks_exact_mut(4).zip(raw.chunks_exact(4)) {
            // DIB is BGRA; normalize alpha to opaque when GDI leaves 0 over solid surfaces.
            dst[0] = src[2];
            dst[1] = src[1];
            dst[2] = src[0];
            dst[3] = if src[3] == 0 { 255 } else { src[3] };
        }
        out
    } else {
        vec![0u8; byte_len]
    };

    unsafe {
        let _ = SelectObject(mem_dc, old_obj);
        let _ = DeleteObject(dib.into());
        let _ = DeleteDC(mem_dc);
        let _ = ReleaseDC(None, screen_dc);
    }

    anyhow::ensure!(printed.as_bool(), "PrintWindow returned FALSE");
    if let Some(parent) = out_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut img = RgbaImage::from_raw(width as u32, height as u32, rgba)
        .context("Failed to construct RgbaImage")?;
    // GetWindowRect includes DWM's invisible resize borders; crop to what is on screen
    // so a screenshot never shows them as a black margin.
    let mut vis = RECT::default();
    let got = unsafe {
        DwmGetWindowAttribute(
            hwnd,
            DWMWA_EXTENDED_FRAME_BOUNDS,
            (&mut vis as *mut RECT).cast::<c_void>(),
            size_of::<RECT>() as u32,
        )
    };
    if got.is_ok() {
        let x = (vis.left - rect.left).clamp(0, width - 1);
        let y = (vis.top - rect.top).clamp(0, height - 1);
        let w = (vis.right - vis.left).clamp(1, width - x);
        let h = (vis.bottom - vis.top).clamp(1, height - y);
        if (x, y, w, h) != (0, 0, width, height) {
            img = image::imageops::crop_imm(&img, x as u32, y as u32, w as u32, h as u32).to_image();
        }
    }
    img.save(out_path)?;
    Ok(())
}

/// Captures what is actually on screen around `hwnd` (its window rect grown by `margin_dip`
/// on every side), composited by DWM: transparency, shadows and whatever sits behind.
/// Used for transparent, topmost surfaces, where `PrintWindow` has no real alpha.
pub fn capture_screen_around_hwnd_png(hwnd_raw: isize, margin_dip: i32, out_path: &Path) -> anyhow::Result<()> {
    anyhow::ensure!(hwnd_raw != 0, "Cannot capture null HWND");
    let hwnd = HWND(hwnd_raw as *mut c_void);
    let mut rect = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut rect) }.context("GetWindowRect failed")?;
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    let m = (margin_dip as f64 * if dpi > 0 { dpi as f64 / 96.0 } else { 1.0 }).round() as i32;
    let (x, y) = (rect.left - m, rect.top - m);
    let width = (rect.right - rect.left + 2 * m).max(1);
    let height = (rect.bottom - rect.top + 2 * m).max(1);

    let screen_dc = unsafe { GetDC(None) };
    let mem_dc = unsafe { CreateCompatibleDC(Some(screen_dc)) };
    let mut bmi = BITMAPINFO::default();
    bmi.bmiHeader = BITMAPINFOHEADER {
        biSize: size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: width,
        biHeight: -height,
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB.0,
        ..Default::default()
    };
    let mut bits_ptr: *mut c_void = std::ptr::null_mut();
    let dib: HBITMAP = unsafe {
        CreateDIBSection(Some(mem_dc), &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0)
    }
    .context("CreateDIBSection failed")?;
    let old_obj = unsafe { SelectObject(mem_dc, dib.into()) };
    let blt = unsafe {
        BitBlt(mem_dc, 0, 0, width, height, Some(screen_dc), x, y, SRCCOPY | CAPTUREBLT)
    };
    let byte_len = (width as usize) * (height as usize) * 4;
    let rgba = if !bits_ptr.is_null() {
        let raw = unsafe { std::slice::from_raw_parts(bits_ptr as *const u8, byte_len) };
        let mut out = vec![0u8; byte_len];
        for (dst, src) in out.chunks_exact_mut(4).zip(raw.chunks_exact(4)) {
            dst[0] = src[2];
            dst[1] = src[1];
            dst[2] = src[0];
            dst[3] = 255;
        }
        out
    } else {
        vec![0u8; byte_len]
    };
    unsafe {
        let _ = SelectObject(mem_dc, old_obj);
        let _ = DeleteObject(dib.into());
        let _ = DeleteDC(mem_dc);
        let _ = ReleaseDC(None, screen_dc);
    }
    blt.context("BitBlt from the screen failed")?;
    if let Some(parent) = out_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    RgbaImage::from_raw(width as u32, height as u32, rgba)
        .context("Failed to construct RgbaImage")?
        .save(out_path)?;
    Ok(())
}

/// Returns `true` when Windows apps should use dark mode (`AppsUseLightTheme == 0`),
/// defaulting to dark mode if the personalization registry key cannot be read.
pub fn is_windows_dark_mode() -> bool {
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let Ok(key) = hkcu.open_subkey(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize")
    else {
        return true;
    };
    let light: u32 = key.get_value("AppsUseLightTheme").unwrap_or(0);
    light == 0
}

/// Shows a modal native Win32 error dialog so fatal GUI startup failures are visible even under
/// `windows_subsystem = "windows"` without an attached console.
pub fn show_fatal_error_dialog(title: &str, message: &str) {
    let title_w: Vec<u16> = OsStr::new(title).encode_wide().chain(Some(0)).collect();
    let msg_w: Vec<u16> = OsStr::new(message).encode_wide().chain(Some(0)).collect();
    unsafe {
        let _ = MessageBoxW(
            None,
            PCWSTR(msg_w.as_ptr()),
            PCWSTR(title_w.as_ptr()),
            MB_OK | MB_ICONERROR,
        );
    }
}

#[allow(dead_code)]
fn _keep_hmodule_used(_: HMODULE) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn null_hwnd_helpers_are_safe() {
        apply_rounded_corners_and_theme(0, true);
        let _ = apply_window_chrome(
            0,
            true,
            WindowCornerStyle::RoundSmall,
            WindowBackdropStyle::Mica,
        );
        set_window_dark_attribute(0, false);
        assert!(!set_exclude_from_capture(0, true));
        restore_or_focus_hwnd(0);
        update_maximize_button_rect(0, 10.0, 0.0, 46.0, 32.0);
        show_window_system_menu(0);
    }

    #[test]
    fn detects_windows_theme_and_build_without_panicking() {
        let _dark = is_windows_dark_mode();
        let build = windows_build_number();
        assert!(build > 0 || build == 0);
        assert_eq!(theme_background_rgba(true), (22, 26, 31, 255));
        assert_eq!(theme_background_rgba(false), (255, 255, 255, 255));
    }

    #[test]
    fn monitor_work_area_for_primary_resolves() {
        let area = monitor_work_area_for_active_context(0);
        if let Some(a) = area {
            assert!(a.work_w > 0.0 && a.work_h > 0.0);
            assert!(a.full_w >= a.work_w && a.full_h >= a.work_h);
            assert!(a.scale >= 1.0);
        }
    }

    #[test]
    fn frameless_hit_test_handles_edges_corners_and_max_button() {
        let max_rect = Some((982, 0, 1028, 32));
        // Resize corners
        assert_eq!(
            hit_test_frameless_rect(2, 2, 1080, 740, 6, false, true, max_rect),
            Some(HTTOPLEFT as isize)
        );
        assert_eq!(
            hit_test_frameless_rect(1078, 738, 1080, 740, 6, false, true, max_rect),
            Some(HTBOTTOMRIGHT as isize)
        );
        // Resize edges
        assert_eq!(
            hit_test_frameless_rect(1, 200, 1080, 740, 6, false, true, max_rect),
            Some(HTLEFT as isize)
        );
        assert_eq!(
            hit_test_frameless_rect(500, 738, 1080, 740, 6, false, true, max_rect),
            Some(HTBOTTOM as isize)
        );
        // Maximize button returns HTMAXBUTTON even when maximized
        assert_eq!(
            hit_test_frameless_rect(1000, 16, 1080, 740, 6, false, true, max_rect),
            Some(HTMAXBUTTON as isize)
        );
        assert_eq!(
            hit_test_frameless_rect(1000, 16, 1080, 740, 6, true, true, max_rect),
            Some(HTMAXBUTTON as isize)
        );
        // Maximized disables edge resizing
        assert_eq!(
            hit_test_frameless_rect(1, 200, 1080, 740, 6, true, true, max_rect),
            None
        );
        // Client interior returns None
        assert_eq!(
            hit_test_frameless_rect(400, 200, 1080, 740, 6, false, true, max_rect),
            None
        );
    }

    #[test]
    fn stable_display_id_is_deterministic_case_insensitive_and_positive() {
        let a = stable_display_id(r"\\.\DISPLAY1");
        let b = stable_display_id(r"  \\.\display1 ");
        let c = stable_display_id(r"\\.\DISPLAY2");
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert!(a > 0);
        assert!(c > 0);
    }

    #[test]
    fn normalize_display_names_handles_fallbacks_and_duplicates() {
        let normalized = normalize_display_names(vec![
            (10, "Dell U2723QE".to_string(), true),
            (20, "  Dell U2723QE ".to_string(), false),
            (30, "Generic PnP Monitor".to_string(), false),
            (40, "   ".to_string(), false),
        ]);
        assert_eq!(
            normalized,
            vec![
                crate::settings::DisplayOption {
                    id: 10,
                    name: "Dell U2723QE (1)".to_string(),
                    is_primary: true,
                },
                crate::settings::DisplayOption {
                    id: 20,
                    name: "Dell U2723QE (2)".to_string(),
                    is_primary: false,
                },
                crate::settings::DisplayOption {
                    id: 30,
                    name: "Display 3".to_string(),
                    is_primary: false,
                },
                crate::settings::DisplayOption {
                    id: 40,
                    name: "Display 4".to_string(),
                    is_primary: false,
                },
            ]
        );
    }

    #[test]
    fn format_windows_os_version_normalizes_win11_and_handles_missing_fields() {
        assert_eq!(
            format_windows_os_version(26100, Some("24H2"), Some(3476), Some("Windows 10 Pro")),
            "Windows 11 24H2 (Build 26100.3476)"
        );
        assert_eq!(
            format_windows_os_version(19045, Some("22H2"), Some(4291), Some("Windows 10 Home")),
            "Windows 10 22H2 (Build 19045.4291)"
        );
        assert_eq!(
            format_windows_os_version(22631, None, None, Some("Windows 10 Enterprise")),
            "Windows 11 (Build 22631)"
        );
        assert_eq!(
            format_windows_os_version(20348, Some("21H2"), None, Some("Windows Server 2022")),
            "Windows Server 21H2 (Build 20348)"
        );
        assert_eq!(
            format_windows_os_version(26100, Some("24H2"), Some(1742), Some("Windows Server 2025 Datacenter")),
            "Windows Server 24H2 (Build 26100.1742)"
        );
        assert_eq!(format_windows_os_version(0, Some("24H2"), Some(1), None), "Windows");
        assert!(!windows_os_version_string().is_empty());
    }

    #[test]
    fn cross_screen_drag_glides_across_seams_and_clamps_outer_edges() {
        let left = MonitorDragBounds {
            display_id: 1,
            full_x: 0,
            full_y: 0,
            full_w: 1920,
            full_h: 1080,
            work_x: 0,
            work_y: 0,
            work_w: 1920,
            work_h: 1032,
            scale: 1.0,
        };
        let right = MonitorDragBounds {
            display_id: 2,
            full_x: 1920,
            full_y: 200,
            full_w: 1920,
            full_h: 880,
            work_x: 1920,
            work_y: 200,
            work_w: 1920,
            work_h: 832,
            scale: 1.0,
        };
        let screens = [left, right];

        // At y = 400 (within overlapping seam 200..1080), right edge of left monitor is unclamped.
        let across = clamped_drag_origin_phys(1880, 400, 200, 60, 12, &left, &screens);
        assert_eq!(across, (1880, 400));

        // At y = 50 (above right monitor's top at y=200), right edge DOES clamp against left's bezel.
        let staggered = clamped_drag_origin_phys(1880, 50, 200, 60, 12, &left, &screens);
        assert_eq!(staggered, (1708, 50));

        // Outer left edge clamps cleanly.
        let outer_left = clamped_drag_origin_phys(-50, 400, 200, 60, 12, &left, &screens);
        assert_eq!(outer_left, (12, 400));

        // Drop resolution picks right monitor when center crosses 1920.
        assert_eq!(
            resolve_drop_monitor_phys(1860, 400, 200, 60, &screens).map(|s| s.display_id),
            Some(2)
        );
        // Re-pin occurs only when already pinned to a connected display and dropped elsewhere.
        assert_eq!(repin_decision_on_drag_drop(Some(1), 2, &[1, 2]), Some(2));
        assert_eq!(repin_decision_on_drag_drop(None, 2, &[1, 2]), None);
        assert_eq!(repin_decision_on_drag_drop(Some(99), 2, &[1, 2]), None);
        assert_eq!(repin_decision_on_drag_drop(Some(2), 2, &[1, 2]), None);
    }

    #[test]
    fn topmost_reassertion_policy_handles_foreground_changes_and_fullscreen_games() {
        let ind = 101;
        let comp = 102;
        let overlays = [ind, comp];
        // Normal foreground app switch triggers once for visible overlays.
        assert!(should_reassert_overlay_topmost(ind, true, 500, None, &overlays, false));
        // Repeated tick/event for the same foreground hwnd does not reassert in a loop.
        assert!(!should_reassert_overlay_topmost(ind, true, 500, Some(500), &overlays, false));
        // Hidden overlay is skipped.
        assert!(!should_reassert_overlay_topmost(ind, false, 600, Some(500), &overlays, false));
        // Foreground belonging to one of our own overlays is skipped.
        assert!(!should_reassert_overlay_topmost(ind, true, comp, None, &overlays, false));
        // Exclusive fullscreen Direct3D game is never fought in a loop.
        assert!(!should_reassert_overlay_topmost(ind, true, 700, None, &overlays, true));
        // Switching away from exclusive fullscreen resumes reassertion cleanly.
        assert!(should_reassert_overlay_topmost(comp, true, 800, Some(700), &overlays, false));

        // Full normal -> exclusive -> normal cycle on the SAME HWND (700):
        // 1. Initial normal reasserts once, then settles.
        let mut tracker = TopmostReassertTracker::new();
        assert!(tracker.needs_immediate_check(700));
        assert!(tracker.evaluate(700, true, &overlays, false));
        assert!(!tracker.needs_immediate_check(700));
        assert!(!tracker.evaluate(700, true, &overlays, false));
        // 2. Same HWND enters exclusive fullscreen -> defers without reasserting.
        assert!(!tracker.evaluate(700, true, &overlays, true));
        assert!(!tracker.needs_immediate_check(700));
        assert!(!tracker.evaluate(700, true, &overlays, true));
        // 3. Exiting fullscreen on the exact same HWND (700) reasserts once, then settles.
        assert!(tracker.evaluate(700, true, &overlays, false));
        assert!(!tracker.evaluate(700, true, &overlays, false));
        // Own overlay HWNDs never trigger reassertion.
        assert!(!tracker.evaluate(ind, true, &overlays, false));
        // Switching to a brand-new foreground HWND flags immediate check and reasserts once.
        assert!(tracker.needs_immediate_check(800));
        assert!(tracker.evaluate(800, true, &overlays, false));
        assert!(!tracker.needs_immediate_check(800));
    }
}
