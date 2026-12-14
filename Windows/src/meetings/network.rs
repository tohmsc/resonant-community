//! Network connectivity and interface change monitoring for Windows meetings.
//!
//! Mirrors macOS `MeetingNetworkDropMonitor` (`NWPathMonitor`): detects internet loss
//! and default-route interface swaps (e.g. Wi-Fi <-> Ethernet / VPN reconnect) so
//! `evaluate_windows_auto_stop_v2` can hold a pending auto-stop for 60s instead of
//! prematurely ending a call during a transient blip.

use std::ffi::c_void;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::Notify;
use windows::Win32::Foundation::{HANDLE, NO_ERROR};
use windows::Win32::NetworkManagement::IpHelper::{
    CancelMibChangeNotify2, GetBestInterface, GetNetworkConnectivityHint,
    NotifyNetworkConnectivityHintChange,
};
use windows::Win32::Networking::WinSock::{
    NL_NETWORK_CONNECTIVITY_HINT, NL_NETWORK_CONNECTIVITY_LEVEL_HINT,
    NetworkConnectivityLevelHintConstrainedInternetAccess, NetworkConnectivityLevelHintHidden,
    NetworkConnectivityLevelHintInternetAccess, NetworkConnectivityLevelHintLocalAccess,
    NetworkConnectivityLevelHintNone, NetworkConnectivityLevelHintUnknown,
};

/// Window during which a recent network drop or interface transition holds auto-stop
/// (matches macOS `hadRecentNetworkDrop(within: 15)`).
pub const NETWORK_DROP_HOLD_WINDOW: Duration = Duration::from_secs(15);

/// Pure state machine tracking connectivity transitions and default-route changes.
#[derive(Debug, Default, Clone)]
pub struct NetworkDropTracker {
    has_initial_connectivity: bool,
    was_satisfied: bool,
    is_network_unavailable: bool,
    last_interface_index: Option<u32>,
    last_network_drop_at: Option<Instant>,
}

impl NetworkDropTracker {
    /// Applies a connectivity-availability transition. Returns `true` when this update
    /// transitions the system into an unavailable or newly dropped state that should wake
    /// the meeting loop immediately.
    pub fn apply_connectivity_update(&mut self, satisfied: bool, now: Instant) -> bool {
        self.apply_connectivity_level(satisfied, satisfied, now)
    }

    /// Like [`Self::apply_connectivity_update`], but separates "has internet" (drives the
    /// 15s drop window on an Internet -> Local/Constrained/None downgrade) from "has any
    /// network" (drives the open-ended unavailable hold). Windows reports `LocalAccess`
    /// indefinitely on networks where the NCSI probe is blocked (corporate proxies,
    /// captive portals), and macOS `NWPath` still reports those as `.satisfied`, so only a
    /// true `None` level should hold auto-stop for as long as it lasts.
    pub fn apply_connectivity_level(
        &mut self,
        satisfied: bool,
        reachable: bool,
        now: Instant,
    ) -> bool {
        self.is_network_unavailable = !reachable;
        if !self.has_initial_connectivity {
            self.has_initial_connectivity = true;
            self.was_satisfied = satisfied;
            return !reachable;
        }

        let dropped = self.was_satisfied && !satisfied;
        if dropped {
            self.last_network_drop_at = Some(now);
        }
        self.was_satisfied = satisfied;
        dropped
    }

    /// Applies the current best IPv4 route interface index. Mirrors macOS's
    /// `interfaceNames != lastInterfaceNames` check while satisfied so Wi-Fi/VPN switches
    /// also count as a recent connection glitch. Returns `true` if a drop was recorded.
    pub fn apply_interface_update(&mut self, interface_index: Option<u32>, now: Instant) -> bool {
        let current_satisfied = !self.is_network_unavailable;
        match (self.last_interface_index, interface_index) {
            (None, Some(idx)) => {
                self.last_interface_index = Some(idx);
                false
            }
            (Some(prev), Some(curr)) if prev != curr => {
                self.last_interface_index = Some(curr);
                if current_satisfied {
                    self.last_network_drop_at = Some(now);
                    true
                } else {
                    false
                }
            }
            (Some(_), None) => {
                self.last_interface_index = None;
                if current_satisfied {
                    self.last_network_drop_at = Some(now);
                    true
                } else {
                    false
                }
            }
            _ => false,
        }
    }

