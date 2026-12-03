use anyhow::Context;
use base64::Engine as _;
use std::ffi::OsStr;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER,
    COINIT_APARTMENTTHREADED,
};
use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
use windows::Win32::UI::Shell::{
    FileOpenDialog, FileSaveDialog, IFileDialog, IFileOpenDialog, IFileSaveDialog, IShellItem,
    ShellExecuteW, Shell_NotifyIconW, FOS_ALLOWMULTISELECT, FOS_FILEMUSTEXIST,
    FOS_OVERWRITEPROMPT, FOS_PATHMUSTEXIST, FOS_PICKFOLDERS, NIF_INFO, NIF_TIP, NIIF_INFO,
    NIM_ADD, NIM_DELETE, NOTIFYICONDATAW, SIGDN_FILESYSPATH,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, EnumWindows, GetWindowThreadProcessId, IsWindowVisible,
    HWND_MESSAGE, SW_SHOWNORMAL, WINDOW_EX_STYLE, WINDOW_STYLE,
};
use windows::core::{w, PCWSTR, PWSTR};

#[derive(Debug, Clone)]
pub struct FileDialogFilter {
    pub name: String,
    pub spec: String,
}

fn to_wide(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(Some(0)).collect()
}

/// Validates and opens external HTTP(S), mailto, or Windows ms-settings URIs.
pub fn open_url(raw: &str) -> anyhow::Result<()> {
    let trimmed = raw.trim();
    let allowed = trimmed.starts_with("https://")
        || trimmed.starts_with("http://")
        || trimmed.starts_with("mailto:")
        || trimmed.starts_with("ms-settings:")
        || trimmed.starts_with("outlookcal:");
    anyhow::ensure!(allowed, "Unsupported URI scheme");

    let op = to_wide("open");
    let target = to_wide(trimmed);
    let inst = unsafe {
        ShellExecuteW(
            None,
            PCWSTR(op.as_ptr()),
            PCWSTR(target.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    anyhow::ensure!((inst.0 as isize) > 32, "ShellExecuteW failed");
    Ok(())
}

/// Opens a vetted deep-link URI for supported external agent apps (`grokbot://` or `openclaw://`).
pub fn open_agent_deep_link(raw: &str) -> anyhow::Result<()> {
    let trimmed = raw.trim();
    anyhow::ensure!(!trimmed.is_empty() && trimmed.len() <= 8192, "Invalid deep link length");
    anyhow::ensure!(
        !trimmed.chars().any(|c| c.is_control()),
        "Deep link contains invalid control characters"
    );
    let lower = trimmed.to_ascii_lowercase();
    let allowed = lower.starts_with("grokbot://") || lower.starts_with("openclaw://");
    anyhow::ensure!(allowed, "Unsupported agent deep-link scheme");

    let op = to_wide("open");
    let target = to_wide(trimmed);
    let inst = unsafe {
        ShellExecuteW(
            None,
            PCWSTR(op.as_ptr()),
            PCWSTR(target.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    anyhow::ensure!((inst.0 as isize) > 32, "No handler registered for agent deep link");
    Ok(())
}

/// Registers the `resonant://` custom URI protocol in per-user HKCU so agent links reopen Resonant.
pub fn ensure_resonant_protocol_registered() {
    if cfg!(test) {
        return;
    }
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let hkcu = winreg::RegKey::predef(winreg::enums::HKEY_CURRENT_USER);
    if let Ok((key, _)) = hkcu.create_subkey(r"Software\Classes\resonant") {
        let _ = key.set_value("", &"URL:Resonant Protocol");
        let _ = key.set_value("URL Protocol", &"");
        if let Ok((cmd_key, _)) = key.create_subkey(r"shell\open\command") {
            let cmd = format!("\"{}\" --open-url \"%1\"", exe.display());
            let _ = cmd_key.set_value("", &cmd);
        }
    }
}

/// Opens Windows Settings -> Privacy -> Microphone.
pub fn open_windows_microphone_privacy() -> bool {
    open_url("ms-settings:privacy-microphone").is_ok()
}

/// Opens Windows Calendar / Privacy settings.
pub fn open_windows_calendar_settings() -> bool {
    open_url("ms-settings:privacy-calendar").is_ok()
}

/// Opens File Explorer highlighting a file or opening a folder.
pub fn reveal_in_explorer(path: &Path) -> bool {
    if !path.exists() {
        if let Some(parent) = path.parent().filter(|p| p.exists()) {
            return std::process::Command::new("explorer.exe")
                .arg(parent)
                .spawn()
                .is_ok();
        }
        return false;
    }
    if path.is_dir() {
        return std::process::Command::new("explorer.exe")
            .arg(path)
            .spawn()
            .is_ok();
    }
    std::process::Command::new("explorer.exe")
        .arg(format!("/select,{}", path.display()))
        .spawn()
        .is_ok()
}

fn configure_dialog(
    dialog: &IFileDialog,
    title: &str,
    filters: &[FileDialogFilter],
) -> windows::core::Result<()> {
    let title_w = to_wide(title);
    unsafe { dialog.SetTitle(PCWSTR(title_w.as_ptr()))? };

    if !filters.is_empty() {
        let wide_pairs: Vec<(Vec<u16>, Vec<u16>)> = filters
            .iter()
            .map(|f| (to_wide(&f.name), to_wide(&f.spec)))
            .collect();
        let specs: Vec<COMDLG_FILTERSPEC> = wide_pairs
            .iter()
            .map(|(n, s)| COMDLG_FILTERSPEC {
                pszName: PCWSTR(n.as_ptr()),
                pszSpec: PCWSTR(s.as_ptr()),
            })
            .collect();
        unsafe { dialog.SetFileTypes(&specs)? };
    }
    Ok(())
}

unsafe fn shell_item_path(item: &IShellItem) -> anyhow::Result<PathBuf> {
    let raw: PWSTR = unsafe { item.GetDisplayName(SIGDN_FILESYSPATH)? };
    if raw.0.is_null() {
        anyhow::bail!("Null shell item path");
    }
    let mut len = 0usize;
    unsafe {
        while *raw.0.add(len) != 0 {
            len += 1;
        }
        let slice = std::slice::from_raw_parts(raw.0, len);
        let path = PathBuf::from(std::ffi::OsString::from_wide(slice));
        CoTaskMemFree(Some(raw.0.cast()));
        Ok(path)
    }
}

/// Shows a native Windows File Open dialog (supporting multi-select if requested).
pub fn pick_open_files(
    owner_hwnd: isize,
    title: &str,
    filters: &[FileDialogFilter],
    allow_multi: bool,
) -> anyhow::Result<Vec<PathBuf>> {
    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let dialog: IFileOpenDialog =
        unsafe { CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER) }
            .context("Failed to create IFileOpenDialog")?;

    let base: IFileDialog = windows::core::Interface::cast(&dialog)?;
    configure_dialog(&base, title, filters)?;

    let mut opts = unsafe { base.GetOptions()? };
    opts |= FOS_FILEMUSTEXIST | FOS_PATHMUSTEXIST;
    if allow_multi {
        opts |= FOS_ALLOWMULTISELECT;
    }
    unsafe { base.SetOptions(opts)? };

    let hwnd = if owner_hwnd != 0 {
        Some(HWND(owner_hwnd as *mut _))
    } else {
        None
    };
    if unsafe { base.Show(hwnd) }.is_err() {
        return Ok(Vec::new()); // Cancelled
    }

    let results = unsafe { dialog.GetResults()? };
    let count = unsafe { results.GetCount()? };
    let mut paths = Vec::with_capacity(count as usize);
    for idx in 0..count {
        let item = unsafe { results.GetItemAt(idx)? };
        if let Ok(path) = unsafe { shell_item_path(&item) } {
            paths.push(path);
        }
    }
    Ok(paths)
}

/// Shows a native Windows File Save dialog and returns the chosen path or None if cancelled.
pub fn pick_save_file(
    owner_hwnd: isize,
    title: &str,
    default_name: &str,
    default_ext: Option<&str>,
    filters: &[FileDialogFilter],
) -> anyhow::Result<Option<PathBuf>> {
    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let dialog: IFileSaveDialog =
        unsafe { CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER) }
            .context("Failed to create IFileSaveDialog")?;

    let base: IFileDialog = windows::core::Interface::cast(&dialog)?;
    configure_dialog(&base, title, filters)?;

    let opts = unsafe { base.GetOptions()? } | FOS_OVERWRITEPROMPT | FOS_PATHMUSTEXIST;
    unsafe { base.SetOptions(opts)? };

    let name_w = to_wide(default_name);
    unsafe { base.SetFileName(PCWSTR(name_w.as_ptr()))? };
    if let Some(ext) = default_ext {
        let ext_w = to_wide(ext.trim_start_matches('.'));
        unsafe { base.SetDefaultExtension(PCWSTR(ext_w.as_ptr()))? };
    }

    let hwnd = if owner_hwnd != 0 {
        Some(HWND(owner_hwnd as *mut _))
    } else {
        None
    };
    if unsafe { base.Show(hwnd) }.is_err() {
        return Ok(None);
    }

    let item = unsafe { base.GetResult()? };
    Ok(Some(unsafe { shell_item_path(&item)? }))
}

/// Shows a native Windows folder picker dialog (`FOS_PICKFOLDERS`).
pub fn pick_folder(owner_hwnd: isize, title: &str) -> anyhow::Result<Option<PathBuf>> {
    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let dialog: IFileOpenDialog =
        unsafe { CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER) }
            .context("Failed to create IFileOpenDialog")?;

    let base: IFileDialog = windows::core::Interface::cast(&dialog)?;
    configure_dialog(&base, title, &[])?;

    let opts = unsafe { base.GetOptions()? } | FOS_PICKFOLDERS | FOS_PATHMUSTEXIST;
    unsafe { base.SetOptions(opts)? };

    let hwnd = if owner_hwnd != 0 {
        Some(HWND(owner_hwnd as *mut _))
    } else {
        None
    };
    if unsafe { base.Show(hwnd) }.is_err() {
        return Ok(None);
    }

    let item = unsafe { base.GetResult()? };
    Ok(Some(unsafe { shell_item_path(&item)? }))
}

fn encode_wide_fixed<const N: usize>(src: &str, buf: &mut [u16; N]) {
    let mut i = 0usize;
    for u in src.encode_utf16() {
        if i + 1 >= N {
            break;
        }
        buf[i] = u;
        i += 1;
    }
    buf[i] = 0;
}

pub(crate) fn validate_app_target(raw: &str) -> anyhow::Result<String> {
    let trimmed = raw.trim();
    anyhow::ensure!(!trimmed.is_empty(), "Missing application name");
    anyhow::ensure!(trimmed.len() <= 128, "Application name too long");
    anyhow::ensure!(
        !trimmed
            .chars()
            .any(|c| c.is_control() || matches!(c, '&' | '|' | ';' | '>' | '<' | '^' | '%' | '`' | '"' | '\'' | '\\' | '/')),
        "Application name contains invalid characters"
    );

    let lower = trimmed.to_ascii_lowercase();
    let mapped = match lower.as_str() {
        "notepad" => "notepad.exe",
        "calculator" | "calc" => "calc.exe",
        "explorer" | "file explorer" => "explorer.exe",
        "terminal" | "windows terminal" => "wt.exe",
        "vs code" | "vscode" | "visual studio code" | "code" => "code",
        "chrome" | "google chrome" => "chrome.exe",
        "edge" | "microsoft edge" => "msedge.exe",
        "firefox" => "firefox.exe",
        "slack" => "slack.exe",
        "discord" => "Discord.exe",
        "zoom" | "zoom workplace" => "Zoom.exe",
        "teams" | "microsoft teams" => "ms-teams.exe",
        "outlook" | "microsoft outlook" => "olk.exe",
        "word" | "microsoft word" => "winword.exe",
        "excel" | "microsoft excel" => "excel.exe",
        "powerpoint" | "microsoft powerpoint" => "powerpnt.exe",
        "spotify" => "Spotify.exe",
        "notion" => "Notion.exe",
        "obsidian" => "Obsidian.exe",
        _ => {
            let valid_exe = !trimmed.contains(char::is_whitespace)
                && trimmed
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'));
            anyhow::ensure!(valid_exe, "Unsupported application name '{trimmed}'");
            return Ok(trimmed.to_string());
        }
    };
    Ok(mapped.to_string())
}

fn find_running_app_hwnd(query: &str) -> Option<HWND> {
    struct Search {
        needle: String,
        self_pid: u32,
        found: Option<HWND>,
    }

    unsafe extern "system" fn enum_proc(
        hwnd: HWND,
        lparam: windows::Win32::Foundation::LPARAM,
    ) -> windows::core::BOOL {
        let s = unsafe { &mut *(lparam.0 as *mut Search) };
        if s.found.is_some() {
            return false.into();
        }
        if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
            return true.into();
        }
        let title = crate::win32::context::hwnd_window_title(hwnd);
        if title.trim().is_empty() {
            return true.into();
        }
        let mut pid: u32 = 0;
        unsafe {
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
        }
        if pid == 0 || pid == s.self_pid {
            return true.into();
        }
        let exe = crate::win32::context::process_exe_name(pid).unwrap_or_default();
        let friendly = crate::win32::context::friendly_app_name_from_exe(&exe);
        let stem = exe
            .trim_end_matches(".exe")
            .trim_end_matches(".EXE")
            .to_ascii_lowercase();
        let title_lower = title.to_ascii_lowercase();
        if friendly.eq_ignore_ascii_case(&s.needle)
            || stem == s.needle
            || title_lower.contains(&s.needle)
        {
            s.found = Some(hwnd);
            return false.into();
        }
        true.into()
    }

    let needle = query.trim().to_ascii_lowercase();
    if needle.is_empty() {
        return None;
    }
    let mut search = Search {
        needle,
        self_pid: std::process::id(),
        found: None,
    };
    unsafe {
        let _ = EnumWindows(
            Some(enum_proc),
            windows::Win32::Foundation::LPARAM(&mut search as *mut Search as isize),
        );
    }
    search.found
}

/// Focuses an existing window matching `name` or launches it via `ShellExecuteW`.
pub fn open_or_focus_app(name: &str) -> anyhow::Result<&'static str> {
    let target_exe = validate_app_target(name)?;
    if let Some(hwnd) = find_running_app_hwnd(name) {
        crate::win32::window_chrome::restore_or_focus_hwnd(hwnd.0 as isize);
        return Ok("focused");
    }
    let stem = target_exe
        .trim_end_matches(".exe")
        .trim_end_matches(".EXE");
    if let Some(hwnd) = find_running_app_hwnd(stem) {
        crate::win32::window_chrome::restore_or_focus_hwnd(hwnd.0 as isize);
        return Ok("focused");
    }

    let op = to_wide("open");
    let file_w = to_wide(&target_exe);
    let inst = unsafe {
        ShellExecuteW(
            None,
            PCWSTR(op.as_ptr()),
            PCWSTR(file_w.as_ptr()),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    anyhow::ensure!(
        (inst.0 as isize) > 32,
        "Could not open or locate '{name}'"
    );
    Ok("launched")
}

/// Registers Resonant's HKCU AppUserModelId so Windows 10/11 Action Center displays
/// toast notifications under the "Resonant" identity with an icon.
pub fn ensure_toast_aumid(icon_path: Option<&Path>) -> &'static str {
    const AUMID: &str = "Resonant.Desktop";
    static INIT: OnceLock<()> = OnceLock::new();
    INIT.get_or_init(|| {
        let hkcu = winreg::RegKey::predef(winreg::enums::HKEY_CURRENT_USER);
        if let Ok((key, _)) = hkcu.create_subkey(format!(r"Software\Classes\AppUserModelId\{AUMID}"))
        {
            let _ = key.set_value("DisplayName", &"Resonant");
            if let Some(p) = icon_path.filter(|p| p.exists()) {
                let _ = key.set_value("IconUri", &p.to_string_lossy().as_ref());
            }
        }
    });
    AUMID
}

pub fn escape_toast_xml(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            c if c.is_control() && c != '\n' => {}
            c => out.push(c),
        }
    }
    out
}

