use base64::Engine;
use image::ImageEncoder;
use std::collections::HashMap;
use std::ffi::OsStr;
use std::mem::size_of;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, DeleteDC, DeleteObject, GetDC, GetDIBits, GetObjectW, ReleaseDC, BITMAP,
    BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
};
use windows::Win32::Storage::FileSystem::FILE_ATTRIBUTE_NORMAL;
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
use windows::Win32::UI::Shell::{SHGetFileInfoW, SHFILEINFOW, SHGFI_ICON, SHGFI_LARGEICON};
use windows::Win32::UI::WindowsAndMessaging::{DestroyIcon, GetIconInfo, ICONINFO};
use windows::core::PCWSTR;

static ICON_CACHE: OnceLock<Mutex<HashMap<String, Option<String>>>> = OnceLock::new();

fn cache() -> &'static Mutex<HashMap<String, Option<String>>> {
    ICON_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn to_wide(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(Some(0)).collect()
}

/// Extracts an executable or shortcut's shell icon as a PNG `data:image/png;base64,...` URI.
pub fn extract_exe_icon_data_url(exe_path: &Path) -> Option<String> {
    if !exe_path.exists() {
        return None;
    }
    let key = exe_path.to_string_lossy().to_lowercase();
    if let Ok(guard) = cache().lock() {
        if let Some(hit) = guard.get(&key) {
            return hit.clone();
        }
    }

    let result = extract_exe_icon_uncached(exe_path);
    if let Ok(mut guard) = cache().lock() {
        guard.insert(key, result.clone());
    }
    result
}

/// `SHGetFileInfoW` needs COM initialized on the calling thread. Bridge handlers and
/// test threads don't do that, and calling it there crashed intermittently with
/// `STATUS_ACCESS_VIOLATION` when several threads extracted icons at once.
/// Initializes an STA for the call and balances it; a thread that is already in an
/// apartment (`S_FALSE`, or `RPC_E_CHANGED_MODE` for an MTA thread) keeps its own.
struct ComScope(bool);

impl ComScope {
    fn enter() -> Self {
        let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
        // S_OK and S_FALSE both take a reference that must be released.
        ComScope(hr.is_ok())
    }
}

impl Drop for ComScope {
    fn drop(&mut self) {
        if self.0 {
            unsafe { CoUninitialize() };
        }
    }
}

fn extract_exe_icon_uncached(exe_path: &Path) -> Option<String> {
    let _com = ComScope::enter();
    let wide = to_wide(&exe_path.to_string_lossy());
    let mut shfi = SHFILEINFOW::default();
    let res = unsafe {
        SHGetFileInfoW(
            PCWSTR(wide.as_ptr()),
            FILE_ATTRIBUTE_NORMAL,
            Some(&mut shfi),
            size_of::<SHFILEINFOW>() as u32,
            SHGFI_ICON | SHGFI_LARGEICON,
        )
    };
    if res == 0 || shfi.hIcon.is_invalid() {
        return None;
    }

    struct IconGuard(windows::Win32::UI::WindowsAndMessaging::HICON);
    impl Drop for IconGuard {
        fn drop(&mut self) {
            unsafe {
                let _ = DestroyIcon(self.0);
            }
        }
    }
    let _icon_guard = IconGuard(shfi.hIcon);

    let mut icon_info = ICONINFO::default();
    if unsafe { GetIconInfo(shfi.hIcon, &mut icon_info) }.is_err() {
        return None;
    }

    struct BmpGuard(windows::Win32::Graphics::Gdi::HBITMAP);
    impl Drop for BmpGuard {
        fn drop(&mut self) {
            if !self.0.is_invalid() {
                unsafe {
                    let _ = DeleteObject(self.0.into());
                }
            }
        }
    }
    let _color_guard = BmpGuard(icon_info.hbmColor);
    let _mask_guard = BmpGuard(icon_info.hbmMask);

    if icon_info.hbmColor.is_invalid() {
        return None;
    }

    let mut bmp = BITMAP::default();
    let got_obj = unsafe {
        GetObjectW(
            icon_info.hbmColor.into(),
            size_of::<BITMAP>() as i32,
            Some((&mut bmp as *mut BITMAP).cast()),
        )
    };
    if got_obj == 0 || bmp.bmWidth <= 0 || bmp.bmHeight <= 0 {
        return None;
    }

    let width = bmp.bmWidth as u32;
    let height = bmp.bmHeight as u32;

    let screen_dc = unsafe { GetDC(None) };
    let mem_dc = unsafe { CreateCompatibleDC(Some(screen_dc)) };
    if mem_dc.is_invalid() {
        unsafe { ReleaseDC(None, screen_dc) };
        return None;
    }

    let mut bmi = BITMAPINFO::default();
    bmi.bmiHeader = BITMAPINFOHEADER {
        biSize: size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: width as i32,
        biHeight: -(height as i32),
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB.0,
        ..Default::default()
    };

    let mut bgra = vec![0u8; (width * height * 4) as usize];
    let scan_lines = unsafe {
        GetDIBits(
            mem_dc,
            icon_info.hbmColor,
            0,
            height,
            Some(bgra.as_mut_ptr().cast()),
            &mut bmi,
            DIB_RGB_COLORS,
        )
    };

    unsafe {
        let _ = DeleteDC(mem_dc);
        let _ = ReleaseDC(None, screen_dc);
    }

    if scan_lines == 0 {
        return None;
    }

    let mut rgba = vec![0u8; bgra.len()];
    let mut has_nonzero_alpha = false;
    for (dst, src) in rgba.chunks_exact_mut(4).zip(bgra.chunks_exact(4)) {
        dst[0] = src[2];
        dst[1] = src[1];
        dst[2] = src[0];
        dst[3] = src[3];
        if src[3] != 0 {
            has_nonzero_alpha = true;
        }
    }
    if !has_nonzero_alpha {
        for px in rgba.chunks_exact_mut(4) {
            if px[0] != 0 || px[1] != 0 || px[2] != 0 {
                px[3] = 255;
            }
        }
    }

    let mut png_bytes = Vec::new();
    let encoder = image::codecs::png::PngEncoder::new(&mut png_bytes);
    encoder
        .write_image(&rgba, width, height, image::ExtendedColorType::Rgba8)
        .ok()?;
    let b64 = base64::engine::general_purpose::STANDARD.encode(&png_bytes);
    Some(format!("data:image/png;base64,{b64}"))
}