    /// Returns true while connectivity is currently unavailable or transitioned within `window`.
    pub fn had_recent_network_drop(&self, window: Duration, now: Instant) -> bool {
        if self.is_network_unavailable {
            return true;
        }
        self.last_network_drop_at
            .is_some_and(|t| now >= t && now.duration_since(t) <= window)
    }

    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// Forgets the default-route baseline without recording a drop, so the next
    /// [`Self::apply_interface_update`] (the first probe of the next meeting) re-baselines
    /// instead of reporting a stale route change that happened between meetings.
    pub fn clear_interface_baseline(&mut self) {
        self.last_interface_index = None;
    }
}

/// Maps Windows `NL_NETWORK_CONNECTIVITY_LEVEL_HINT` to `Some(true)` (internet),
/// `Some(false)` (unavailable/local/constrained), or `None` (unknown/hidden).
pub fn connectivity_level_to_satisfied(level: NL_NETWORK_CONNECTIVITY_LEVEL_HINT) -> Option<bool> {
    if level == NetworkConnectivityLevelHintInternetAccess {
        Some(true)
    } else if level == NetworkConnectivityLevelHintNone
        || level == NetworkConnectivityLevelHintLocalAccess
        || level == NetworkConnectivityLevelHintConstrainedInternetAccess
    {
        Some(false)
    } else if level == NetworkConnectivityLevelHintUnknown
        || level == NetworkConnectivityLevelHintHidden
    {
        None
    } else {
        None
    }
}

/// Maps a connectivity level to `(internet, any_network)`; `None` for unknown/hidden.
pub fn connectivity_level_to_state(level: NL_NETWORK_CONNECTIVITY_LEVEL_HINT) -> Option<(bool, bool)> {
    let satisfied = connectivity_level_to_satisfied(level)?;
    Some((satisfied, level != NetworkConnectivityLevelHintNone))
}

/// Queries the local routing table (no network I/O) for the current best IPv4 interface index.
pub fn query_best_ipv4_interface_index() -> Option<u32> {
    let mut if_index: u32 = 0;
    let dest_addr = u32::from_ne_bytes([1, 1, 1, 1]);
    let ret = unsafe { GetBestInterface(dest_addr, &mut if_index) };
    if ret == NO_ERROR.0 && if_index != 0 {
        Some(if_index)
    } else {
        None
    }
}

/// Queries the current system connectivity hint without waiting for a push callback.
pub fn query_current_connectivity_state() -> Option<(bool, bool)> {
    let mut hint = NL_NETWORK_CONNECTIVITY_HINT::default();
    let err = unsafe { GetNetworkConnectivityHint(&mut hint) };
    if err == NO_ERROR {
        connectivity_level_to_state(hint.ConnectivityLevel)
    } else {
        None
    }
}

struct NetworkCallbackContext {
    tracker: Mutex<NetworkDropTracker>,
    wake_notify: Option<Arc<Notify>>,
}

unsafe extern "system" fn connectivity_hint_callback(
    caller_context: *const c_void,
    hint: NL_NETWORK_CONNECTIVITY_HINT,
) {
    if caller_context.is_null() {
        return;
    }
    // SAFETY: `caller_context` is an `Arc<NetworkCallbackContext>` kept alive until
    // after `CancelMibChangeNotify2` returns in `WindowsNetworkDropMonitor::drop`.
    // Never call iphlpapi APIs inside this callback (MSDN deadlock restriction).
    let ctx = unsafe { &*(caller_context as *const NetworkCallbackContext) };
    let Some((satisfied, reachable)) = connectivity_level_to_state(hint.ConnectivityLevel) else {
        return;
    };
    let should_wake = if let Ok(mut tracker) = ctx.tracker.lock() {
        tracker.apply_connectivity_level(satisfied, reachable, Instant::now())
    } else {
        false
    };
    if should_wake {
        if let Some(notify) = ctx.wake_notify.as_ref() {
            notify.notify_one();
        }
    }
}

/// Lightweight `Send + Sync` poller handle used inside `spawn_blocking` probes.
#[derive(Clone)]
pub struct WindowsNetworkDropPoller {
    ctx: Arc<NetworkCallbackContext>,
    has_push_callback: bool,
}

impl WindowsNetworkDropPoller {
    /// Checks for default-route interface changes and (only when push registration failed)
    /// falls back to polling `GetNetworkConnectivityHint`.
    pub fn observe_interface_and_fallback_poll(&self, now: Instant) {
        let if_index = query_best_ipv4_interface_index();
        let fallback_satisfied = if self.has_push_callback {
            None
        } else {
            query_current_connectivity_state()
        };
        if let Ok(mut tracker) = self.ctx.tracker.lock() {
            tracker.apply_interface_update(if_index, now);
            if let Some((sat, reachable)) = fallback_satisfied {
                tracker.apply_connectivity_level(sat, reachable, now);
            }
        }
    }
}

