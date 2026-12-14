//! Windows session lock/unlock/disconnect/connect (`WM_WTSSESSION_CHANGE`) and
//! sleep/wake (`WM_POWERBROADCAST`) event decoding and notification registration.

use std::ffi::c_void;
use std::mem::size_of;

use windows::core::PWSTR;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::RemoteDesktop::{
    NOTIFY_FOR_THIS_SESSION, WTSActive, WTSConnectState, WTSConnected, WTSFreeMemory,
    WTSQuerySessionInformationW, WTSRegisterSessionNotification, WTSSessionInfoEx,
    WTSUnRegisterSessionNotification, WTSINFOEXW, WTS_CONNECTSTATE_CLASS,
    WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTS_SESSIONSTATE_LOCK,
};
use windows::Win32::UI::WindowsAndMessaging::{
    PBT_APMRESUMEAUTOMATIC, PBT_APMRESUMESUSPEND, PBT_APMSUSPEND, WTS_CONSOLE_CONNECT,
    WTS_CONSOLE_DISCONNECT, WTS_REMOTE_CONNECT, WTS_REMOTE_DISCONNECT, WTS_SESSION_LOCK,
    WTS_SESSION_UNLOCK,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionPowerEvent {
    SessionLocked,
    SessionUnlocked,
    ConsoleDisconnected,
    ConsoleConnected,
    RemoteDisconnected,
    RemoteConnected,
    SystemSuspend,
    SystemResume,
}

/// Decodes `WM_WTSSESSION_CHANGE` `wParam` codes into [`SessionPowerEvent`].
pub fn parse_wts_session_change(wparam: usize) -> Option<SessionPowerEvent> {
    match wparam as u32 {
        WTS_SESSION_LOCK => Some(SessionPowerEvent::SessionLocked),
        WTS_SESSION_UNLOCK => Some(SessionPowerEvent::SessionUnlocked),
        WTS_CONSOLE_DISCONNECT => Some(SessionPowerEvent::ConsoleDisconnected),
        WTS_CONSOLE_CONNECT => Some(SessionPowerEvent::ConsoleConnected),
        WTS_REMOTE_DISCONNECT => Some(SessionPowerEvent::RemoteDisconnected),
        WTS_REMOTE_CONNECT => Some(SessionPowerEvent::RemoteConnected),
        _ => None,
    }
}

/// Decodes `WM_POWERBROADCAST` `wParam` codes into [`SessionPowerEvent`].
pub fn parse_power_broadcast(wparam: usize) -> Option<SessionPowerEvent> {
    match wparam as u32 {
        PBT_APMSUSPEND => Some(SessionPowerEvent::SystemSuspend),
        PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND => Some(SessionPowerEvent::SystemResume),
        _ => None,
    }
}

/// Registers `hwnd_raw` to receive `WM_WTSSESSION_CHANGE` notifications for its session.
pub fn register_session_notifications(hwnd_raw: isize) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe { WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION).is_ok() }
}

/// Unregisters `WM_WTSSESSION_CHANGE` notifications on window destruction.
pub fn unregister_session_notifications(hwnd_raw: isize) {
    if hwnd_raw == 0 {
        return;
    }
    let hwnd = HWND(hwnd_raw as *mut c_void);
    unsafe {
        let _ = WTSUnRegisterSessionNotification(hwnd);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SessionStateSnapshot {
    pub is_locked: bool,
    pub is_disconnected: bool,
}

/// Decodes raw WTS session state (`WTS_CONNECTSTATE_CLASS` + optional `WTSINFOEX_LEVEL1_W.SessionFlags`)
/// into lock and disconnect admission flags. Only an explicit `WTS_SESSIONSTATE_LOCK` counts as
/// locked: Windows can report the state as unknown, and that must not disable dictation.
pub fn decode_session_state(connect_state: i32, session_flags: Option<u32>) -> SessionStateSnapshot {
    let is_disconnected = connect_state != WTSActive.0 && connect_state != WTSConnected.0;
    let is_locked = session_flags == Some(WTS_SESSIONSTATE_LOCK);
    SessionStateSnapshot {
        is_locked,
        is_disconnected,
    }
}

struct WtsBufferGuard(*mut c_void);

impl Drop for WtsBufferGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { WTSFreeMemory(self.0) };
        }
    }
}