/// Resolves an executable or well-known app identifier to a PNG data URL when available on Windows.
pub fn icon_data_url_for_app(app_or_bundle: &str) -> Option<String> {
    let trimmed = app_or_bundle.trim();
    if trimmed.is_empty() {
        return None;
    }

    // Direct path case
    let direct = Path::new(trimmed);
    if direct.extension().and_then(|e| e.to_str()).is_some_and(|e| e.eq_ignore_ascii_case("exe")) {
        if let Some(url) = extract_exe_icon_data_url(direct) {
            return Some(url);
        }
    }

    // Lookup running process exe paths or standard install locations
    let lower = trimmed.to_lowercase();
    for app in crate::win32::context::list_running_apps() {
        if app.bundle_id.eq_ignore_ascii_case(trimmed)
            || app.name.eq_ignore_ascii_case(trimmed)
            || app.exe_path.to_string_lossy().to_lowercase().contains(&lower)
        {
            if let Some(url) = extract_exe_icon_data_url(&app.exe_path) {
                return Some(url);
            }
        }
    }

    for candidate in known_windows_exe_candidates(&lower) {
        if candidate.exists() {
            if let Some(url) = extract_exe_icon_data_url(&candidate) {
                return Some(url);
            }
        }
    }
    None
}

fn known_windows_exe_candidates(lower: &str) -> Vec<PathBuf> {
    let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
    let pf = std::env::var_os("ProgramFiles").map(PathBuf::from);
    let pf86 = std::env::var_os("ProgramFiles(x86)").map(PathBuf::from);
    let mut out = Vec::new();

    let match_key = |pat: &str| lower.contains(pat);
    if match_key("vscode") || match_key("code.exe") {
        if let Some(l) = &local {
            out.push(l.join("Programs\\Microsoft VS Code\\Code.exe"));
        }
        if let Some(p) = &pf {
            out.push(p.join("Microsoft VS Code\\Code.exe"));
        }
    }
    if match_key("chrome") {
        if let Some(p) = &pf {
            out.push(p.join("Google\\Chrome\\Application\\chrome.exe"));
        }
    }
    if match_key("edge") || match_key("msedge") {
        if let Some(p) = &pf86 {
            out.push(p.join("Microsoft\\Edge\\Application\\msedge.exe"));
        }
    }
    if match_key("slack") {
        if let Some(l) = &local {
            out.push(l.join("slack\\slack.exe"));
        }
    }
    if match_key("discord") {
        if let Some(l) = &local {
            out.push(l.join("Discord\\Update.exe"));
        }
    }
    if match_key("zoom") {
        if let Some(a) = std::env::var_os("APPDATA").map(PathBuf::from) {
            out.push(a.join("Zoom\\bin\\Zoom.exe"));
        }
    }
    if match_key("explorer") {
        out.push(PathBuf::from("C:\\Windows\\explorer.exe"));
    }
    if match_key("notepad") {
        out.push(PathBuf::from("C:\\Windows\\System32\\notepad.exe"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_notepad_or_explorer_icon_on_windows() {
        let explorer = Path::new("C:\\Windows\\explorer.exe");
        if explorer.exists() {
            let icon = extract_exe_icon_data_url(explorer);
            assert!(
                icon.as_deref()
                    .is_some_and(|s| s.starts_with("data:image/png;base64,"))
            );
        }
    }
}