/// Push-driven Windows network drop monitor backed by `NotifyNetworkConnectivityHintChange`.
pub struct WindowsNetworkDropMonitor {
    ctx: Arc<NetworkCallbackContext>,
    // Stored as `usize` so the monitor remains `Send + Sync` across `.await` points.
    notify_handle: usize,
    raw_ctx_ptr: usize,
}

impl WindowsNetworkDropMonitor {
    /// Starts observing connectivity hint transitions, optionally waking `wake_notify`
    /// whenever connectivity drops so an active auto-stop countdown extends promptly.
    pub fn start(wake_notify: Option<Arc<Notify>>) -> Self {
        let mut initial_tracker = NetworkDropTracker::default();
        initial_tracker.apply_interface_update(query_best_ipv4_interface_index(), Instant::now());

        let ctx = Arc::new(NetworkCallbackContext {
            tracker: Mutex::new(initial_tracker),
            wake_notify,
        });

        let raw_ptr = Arc::into_raw(Arc::clone(&ctx)) as usize;
        let mut handle = HANDLE::default();
        let status = unsafe {
            NotifyNetworkConnectivityHintChange(
                Some(connectivity_hint_callback),
                Some(raw_ptr as *const c_void),
                1,
                &mut handle,
            )
        };

        if status == NO_ERROR && !handle.is_invalid() {
            Self {
                ctx,
                notify_handle: handle.0 as usize,
                raw_ctx_ptr: raw_ptr,
            }
        } else {
            // Reclaim the leaked Arc clone immediately if registration failed.
            unsafe {
                drop(Arc::from_raw(raw_ptr as *const NetworkCallbackContext));
            }
            if let Some((sat, reachable)) = query_current_connectivity_state() {
                if let Ok(mut tracker) = ctx.tracker.lock() {
                    tracker.apply_connectivity_level(sat, reachable, Instant::now());
                }
            }
            Self {
                ctx,
                notify_handle: 0,
                raw_ctx_ptr: 0,
            }
        }
    }

    pub fn poller(&self) -> WindowsNetworkDropPoller {
        WindowsNetworkDropPoller {
            ctx: Arc::clone(&self.ctx),
            has_push_callback: self.notify_handle != 0,
        }
    }

    /// Drops the default-route baseline while no meeting is being evaluated (no syscall).
    pub fn clear_interface_baseline(&self) {
        if let Ok(mut tracker) = self.ctx.tracker.lock() {
            tracker.clear_interface_baseline();
        }
    }

    pub fn had_recent_network_drop(&self, window: Duration, now: Instant) -> bool {
        self.ctx
            .tracker
            .lock()
            .map(|t| t.had_recent_network_drop(window, now))
            .unwrap_or(false)
    }
}

impl Drop for WindowsNetworkDropMonitor {
    fn drop(&mut self) {
        // Cancel the notification FIRST so MSDN guarantees all in-flight callbacks
        // finish before we reclaim `raw_ctx_ptr`.
        if self.notify_handle != 0 {
            unsafe {
                let _ = CancelMibChangeNotify2(HANDLE(self.notify_handle as *mut c_void));
            }
            self.notify_handle = 0;
        }
        if self.raw_ctx_ptr != 0 {
            unsafe {
                drop(Arc::from_raw(self.raw_ctx_ptr as *const NetworkCallbackContext));
            }
            self.raw_ctx_ptr = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connectivity_drop_and_recovery_respect_window() {
        let t0 = Instant::now();
        let mut tracker = NetworkDropTracker::default();

        // Initial online state does not count as a drop.
        assert!(!tracker.apply_connectivity_update(true, t0));
        assert!(!tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t0));

        // Transition online -> offline triggers drop and holds while offline.
        let t1 = t0 + Duration::from_secs(10);
        assert!(tracker.apply_connectivity_update(false, t1));
        assert!(tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t1));
        assert!(tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t1 + Duration::from_secs(40)
        ));

