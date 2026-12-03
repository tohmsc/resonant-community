use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use windows::Win32::Foundation::{CloseHandle, ERROR_ALREADY_EXISTS, GetLastError, HANDLE, LPARAM, WPARAM};
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::WindowsAndMessaging::{
    FindWindowW, IsIconic, PostMessageW, RegisterWindowMessageW, SetForegroundWindow, ShowWindow,
    SW_RESTORE, SW_SHOW,
};
use windows::core::PCWSTR;

const SHOW_MAIN_WINDOW_MSG: &str = "ResonantWindowsShowMainWindow";

pub fn to_wide(value: &str) -> Vec<u16> {
    OsStr::new(value).encode_wide().chain(Some(0)).collect()
}

pub fn show_window_message_id() -> u32 {
    let wide = to_wide(SHOW_MAIN_WINDOW_MSG);
    unsafe { RegisterWindowMessageW(PCWSTR(wide.as_ptr())) }
}

/// Ensures only one interactive GUI instance runs at a time per data environment.
pub struct SingleInstanceGuard {
    handle: HANDLE,
    already_running: bool,
}

unsafe impl Send for SingleInstanceGuard {}
unsafe impl Sync for SingleInstanceGuard {}

impl SingleInstanceGuard {
    pub fn acquire(mutex_name: &str) -> anyhow::Result<Self> {
        let wide = to_wide(mutex_name);
        let handle = unsafe { CreateMutexW(None, false, PCWSTR(wide.as_ptr())) }?;
        let last_err = unsafe { GetLastError() };
        Ok(Self {
            handle,
            already_running: last_err == ERROR_ALREADY_EXISTS,
        })
    }

    pub fn is_primary(&self) -> bool {
        !self.already_running
    }
}

impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        if !self.handle.is_invalid() {
            unsafe {
                let _ = CloseHandle(self.handle);
            }
        }
    }
}

/// Brings an existing Resonant main window to the foreground if found by window title.
pub fn notify_existing_instance(window_title: &str) -> bool {
    let title_wide = to_wide(window_title);
    let hwnd = unsafe { FindWindowW(PCWSTR::null(), PCWSTR(title_wide.as_ptr())) };
    let Ok(hwnd) = hwnd else {
        return false;
    };
    if hwnd.is_invalid() {
        return false;
    }

    let msg = show_window_message_id();
    unsafe {
        if msg != 0 {
            let _ = PostMessageW(Some(hwnd), msg, WPARAM(0), LPARAM(0));
        }
        if IsIconic(hwnd).as_bool() {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        } else {
            let _ = ShowWindow(hwnd, SW_SHOW);
        }
        let _ = SetForegroundWindow(hwnd);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unique_mutex_reports_primary_then_secondary() {
        let name = format!("Local\\ResonantTest_{}", uuid::Uuid::new_v4());
        let primary = SingleInstanceGuard::acquire(&name).expect("primary mutex");
        assert!(primary.is_primary());

        let secondary = SingleInstanceGuard::acquire(&name).expect("secondary mutex");
        assert!(!secondary.is_primary());
    }

    #[test]
    fn registered_window_message_is_non_zero() {
        assert_ne!(show_window_message_id(), 0);
    }
}