fn try_send_winrt_toast(aumid: &str, title: &str, body: &str, icon_path: Option<&Path>) -> bool {
    let esc_title = escape_toast_xml(title);
    let esc_body = escape_toast_xml(body);
    let img_xml = icon_path
        .filter(|p| p.exists())
        .map(|p| {
            let esc_uri = escape_toast_xml(&p.to_string_lossy());
            format!(r#"<image placement="appLogoOverride" hint-crop="circle" src="{esc_uri}"/>"#)
        })
        .unwrap_or_default();

    let xml = format!(
        r#"<toast><visual><binding template="ToastGeneric">{img_xml}<text>{esc_title}</text><text>{esc_body}</text></binding></visual></toast>"#
    );
    let ps_script = format!(
        "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] > $null; \
         [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] > $null; \
         $doc = New-Object Windows.Data.Xml.Dom.XmlDocument; \
         $doc.LoadXml('{xml}'); \
         $toast = [Windows.UI.Notifications.ToastNotification]::new($doc); \
         [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{aumid}').Show($toast);",
        xml = xml.replace('\'', "''"),
        aumid = aumid.replace('\'', "''"),
    );

    let utf16_bytes: Vec<u8> = ps_script
        .encode_utf16()
        .flat_map(|u| u.to_le_bytes())
        .collect();
    let encoded = base64::engine::general_purpose::STANDARD.encode(utf16_bytes);
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    std::process::Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            &encoded,
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

/// Posts a Windows Action Center toast notification asynchronously (with `Shell_NotifyIconW`
/// balloon fallback). Respects `RESONANT_DISABLE_TOASTS` and `#[cfg(test)]`.
pub fn send_windows_toast(title: &str, body: &str, icon_path: Option<&Path>) {
    let clean_msg = body.trim().to_string();
    if clean_msg.is_empty() || cfg!(test) || std::env::var_os("RESONANT_DISABLE_TOASTS").is_some()
    {
        return;
    }
    let clean_title = if title.trim().is_empty() {
        "Resonant".to_string()
    } else {
        title.trim().to_string()
    };
    let icon_owned = icon_path.map(PathBuf::from);
    let aumid = ensure_toast_aumid(icon_owned.as_deref());

    let _ = std::thread::Builder::new()
        .name("resonant-toast".to_string())
        .spawn(move || {
            if !try_send_winrt_toast(aumid, &clean_title, &clean_msg, icon_owned.as_deref()) {
                let _ = send_windows_notification(&clean_title, &clean_msg);
            }
        });
}

/// Posts a Windows notification balloon via `Shell_NotifyIconW` on a short-lived worker thread.
pub fn send_windows_notification(title: &str, message: &str) -> anyhow::Result<()> {
    let clean_msg = message.trim();
    anyhow::ensure!(!clean_msg.is_empty(), "Notification message cannot be empty");
    let clean_title = if title.trim().is_empty() {
        "Resonant".to_string()
    } else {
        title.trim().to_string()
    };
    let msg_owned = clean_msg.to_string();

    let (tx, rx) = std::sync::mpsc::sync_channel::<bool>(1);
    std::thread::Builder::new()
        .name("resonant-notify".to_string())
        .spawn(move || {
            let hwnd = unsafe {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    w!("Static"),
                    w!("ResonantNotify"),
                    WINDOW_STYLE(0),
                    0,
                    0,
                    0,
                    0,
                    Some(HWND_MESSAGE),
                    None,
                    None,
                    None,
                )
            };
            let Ok(hwnd) = hwnd else {
                let _ = tx.send(false);
                return;
            };
            static NEXT_UID: std::sync::atomic::AtomicU32 =
                std::sync::atomic::AtomicU32::new(7000);
            let uid = NEXT_UID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);

            let mut nid: NOTIFYICONDATAW = unsafe { std::mem::zeroed() };
            nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
            nid.hWnd = hwnd;
            nid.uID = uid;
            nid.uFlags = NIF_INFO | NIF_TIP;
            nid.dwInfoFlags = NIIF_INFO;
            encode_wide_fixed("Resonant", &mut nid.szTip);
            encode_wide_fixed(&clean_title, &mut nid.szInfoTitle);
            encode_wide_fixed(&msg_owned, &mut nid.szInfo);

            let added = unsafe { Shell_NotifyIconW(NIM_ADD, &nid) }.as_bool();
            let _ = tx.send(added);
            if added {
                std::thread::sleep(std::time::Duration::from_secs(4));
                unsafe {
                    let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
                }
            }
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
        })?;

    let ok = rx.recv().unwrap_or(false);
    anyhow::ensure!(ok, "Shell_NotifyIconW failed to display notification");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn open_url_rejects_dangerous_schemes() {
        assert!(open_url("file:///C:/Windows/System32/cmd.exe").is_err());
        assert!(open_url("javascript:alert(1)").is_err());
        assert!(open_url("cmd.exe /c calc").is_err());
    }

    #[test]
    fn validate_app_target_allows_known_apps_and_rejects_injection() {
        assert_eq!(validate_app_target("VS Code").unwrap(), "code");
        assert_eq!(validate_app_target("notepad").unwrap(), "notepad.exe");
        assert_eq!(validate_app_target("mytool.exe").unwrap(), "mytool.exe");
        assert!(validate_app_target("").is_err());
        assert!(validate_app_target("notepad.exe & calc.exe").is_err());
        assert!(validate_app_target(r"C:\Windows\System32\cmd.exe").is_err());
    }

    #[test]
    fn escape_toast_xml_escapes_special_chars() {
        assert_eq!(
            escape_toast_xml("Q&A <Team> \"Sync\" '1:1'\u{0007}"),
            "Q&amp;A &lt;Team&gt; &quot;Sync&quot; &apos;1:1&apos;"
        );
    }
}