        // Recovery keeps drop active for 15s from drop timestamp, then expires.
        let t2 = t1 + Duration::from_secs(5);
        assert!(!tracker.apply_connectivity_update(true, t2));
        assert!(tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t1 + Duration::from_secs(15)
        ));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t1 + Duration::from_secs(16)
        ));
    }

    #[test]
    fn initial_offline_state_holds_until_recovered() {
        let t0 = Instant::now();
        let mut tracker = NetworkDropTracker::default();

        assert!(tracker.apply_connectivity_update(false, t0));
        assert!(tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t0));

        // Initial offline never sets `last_network_drop_at`, so once online it clears cleanly.
        let t1 = t0 + Duration::from_secs(3);
        assert!(!tracker.apply_connectivity_update(true, t1));
        assert!(!tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t1));
    }

    #[test]
    fn interface_switch_and_route_loss_trigger_hold_while_online() {
        let t0 = Instant::now();
        let mut tracker = NetworkDropTracker::default();
        tracker.apply_connectivity_update(true, t0);

        // Initial route discovery does not trigger drop.
        assert!(!tracker.apply_interface_update(Some(5), t0));
        assert!(!tracker.apply_interface_update(Some(5), t0 + Duration::from_secs(1)));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t0 + Duration::from_secs(1)
        ));

        // Switching interface (e.g. Wi-Fi -> Ethernet / VPN) sets 15s drop window.
        let t_switch = t0 + Duration::from_secs(5);
        assert!(tracker.apply_interface_update(Some(9), t_switch));
        assert!(tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t_switch + Duration::from_secs(14)
        ));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t_switch + Duration::from_secs(16)
        ));

        // Default route disappearance while connectivity hint still reports satisfied also triggers drop.
        let t_lost = t_switch + Duration::from_secs(20);
        assert!(tracker.apply_interface_update(None, t_lost));
        assert!(tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t_lost));
        // Recovering route clears nothing spuriously; no false drop on None -> Some.
        assert!(!tracker.apply_interface_update(Some(9), t_lost + Duration::from_secs(18)));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t_lost + Duration::from_secs(18)
        ));

        // Interface updates while already offline do not invent a fresh post-recovery drop timestamp.
        let t_off = t_lost + Duration::from_secs(30);
        tracker.apply_connectivity_update(false, t_off);
        assert!(!tracker.apply_interface_update(Some(12), t_off + Duration::from_secs(20)));
        assert!(!tracker.apply_connectivity_update(true, t_off + Duration::from_secs(25)));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t_off + Duration::from_secs(25)
        ));
    }

    #[test]
    fn clearing_interface_baseline_rebaselines_without_a_drop() {
        let t0 = Instant::now();
        let mut tracker = NetworkDropTracker::default();
        tracker.apply_connectivity_update(true, t0);
        assert!(!tracker.apply_interface_update(Some(7), t0));
        // Between meetings the route changes; the baseline is cleared instead of tracked.
        tracker.clear_interface_baseline();
        let t1 = t0 + Duration::from_secs(600);
        assert!(!tracker.apply_interface_update(Some(9), t1));
        assert!(!tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t1));
        // A real switch during the meeting still counts.
        assert!(tracker.apply_interface_update(Some(11), t1 + Duration::from_secs(5)));
    }

    #[test]
    fn local_only_network_does_not_hold_forever() {
        let t0 = Instant::now();
        let mut tracker = NetworkDropTracker::default();

        // NCSI-blocked corporate network: starts and stays on LocalAccess. No hold.
        assert!(!tracker.apply_connectivity_level(false, true, t0));
        assert!(!tracker.had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, t0));

        // Internet -> Local downgrade is a drop, but the hold expires after the window.
        let t1 = t0 + Duration::from_secs(5);
        tracker.apply_connectivity_level(true, true, t1);
        let t2 = t1 + Duration::from_secs(5);
        assert!(tracker.apply_connectivity_level(false, true, t2));
        assert!(tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t2 + Duration::from_secs(15)
        ));
        assert!(!tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t2 + Duration::from_secs(16)
        ));

        // No network at all holds for as long as it lasts.
        let t3 = t2 + Duration::from_secs(60);
        tracker.apply_connectivity_level(false, false, t3);
        assert!(tracker.had_recent_network_drop(
            NETWORK_DROP_HOLD_WINDOW,
            t3 + Duration::from_secs(120)
        ));
        assert_eq!(
            connectivity_level_to_state(NetworkConnectivityLevelHintLocalAccess),
            Some((false, true))
        );
        assert_eq!(
            connectivity_level_to_state(NetworkConnectivityLevelHintNone),
            Some((false, false))
        );
    }

    #[test]
    fn connectivity_level_mapping_handles_all_variants() {
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintInternetAccess),
            Some(true)
        );
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintNone),
            Some(false)
        );
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintLocalAccess),
            Some(false)
        );
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintConstrainedInternetAccess),
            Some(false)
        );
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintUnknown),
            None
        );
        assert_eq!(
            connectivity_level_to_satisfied(NetworkConnectivityLevelHintHidden),
            None
        );
    }
}