/// Queries Windows Terminal Services for the current session's lock and connect state so
/// capture admission starts synchronized even when the app launches while already locked.
pub fn query_current_session_state() -> Option<SessionStateSnapshot> {
    let mut ex_buf = PWSTR::null();
    let mut ex_bytes: u32 = 0;
    if unsafe {
        WTSQuerySessionInformationW(
            Some(WTS_CURRENT_SERVER_HANDLE),
            WTS_CURRENT_SESSION,
            WTSSessionInfoEx,
            &mut ex_buf,
            &mut ex_bytes,
        )
    }
    .is_ok()
    {
        let _guard = WtsBufferGuard(ex_buf.0 as *mut c_void);
        if !ex_buf.0.is_null() && ex_bytes as usize >= size_of::<WTSINFOEXW>() {
            let info = unsafe { std::ptr::read_unaligned(ex_buf.0 as *const WTSINFOEXW) };
            if info.Level == 1 {
                let l1 = unsafe { info.Data.WTSInfoExLevel1 };
                return Some(decode_session_state(
                    l1.SessionState.0,
                    Some(l1.SessionFlags as u32),
                ));
            }
        }
    }

    let mut st_buf = PWSTR::null();
    let mut st_bytes: u32 = 0;
    if unsafe {
        WTSQuerySessionInformationW(
            Some(WTS_CURRENT_SERVER_HANDLE),
            WTS_CURRENT_SESSION,
            WTSConnectState,
            &mut st_buf,
            &mut st_bytes,
        )
    }
    .is_ok()
    {
        let _guard = WtsBufferGuard(st_buf.0 as *mut c_void);
        if !st_buf.0.is_null() && st_bytes as usize >= size_of::<WTS_CONNECTSTATE_CLASS>() {
            let state =
                unsafe { std::ptr::read_unaligned(st_buf.0 as *const WTS_CONNECTSTATE_CLASS) };
            return Some(decode_session_state(state.0, None));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::System::RemoteDesktop::{
        WTSDisconnected, WTS_SESSIONSTATE_UNKNOWN, WTS_SESSIONSTATE_UNLOCK,
    };

    #[test]
    fn decodes_all_relevant_wts_session_events() {
        assert_eq!(
            parse_wts_session_change(WTS_SESSION_LOCK as usize),
            Some(SessionPowerEvent::SessionLocked)
        );
        assert_eq!(
            parse_wts_session_change(WTS_SESSION_UNLOCK as usize),
            Some(SessionPowerEvent::SessionUnlocked)
        );
        assert_eq!(
            parse_wts_session_change(WTS_CONSOLE_DISCONNECT as usize),
            Some(SessionPowerEvent::ConsoleDisconnected)
        );
        assert_eq!(
            parse_wts_session_change(WTS_CONSOLE_CONNECT as usize),
            Some(SessionPowerEvent::ConsoleConnected)
        );
        assert_eq!(
            parse_wts_session_change(WTS_REMOTE_DISCONNECT as usize),
            Some(SessionPowerEvent::RemoteDisconnected)
        );
        assert_eq!(
            parse_wts_session_change(WTS_REMOTE_CONNECT as usize),
            Some(SessionPowerEvent::RemoteConnected)
        );
        // Unrelated WTS events like logon/logoff/remote control are ignored cleanly.
        assert_eq!(parse_wts_session_change(0x5), None);
        assert_eq!(parse_wts_session_change(0x999), None);
    }

    #[test]
    fn decodes_power_broadcast_suspend_and_resume() {
        assert_eq!(
            parse_power_broadcast(PBT_APMSUSPEND as usize),
            Some(SessionPowerEvent::SystemSuspend)
        );
        assert_eq!(
            parse_power_broadcast(PBT_APMRESUMEAUTOMATIC as usize),
            Some(SessionPowerEvent::SystemResume)
        );
        assert_eq!(
            parse_power_broadcast(PBT_APMRESUMESUSPEND as usize),
            Some(SessionPowerEvent::SystemResume)
        );
        // Battery/power-setting broadcasts are ignored cleanly.
        assert_eq!(parse_power_broadcast(0x000A), None);
    }

    #[test]
    fn null_hwnd_registration_is_safe() {
        assert!(!register_session_notifications(0));
        unregister_session_notifications(0);
    }

    #[test]
    fn decodes_initial_session_state_variants() {
        assert_eq!(
            decode_session_state(WTSActive.0, Some(WTS_SESSIONSTATE_UNLOCK)),
            SessionStateSnapshot {
                is_locked: false,
                is_disconnected: false,
            }
        );
        assert_eq!(
            decode_session_state(WTSActive.0, Some(WTS_SESSIONSTATE_LOCK)),
            SessionStateSnapshot {
                is_locked: true,
                is_disconnected: false,
            }
        );
        assert_eq!(
            decode_session_state(WTSDisconnected.0, Some(WTS_SESSIONSTATE_UNLOCK)),
            SessionStateSnapshot {
                is_locked: false,
                is_disconnected: true,
            }
        );
        assert_eq!(
            decode_session_state(WTSConnected.0, Some(WTS_SESSIONSTATE_LOCK)),
            SessionStateSnapshot {
                is_locked: true,
                is_disconnected: false,
            }
        );
        assert_eq!(
            decode_session_state(WTSActive.0, Some(WTS_SESSIONSTATE_UNKNOWN)),
            SessionStateSnapshot {
                is_locked: false,
                is_disconnected: false,
            }
        );
        assert_eq!(
            decode_session_state(WTSActive.0, None),
            SessionStateSnapshot {
                is_locked: false,
                is_disconnected: false,
            }
        );
    }
}
