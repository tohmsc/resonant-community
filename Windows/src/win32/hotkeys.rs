use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, RwLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use windows::Win32::Foundation::{HINSTANCE, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    VK_CAPITAL, VK_CONTROL, VK_ESCAPE, VK_F13, VK_F14, VK_F15, VK_F16, VK_F17, VK_F18, VK_F19,
    VK_F20, VK_F21, VK_F22, VK_F23, VK_F24, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_MENU,
    VK_RCONTROL, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SHIFT, VK_SPACE,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, DispatchMessageW, GetMessageW, KillTimer, PostThreadMessageW, SetTimer,
    SetWindowsHookExW, TranslateMessage, UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, MSG,
    WH_KEYBOARD_LL, WM_APP, WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP, WM_TIMER,
};

const SCAN_ALTGR_SYNTHETIC_LCTRL: u32 = 0x21D;
pub const DOUBLE_TAP_MIN_GAP_MS: u64 = 25;
pub const DOUBLE_TAP_MAX_GAP_MS: u64 = 380;
pub const RECENT_TYPING_SPACE_WINDOW_MS: u64 = 350;
pub const LOCK_CHORD_GRACE_MS: u64 = 250;
const TIMER_BOUNCE_CHECK_ID: usize = 1;
const WM_APP_ARM_BOUNCE_TIMER: u32 = WM_APP + 10;
const LLKHF_INJECTED_FLAG: u32 = 0x0000_0010;

static TYPING_EPOCH: OnceLock<Instant> = OnceLock::new();
/// Monotonic milliseconds (+1 sentinel so `0` means no physical key recorded yet).
static LAST_PHYSICAL_TYPING_MS: AtomicU64 = AtomicU64::new(0);

fn typing_now_ms() -> u64 {
    let epoch = TYPING_EPOCH.get_or_init(Instant::now);
    (epoch.elapsed().as_millis() as u64).saturating_add(1)
}

fn is_modifier_or_function_trigger_vk(vk: u32) -> bool {
    vk == VK_SHIFT.0 as u32
        || vk == VK_LSHIFT.0 as u32
        || vk == VK_RSHIFT.0 as u32
        || vk == VK_CONTROL.0 as u32
        || vk == VK_LCONTROL.0 as u32
        || vk == VK_RCONTROL.0 as u32
        || vk == VK_MENU.0 as u32
        || vk == VK_LMENU.0 as u32
        || vk == VK_RMENU.0 as u32
        || vk == VK_LWIN.0 as u32
        || vk == VK_RWIN.0 as u32
        || vk == VK_CAPITAL.0 as u32
        || (VK_F13.0 as u32..=VK_F24.0 as u32).contains(&vk)
}

fn record_physical_key_event(vk: u32, key_is_down: bool, is_injected: bool) {
    if key_is_down && !is_injected && !is_modifier_or_function_trigger_vk(vk) {
        LAST_PHYSICAL_TYPING_MS.store(typing_now_ms(), Ordering::Release);
    }
}

/// Returns the monotonic millisecond timestamp of the last non-injected physical keydown (0 if none).
pub fn last_physical_key_ms() -> u64 {
    LAST_PHYSICAL_TYPING_MS.load(Ordering::Acquire)
}

/// Returns `true` if a physical non-modifier keydown occurred within `window_ms` (lock-free).
pub fn is_user_actively_typing(window_ms: u64) -> bool {
    let last = LAST_PHYSICAL_TYPING_MS.load(Ordering::Acquire);
    if last == 0 {
        return false;
    }
    let now = typing_now_ms();
    now.saturating_sub(last) <= window_ms
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HotkeyTrigger {
    Fn,
    RightOption,
    LeftOption,
    RightControl,
    LeftControl,
    RightShift,
    ControlOption,
    FnControl,
    RightCommand,
    ControlCommand,
    OptionCommand,
    OptionSpace,
    CommandShift,
    ControlShift,
    CommandSpace,
    CtrlShiftSpace,
    CapsLock,
    F13,
    F14,
    F15,
    F16,
    F17,
    F18,
    F19,
    F20,
    F21,
    F22,
    F23,
    F24,
    Custom(u16),
}

/// Real-time synchronous modifier/key snapshot maintained by the WH_KEYBOARD_LL hook.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct ModifierState {
    pub lctrl: bool,
    pub rctrl: bool,
    pub lalt: bool,
    pub ralt: bool,
    pub lshift: bool,
    pub rshift: bool,
    pub lwin: bool,
    pub rwin: bool,
    pub space: bool,
    pub escape: bool,
}

impl ModifierState {
    pub fn ctrl(self) -> bool {
        self.lctrl || self.rctrl
    }
    pub fn alt(self) -> bool {
        self.lalt || self.ralt
    }
    pub fn shift(self) -> bool {
        self.lshift || self.rshift
    }
    pub fn win(self) -> bool {
        self.lwin || self.rwin
    }

    pub fn update_from_vk(&mut self, vk: u32, scan_code: u32, key_is_down: bool) {
        if vk == VK_LCONTROL.0 as u32 {
            // European AltGr (Right Alt) synthesizes a fake VK_LCONTROL with scanCode 0x21D.
            if scan_code != SCAN_ALTGR_SYNTHETIC_LCTRL {
                self.lctrl = key_is_down;
            }
        } else if vk == VK_RCONTROL.0 as u32 {
            self.rctrl = key_is_down;
        } else if vk == VK_CONTROL.0 as u32 {
            self.lctrl = key_is_down;
            self.rctrl = key_is_down;
        } else if vk == VK_LMENU.0 as u32 {
            self.lalt = key_is_down;
        } else if vk == VK_RMENU.0 as u32 {
            self.ralt = key_is_down;
        } else if vk == VK_MENU.0 as u32 {
            self.lalt = key_is_down;
            self.ralt = key_is_down;
        } else if vk == VK_LSHIFT.0 as u32 {
            self.lshift = key_is_down;
        } else if vk == VK_RSHIFT.0 as u32 {
            self.rshift = key_is_down;
        } else if vk == VK_SHIFT.0 as u32 {
            self.lshift = key_is_down;
            self.rshift = key_is_down;
        } else if vk == VK_LWIN.0 as u32 {
            self.lwin = key_is_down;
        } else if vk == VK_RWIN.0 as u32 {
            self.rwin = key_is_down;
        } else if vk == VK_SPACE.0 as u32 {
            self.space = key_is_down;
        } else if vk == VK_ESCAPE.0 as u32 {
            self.escape = key_is_down;
        }
    }
}

impl HotkeyTrigger {
    pub fn from_wire(raw: &str) -> Self {
        if let Some(code_str) = raw.strip_prefix("custom:") {
            if let Ok(vk) = code_str.parse::<u16>() {
                return Self::Custom(vk);
            }
        }
        match raw {
            "rightAlt" | "rightOption" => Self::RightOption,
            "leftAlt" | "leftOption" => Self::LeftOption,
            "rightCtrl" | "rightControl" => Self::RightControl,
            "leftCtrl" | "leftControl" => Self::LeftControl,
            "rightShift" => Self::RightShift,
            "ctrlAlt" | "controlOption" => Self::ControlOption,
            "fnControl" => Self::FnControl,
            "rightWin" | "rightCommand" => Self::RightCommand,
            "ctrlWin" | "controlCommand" => Self::ControlCommand,
            "winAlt" | "altWin" | "optionCommand" => Self::OptionCommand,
            "altSpace" | "optionSpace" => Self::OptionSpace,
            "winShift" | "commandShift" => Self::CommandShift,
            "ctrlShift" | "controlShift" => Self::ControlShift,
            "winSpace" | "commandSpace" => Self::CommandSpace,
            "ctrlShiftSpace" => Self::CtrlShiftSpace,
            "capsLock" => Self::CapsLock,
            "f13" => Self::F13,
            "f14" => Self::F14,
            "f15" => Self::F15,
            "f16" => Self::F16,
            "f17" => Self::F17,
            "f18" => Self::F18,
            "f19" => Self::F19,
            "f20" => Self::F20,
            "f21" => Self::F21,
            "f22" => Self::F22,
            "f23" => Self::F23,
            "f24" => Self::F24,
            _ => Self::Fn,
        }
    }

    pub fn is_allowed_global(self) -> bool {
        !matches!(self, Self::CapsLock)
    }

    pub fn uses_control(self) -> bool {
        matches!(
            self,
            Self::RightControl
                | Self::LeftControl
                | Self::ControlOption
                | Self::FnControl
                | Self::ControlCommand
                | Self::ControlShift
                | Self::CtrlShiftSpace
        )
    }

    pub fn uses_shift(self) -> bool {
        matches!(
            self,
            Self::RightShift | Self::CommandShift | Self::ControlShift | Self::CtrlShiftSpace
        )
    }

    pub fn uses_space(self) -> bool {
        matches!(
            self,
            Self::OptionSpace | Self::CommandSpace | Self::CtrlShiftSpace
        )
    }

    /// Evaluates whether this trigger is satisfied on the current key event + modifier state.
    pub fn matches_state(self, vk: u32, key_is_down: bool, mods: ModifierState) -> bool {
        match self {
            // Standard PC hardware keyboards have no HID-reportable Fn key: treat Right Alt as PC default.
            Self::Fn | Self::RightOption => mods.ralt || (key_is_down && vk == VK_RMENU.0 as u32),
            Self::LeftOption => mods.lalt || (key_is_down && vk == VK_LMENU.0 as u32),
            Self::RightControl => mods.rctrl || (key_is_down && vk == VK_RCONTROL.0 as u32),
            Self::LeftControl => mods.lctrl || (key_is_down && vk == VK_LCONTROL.0 as u32),
            Self::RightShift => mods.rshift || (key_is_down && vk == VK_RSHIFT.0 as u32),
            Self::RightCommand => mods.rwin || (key_is_down && vk == VK_RWIN.0 as u32),
            Self::ControlOption => mods.ctrl() && mods.alt(),
            Self::FnControl => mods.rctrl,
            Self::ControlCommand => mods.ctrl() && mods.win(),
            Self::OptionCommand => mods.alt() && mods.win(),
            Self::OptionSpace => mods.alt() && mods.space,
            Self::CommandShift => mods.win() && mods.shift(),
            Self::ControlShift => mods.ctrl() && mods.shift(),
            Self::CommandSpace => mods.win() && mods.space,
            Self::CtrlShiftSpace => mods.ctrl() && mods.shift() && mods.space,
            Self::CapsLock => key_is_down && vk == VK_CAPITAL.0 as u32,
            Self::F13 => key_is_down && vk == VK_F13.0 as u32,
            Self::F14 => key_is_down && vk == VK_F14.0 as u32,
            Self::F15 => key_is_down && vk == VK_F15.0 as u32,
            Self::F16 => key_is_down && vk == VK_F16.0 as u32,
            Self::F17 => key_is_down && vk == VK_F17.0 as u32,
            Self::F18 => key_is_down && vk == VK_F18.0 as u32,
            Self::F19 => key_is_down && vk == VK_F19.0 as u32,
            Self::F20 => key_is_down && vk == VK_F20.0 as u32,
            Self::F21 => key_is_down && vk == VK_F21.0 as u32,
            Self::F22 => key_is_down && vk == VK_F22.0 as u32,
            Self::F23 => key_is_down && vk == VK_F23.0 as u32,
            Self::F24 => key_is_down && vk == VK_F24.0 as u32,
            Self::Custom(code) => key_is_down && vk == code as u32,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HotkeyMode {
    Hold,
    Toggle,
}

impl HotkeyMode {
    pub fn from_wire(raw: &str) -> Self {
        if raw == "toggle" {
            Self::Toggle
        } else {
            Self::Hold
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureTriggerConfig {
    pub primary: HotkeyTrigger,
    pub alternates: Vec<HotkeyTrigger>,
    pub mode: HotkeyMode,
    pub hold_lock_enabled: bool,
    pub double_tap_lock_enabled: bool,
    pub has_command_shortcut: bool,
    pub has_memo_shortcut: bool,
}

impl Default for CaptureTriggerConfig {
    fn default() -> Self {
        Self {
            primary: HotkeyTrigger::Fn,
            alternates: Vec::new(),
            mode: HotkeyMode::Hold,
            hold_lock_enabled: true,
            double_tap_lock_enabled: false,
            has_command_shortcut: true,
            has_memo_shortcut: true,
        }
    }
}

impl CaptureTriggerConfig {
    pub fn memo_available(&self) -> bool {
        self.has_memo_shortcut
            && !self.primary.uses_control()
            && !self.alternates.iter().any(|t| t.uses_control())
    }

    pub fn command_available(&self) -> bool {
        self.has_command_shortcut
            && !self.primary.uses_shift()
            && !self.alternates.iter().any(|t| t.uses_shift())
    }

    pub fn uses_space(&self) -> bool {
        self.primary.uses_space() || self.alternates.iter().any(|t| t.uses_space())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureTriggerAction {
    StartDictation,
    StopDictation,
    StartMemo,
    StopMemo,
    StartOrToggleCommand,
    EndCommand,
    LockHandsFree,
    CancelDictation,
    /// Esc while a menu is open over the Glass Pill: close it and keep recording.
    CloseIndicatorMenu,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct KeyInput {
    pub trigger_down: bool,
    pub shift_down: bool,
    pub ctrl_down: bool,
    pub space_pressed: bool,
    pub space_released: bool,
    pub escape_pressed: bool,
    pub intervening_key_down: bool,
    pub non_trigger_modifier_down: bool,
}

/// Exact port of `CaptureTriggerStateMachine.swift` + Voice Memo, Spacebar lock, and Escape cancel.
#[derive(Debug, Default)]
pub struct CaptureTriggerStateMachine {
    trigger_down: bool,
    command_chord_down: bool,
    command_chord_started_command: bool,
    memo_chord_down: bool,
    memo_active: bool,
    suppress_trigger_until_released: bool,
    hold_started_at: Option<Instant>,
    pending_hold_release_at: Option<Instant>,
    last_tap_at: Option<Instant>,
    last_typing_key_at: Option<Instant>,
    bare_space_pressed_for_lock_arm: bool,
    space_chord_arm_deadline: Option<Instant>,
    locked_hands_free: bool,
    toggle_active: bool,
    recording_active: bool,
    indicator_menu_open: bool,
}

impl CaptureTriggerStateMachine {
    pub fn reset(&mut self) {
        self.trigger_down = false;
        self.command_chord_down = false;
        self.command_chord_started_command = false;
        self.memo_chord_down = false;
        self.memo_active = false;
        self.suppress_trigger_until_released = false;
        self.hold_started_at = None;
        self.pending_hold_release_at = None;
        self.last_tap_at = None;
        self.last_typing_key_at = None;
        self.bare_space_pressed_for_lock_arm = false;
        self.space_chord_arm_deadline = None;
        self.locked_hands_free = false;
        self.toggle_active = false;
        self.recording_active = false;
        self.indicator_menu_open = false;
    }

    pub fn set_toggle_active(&mut self, active: bool) {
        self.toggle_active = active;
        self.recording_active = active;
        if !active {
            self.locked_hands_free = false;
            self.memo_active = false;
            self.hold_started_at = None;
            self.pending_hold_release_at = None;
            self.disarm_space_chord();
            self.indicator_menu_open = false;
        }
    }

    pub fn has_pending_hold_release(&self) -> bool {
        self.pending_hold_release_at.is_some()
    }

    fn disarm_space_chord(&mut self) {
        self.bare_space_pressed_for_lock_arm = false;
        self.space_chord_arm_deadline = None;
    }

    fn disarm_space_chord_if_idle_or_locked(&mut self) {
        if self.locked_hands_free || (!self.trigger_down && !self.recording_active) {
            self.disarm_space_chord();
        }
    }

    /// Confirms any pending key-bounce hold release once `DOUBLE_TAP_MIN_GAP_MS` (25 ms) has elapsed.
    pub fn poll_timeouts(
        &mut self,
        cfg: &CaptureTriggerConfig,
        now: Instant,
    ) -> Vec<CaptureTriggerAction> {
        let mut actions = Vec::new();
        if let Some(released_at) = self.pending_hold_release_at {
            if !self.trigger_down
                && now.saturating_duration_since(released_at)
                    >= Duration::from_millis(DOUBLE_TAP_MIN_GAP_MS)
            {
                self.pending_hold_release_at = None;
                if cfg.mode == HotkeyMode::Hold
                    && !self.locked_hands_free
                    && self.hold_started_at.take().is_some()
                {
                    self.recording_active = false;
                    actions.push(CaptureTriggerAction::StopDictation);
                }
            }
        }
        if self.space_chord_arm_deadline.is_some_and(|d| now >= d) {
            self.space_chord_arm_deadline = None;
        }
        actions
    }

    /// Locks the capture in progress without a key press (a click on the pill), leaving the
    /// machine as Space-to-lock does: letting go of the trigger no longer stops anything.
    /// Returns false when there is nothing left to lock, e.g. the trigger was just released.
    pub fn lock_hands_free(&mut self) -> bool {
        if self.locked_hands_free {
            return true;
        }
        if !self.recording_active {
            return false;
        }
        // The trigger already came up (release is only buffered for key bounce): too late to lock.
        if self.pending_hold_release_at.is_some() && !self.trigger_down {
            return false;
        }
        self.locked_hands_free = true;
        self.hold_started_at = None;
        self.pending_hold_release_at = None;
        self.disarm_space_chord();
        self.memo_chord_down = false;
        self.command_chord_down = false;
        self.command_chord_started_command = false;
        self.suppress_trigger_until_released = self.trigger_down;
        true
    }

    pub fn set_indicator_menu_open(&mut self, open: bool) {
        self.indicator_menu_open = open;
    }

    pub fn process_key_state(
        &mut self,
        trigger_down: bool,
        shift_down: bool,
        cfg: &CaptureTriggerConfig,
        now: Instant,
    ) -> Vec<CaptureTriggerAction> {
        self.process_input(
            KeyInput {
                trigger_down,
                shift_down,
                ..Default::default()
            },
            cfg,
            now,
        )
        .0
    }

    pub fn process_input(
        &mut self,
        input: KeyInput,
        cfg: &CaptureTriggerConfig,
        now: Instant,
    ) -> (Vec<CaptureTriggerAction>, bool) {
        let mut actions = Vec::new();

        // Expire any elapsed bounce release first if non-trigger input arrived after >=25 ms.
        if let Some(released_at) = self.pending_hold_release_at {
            if !input.trigger_down
                && now.saturating_duration_since(released_at)
                    >= Duration::from_millis(DOUBLE_TAP_MIN_GAP_MS)
            {
                actions.extend(self.poll_timeouts(cfg, now));
            }
        }

        if self.space_chord_arm_deadline.is_some_and(|d| now >= d) {
            self.space_chord_arm_deadline = None;
        }

        // The first Esc closes a menu open over the pill; only the next one cancels.
        if input.escape_pressed && self.indicator_menu_open {
            self.indicator_menu_open = false;
            actions.push(CaptureTriggerAction::CloseIndicatorMenu);
            return (actions, true);
        }

        // Global Esc cancels any active dictation / memo / command / hands-free session.
        if input.escape_pressed
            && (self.recording_active
                || self.locked_hands_free
                || self.toggle_active
                || self.memo_active
                || self.command_chord_down
                || self.pending_hold_release_at.is_some())
        {
            self.command_chord_down = false;
            self.command_chord_started_command = false;
            self.memo_chord_down = false;
            self.memo_active = false;
            self.locked_hands_free = false;
            self.toggle_active = false;
            self.recording_active = false;
            self.hold_started_at = None;
            self.pending_hold_release_at = None;
            self.last_tap_at = None;
            self.disarm_space_chord();
            self.suppress_trigger_until_released = input.trigger_down;
            self.trigger_down = input.trigger_down;
            actions.push(CaptureTriggerAction::CancelDictation);
            return (actions, true);
        }

        if input.intervening_key_down {
            self.last_typing_key_at = Some(now);
            self.disarm_space_chord();
            if !self.trigger_down {
                self.last_tap_at = None;
            }
        }

        if input.non_trigger_modifier_down {
            self.disarm_space_chord_if_idle_or_locked();
            if !self.trigger_down {
                self.last_tap_at = None;
            }
        }

        // Spacebar while holding trigger (or holding trigger+Ctrl Memo chord) locks hands-free.
        let can_space_lock = cfg.hold_lock_enabled
            && input.space_pressed
            && !self.locked_hands_free
            && !cfg.uses_space()
            && ((self.trigger_down
                && cfg.mode == HotkeyMode::Hold
                && self.hold_started_at.is_some()
                && !self.suppress_trigger_until_released)
                || (self.memo_chord_down && self.memo_active));
        if can_space_lock {
            self.locked_hands_free = true;
            self.hold_started_at = None;
            self.pending_hold_release_at = None;
            self.memo_chord_down = false;
            self.disarm_space_chord();
            self.suppress_trigger_until_released = input.trigger_down;
            self.trigger_down = input.trigger_down;
            actions.push(CaptureTriggerAction::LockHandsFree);
            return (actions, true);
        }

        // Track bare Space down/up when idle for Space-then-Trigger reverse chord (suppressed right after typing).
        if input.space_pressed && !input.trigger_down {
            if self.pending_hold_release_at.is_some() {
                self.last_tap_at = None;
                self.disarm_space_chord();
            } else if cfg.mode == HotkeyMode::Hold
                && cfg.hold_lock_enabled
                && !cfg.uses_space()
                && !self.locked_hands_free
                && !self.suppress_trigger_until_released
            {
                let is_recent_typing = self.last_typing_key_at.is_some_and(|t| {
                    now.saturating_duration_since(t)
                        <= Duration::from_millis(RECENT_TYPING_SPACE_WINDOW_MS)
                });
                self.space_chord_arm_deadline = None;
                self.bare_space_pressed_for_lock_arm = !is_recent_typing;
            } else {
                self.disarm_space_chord();
            }
        }
        if input.space_released {
            if self.bare_space_pressed_for_lock_arm
                && cfg.mode == HotkeyMode::Hold
                && cfg.hold_lock_enabled
                && !input.trigger_down
                && !self.trigger_down
                && !self.locked_hands_free
            {
                self.space_chord_arm_deadline =
                    Some(now + Duration::from_millis(LOCK_CHORD_GRACE_MS));
            } else {
                self.space_chord_arm_deadline = None;
            }
            self.bare_space_pressed_for_lock_arm = false;
        }

        // Next trigger press while locked stops dictation or memo cleanly (once trigger was released).
        if self.locked_hands_free
            && !self.suppress_trigger_until_released
            && input.trigger_down
            && !self.trigger_down
        {
            self.trigger_down = true;
            self.locked_hands_free = false;
            self.toggle_active = false;
            self.recording_active = false;
            self.memo_chord_down = false;
            self.pending_hold_release_at = None;
            self.disarm_space_chord();
            self.suppress_trigger_until_released = true;
            if self.memo_active {
                self.memo_active = false;
                actions.push(CaptureTriggerAction::StopMemo);
            } else {
                actions.push(CaptureTriggerAction::StopDictation);
            }
            return (actions, false);
        }

        // Voice Memo chord (trigger + Ctrl when Ctrl isn't part of the trigger itself).
        if cfg.memo_available() && !self.locked_hands_free && !self.command_chord_down {
            let chord_pressed = input.trigger_down && input.ctrl_down;
            if chord_pressed {
                if !self.memo_chord_down {
                    self.memo_chord_down = true;
                    self.memo_active = true;
                    self.recording_active = true;
                    self.trigger_down = true;
                    self.suppress_trigger_until_released = true;
                    self.hold_started_at = None;
                    self.pending_hold_release_at = None;
                    self.disarm_space_chord();
                    actions.push(CaptureTriggerAction::StartMemo);
                    return (actions, false);
                }
                return (actions, false);
            } else if self.memo_chord_down {
                self.memo_chord_down = false;
                if self.memo_active {
                    self.memo_active = false;
                    self.recording_active = false;
                    actions.push(CaptureTriggerAction::StopMemo);
                    return (actions, false);
                }
            }
        }

        // Voice Command chord (trigger + Shift when Shift isn't part of the trigger itself).
        if cfg.command_available() && !self.locked_hands_free && !self.memo_chord_down {
            let chord_pressed = input.trigger_down && input.shift_down;
            if chord_pressed {
                if !self.command_chord_down {
                    self.command_chord_down = true;
                    self.command_chord_started_command = true;
                    self.recording_active = true;
                    self.trigger_down = true;
                    self.suppress_trigger_until_released = true;
                    self.hold_started_at = None;
                    self.pending_hold_release_at = None;
                    self.disarm_space_chord();
                    actions.push(CaptureTriggerAction::StartOrToggleCommand);
                    return (actions, false);
                }
                return (actions, false);
            } else if self.command_chord_down {
                self.command_chord_down = false;
                if self.command_chord_started_command {
                    self.command_chord_started_command = false;
                    self.recording_active = false;
                    actions.push(CaptureTriggerAction::EndCommand);
                    return (actions, false);
                }
            }
        }

        if self.suppress_trigger_until_released {
            if input.trigger_down {
                return (actions, false);
            }
            self.suppress_trigger_until_released = false;
            self.trigger_down = false;
            return (actions, false);
        }

        if input.trigger_down && !self.trigger_down {
            self.trigger_down = true;

            match cfg.mode {
                HotkeyMode::Toggle => {
                    self.disarm_space_chord();
                    self.toggle_active = !self.toggle_active;
                    self.recording_active = self.toggle_active;
                    actions.push(if self.toggle_active {
                        CaptureTriggerAction::StartDictation
                    } else {
                        CaptureTriggerAction::StopDictation
                    });
                }
                HotkeyMode::Hold => {
                    // Key-bounce rescue: a rapid <25ms release+re-press continues the active hold
                    // seamlessly instead of stopping or double-tap locking.
                    if let Some(released_at) = self.pending_hold_release_at.take() {
                        let gap = now.saturating_duration_since(released_at);
                        if gap < Duration::from_millis(DOUBLE_TAP_MIN_GAP_MS) {
                            self.last_tap_at = None;
                            return (actions, false);
                        }
                        self.hold_started_at = None;
                        self.recording_active = false;
                    }

                    // Space-then-Trigger reverse lock chord when Space is held or in 250ms grace.
                    let space_armed = cfg.hold_lock_enabled
                        && !cfg.uses_space()
                        && (self.bare_space_pressed_for_lock_arm
                            || self.space_chord_arm_deadline.is_some_and(|d| now < d));
                    self.disarm_space_chord();
                    if space_armed {
                        self.locked_hands_free = true;
                        self.recording_active = true;
                        self.hold_started_at = None;
                        self.last_tap_at = None;
                        actions.push(CaptureTriggerAction::LockHandsFree);
                        return (actions, false);
                    }

                    if cfg.double_tap_lock_enabled {
                        if let Some(prev) = self.last_tap_at {
                            if now.saturating_duration_since(prev)
                                <= Duration::from_millis(DOUBLE_TAP_MAX_GAP_MS)
                            {
                                self.locked_hands_free = true;
                                self.recording_active = true;
                                self.hold_started_at = None;
                                self.last_tap_at = None;
                                actions.push(CaptureTriggerAction::LockHandsFree);
                                return (actions, false);
                            }
                        }
                        self.last_tap_at = Some(now);
                    }
                    self.hold_started_at = Some(now);
                    self.recording_active = true;
                    actions.push(CaptureTriggerAction::StartDictation);
                }
            }
        } else if !input.trigger_down && self.trigger_down {
            self.trigger_down = false;
            if cfg.mode == HotkeyMode::Hold
                && !self.locked_hands_free
                && self.hold_started_at.is_some()
            {
                // Buffer release for 25 ms to rescue key switch bounce before stopping capture.
                self.pending_hold_release_at = Some(now);
            }
        }

        (actions, false)
    }
}

struct HookSharedState {
    config: RwLock<CaptureTriggerConfig>,
    machine: std::sync::Mutex<CaptureTriggerStateMachine>,
    tx: mpsc::UnboundedSender<CaptureTriggerAction>,
    modifiers: std::sync::Mutex<ModifierState>,
    pressed_hotkey_vks: std::sync::Mutex<bool>,
    hook_thread_id: AtomicU32,
}

static HOOK_STATE: std::sync::OnceLock<Arc<HookSharedState>> = std::sync::OnceLock::new();

fn is_modifier_vk(vk: u32) -> bool {
    matches!(
        vk,
        x if x == VK_SHIFT.0 as u32
            || x == VK_LSHIFT.0 as u32
            || x == VK_RSHIFT.0 as u32
            || x == VK_CONTROL.0 as u32
            || x == VK_LCONTROL.0 as u32
            || x == VK_RCONTROL.0 as u32
            || x == VK_MENU.0 as u32
            || x == VK_LMENU.0 as u32
            || x == VK_RMENU.0 as u32
            || x == VK_LWIN.0 as u32
            || x == VK_RWIN.0 as u32
            || x == VK_CAPITAL.0 as u32
    )
}

unsafe extern "system" fn low_level_keyboard_proc(
    n_code: i32,
    w_param: WPARAM,
    l_param: LPARAM,
) -> LRESULT {
    let mut swallow_key = false;
    if n_code >= 0 {
        let msg = w_param.0 as u32;
        if msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN || msg == WM_KEYUP || msg == WM_SYSKEYUP {
            if let Some(state) = HOOK_STATE.get() {
                let kb = unsafe { &*(l_param.0 as *const KBDLLHOOKSTRUCT) };
                let vk = kb.vkCode;
                let scan_code = kb.scanCode;
                let key_is_down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
                let is_injected = (kb.flags.0 & LLKHF_INJECTED_FLAG) != 0;
                record_physical_key_event(vk, key_is_down, is_injected);
                let cfg = state.config.read().map(|g| g.clone()).unwrap_or_default();

                let mods = {
                    let mut m = state.modifiers.lock().unwrap();
                    let prev_space = m.space;
                    let prev_esc = m.escape;
                    m.update_from_vk(vk, scan_code, key_is_down);
                    let space_pressed =
                        key_is_down && vk == VK_SPACE.0 as u32 && !prev_space;
                    let space_released =
                        !key_is_down && vk == VK_SPACE.0 as u32 && prev_space;
                    let escape_pressed =
                        key_is_down && vk == VK_ESCAPE.0 as u32 && !prev_esc;
                    (*m, space_pressed, space_released, escape_pressed)
                };
                let (mod_state, space_pressed, space_released, escape_pressed) = mods;

                let matches_any = cfg.primary.matches_state(vk, key_is_down, mod_state)
                    || cfg
                        .alternates
                        .iter()
                        .any(|alt| alt.matches_state(vk, key_is_down, mod_state));

                let next_down = {
                    let mut prev = state.pressed_hotkey_vks.lock().unwrap();
                    let next = if key_is_down {
                        matches_any || *prev
                    } else if matches_trigger_family(vk, &cfg) {
                        matches_any
                    } else {
                        *prev
                    };
                    *prev = next;
                    next
                };

                let is_synthetic_altgr =
                    vk == VK_LCONTROL.0 as u32 && scan_code == SCAN_ALTGR_SYNTHETIC_LCTRL;
                let is_trigger_vk = matches_trigger_family(vk, &cfg) || is_synthetic_altgr;
                let is_space_or_esc =
                    vk == VK_SPACE.0 as u32 || vk == VK_ESCAPE.0 as u32;
                let non_trigger_modifier_down =
                    key_is_down && !is_trigger_vk && !is_space_or_esc && is_modifier_vk(vk);
                let intervening_key_down =
                    key_is_down && !is_trigger_vk && !is_space_or_esc && !is_modifier_vk(vk);

                let (actions, swallow, needs_bounce_timer) = {
                    let mut machine = state.machine.lock().unwrap();
                    let (acts, sw) = machine.process_input(
                        KeyInput {
                            trigger_down: next_down,
                            shift_down: mod_state.shift(),
                            ctrl_down: mod_state.ctrl(),
                            space_pressed,
                            space_released,
                            escape_pressed,
                            intervening_key_down,
                            non_trigger_modifier_down,
                        },
                        &cfg,
                        Instant::now(),
                    );
                    (acts, sw, machine.has_pending_hold_release())
                };
                swallow_key = swallow;
                if needs_bounce_timer {
                    let tid = state.hook_thread_id.load(Ordering::Relaxed);
                    if tid != 0 {
                        unsafe {
                            let _ = PostThreadMessageW(
                                tid,
                                WM_APP_ARM_BOUNCE_TIMER,
                                WPARAM(0),
                                LPARAM(0),
                            );
                        }
                    }
                }
                for act in actions {
                    let _ = state.tx.send(act);
                }
            }
        }
    }
    if swallow_key {
        return LRESULT(1);
    }
    unsafe { CallNextHookEx(None, n_code, w_param, l_param) }
}

fn matches_trigger_family(vk: u32, cfg: &CaptureTriggerConfig) -> bool {
    let mut triggers = vec![cfg.primary];
    triggers.extend_from_slice(&cfg.alternates);
    triggers.iter().any(|t| match t {
        HotkeyTrigger::Fn | HotkeyTrigger::RightOption => vk == VK_RMENU.0 as u32,
        HotkeyTrigger::LeftOption => vk == VK_LMENU.0 as u32,
        HotkeyTrigger::RightControl | HotkeyTrigger::FnControl => {
            vk == VK_RCONTROL.0 as u32 || vk == VK_CONTROL.0 as u32
        }
        HotkeyTrigger::LeftControl => vk == VK_LCONTROL.0 as u32 || vk == VK_CONTROL.0 as u32,
        HotkeyTrigger::RightShift => vk == VK_RSHIFT.0 as u32 || vk == VK_SHIFT.0 as u32,
        HotkeyTrigger::RightCommand
        | HotkeyTrigger::ControlCommand
        | HotkeyTrigger::OptionCommand
        | HotkeyTrigger::CommandShift
        | HotkeyTrigger::CommandSpace => {
            vk == VK_RWIN.0 as u32 || vk == VK_LWIN.0 as u32 || vk == VK_SPACE.0 as u32
        }
        HotkeyTrigger::ControlOption
        | HotkeyTrigger::ControlShift
        | HotkeyTrigger::OptionSpace
        | HotkeyTrigger::CtrlShiftSpace => {
            vk == VK_CONTROL.0 as u32
                || vk == VK_LCONTROL.0 as u32
                || vk == VK_RCONTROL.0 as u32
                || vk == VK_MENU.0 as u32
                || vk == VK_LMENU.0 as u32
                || vk == VK_RMENU.0 as u32
                || vk == VK_SHIFT.0 as u32
                || vk == VK_LSHIFT.0 as u32
                || vk == VK_RSHIFT.0 as u32
                || vk == VK_SPACE.0 as u32
        }
        HotkeyTrigger::CapsLock => vk == VK_CAPITAL.0 as u32,
        HotkeyTrigger::F13 => vk == VK_F13.0 as u32,
        HotkeyTrigger::F14 => vk == VK_F14.0 as u32,
        HotkeyTrigger::F15 => vk == VK_F15.0 as u32,
        HotkeyTrigger::F16 => vk == VK_F16.0 as u32,
        HotkeyTrigger::F17 => vk == VK_F17.0 as u32,
        HotkeyTrigger::F18 => vk == VK_F18.0 as u32,
        HotkeyTrigger::F19 => vk == VK_F19.0 as u32,
        HotkeyTrigger::F20 => vk == VK_F20.0 as u32,
        HotkeyTrigger::F21 => vk == VK_F21.0 as u32,
        HotkeyTrigger::F22 => vk == VK_F22.0 as u32,
        HotkeyTrigger::F23 => vk == VK_F23.0 as u32,
        HotkeyTrigger::F24 => vk == VK_F24.0 as u32,
        HotkeyTrigger::Custom(code) => vk == *code as u32,
    })
}

/// Manages the dedicated WH_KEYBOARD_LL thread.
pub struct HotkeyListenerHandle {
    shared: Arc<HookSharedState>,
    stop_flag: Arc<AtomicBool>,
    thread_id: Arc<std::sync::atomic::AtomicU32>,
    join: Option<JoinHandle<()>>,
}

impl HotkeyListenerHandle {
    pub fn start(
        initial_config: CaptureTriggerConfig,
    ) -> anyhow::Result<(Self, mpsc::UnboundedReceiver<CaptureTriggerAction>)> {
        let (tx, rx) = mpsc::unbounded_channel();
        let hook_thread_id = Arc::new(AtomicU32::new(0));
        let shared = Arc::new(HookSharedState {
            config: RwLock::new(initial_config),
            machine: std::sync::Mutex::new(CaptureTriggerStateMachine::default()),
            tx,
            modifiers: std::sync::Mutex::new(ModifierState::default()),
            pressed_hotkey_vks: std::sync::Mutex::new(false),
            hook_thread_id: AtomicU32::new(0),
        });
        let _ = HOOK_STATE.set(shared.clone());

        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_clone = stop_flag.clone();
        let shared_for_thread = shared.clone();
        let tid_clone = hook_thread_id.clone();

        let join = std::thread::Builder::new()
            .name("resonant-hotkey-hook".to_string())
            .spawn(move || unsafe {
                let tid = windows::Win32::System::Threading::GetCurrentThreadId();
                tid_clone.store(tid, Ordering::SeqCst);
                shared_for_thread.hook_thread_id.store(tid, Ordering::SeqCst);

                let hmod = GetModuleHandleW(None).ok().map(|h| HINSTANCE(h.0));
                let hook: Option<HHOOK> =
                    SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard_proc), hmod, 0).ok();

                let mut msg = MSG::default();
                let mut bounce_timer_id: usize = 0;
                while !stop_clone.load(Ordering::SeqCst)
                    && GetMessageW(&mut msg, None, 0, 0).as_bool()
                {
                    if msg.message == WM_APP_ARM_BOUNCE_TIMER {
                        let new_id = SetTimer(
                            None,
                            if bounce_timer_id != 0 {
                                bounce_timer_id
                            } else {
                                TIMER_BOUNCE_CHECK_ID
                            },
                            DOUBLE_TAP_MIN_GAP_MS as u32,
                            None,
                        );
                        if new_id != 0 {
                            bounce_timer_id = new_id;
                        }
                        continue;
                    }
                    if msg.message == WM_TIMER && bounce_timer_id != 0 && msg.wParam.0 == bounce_timer_id {
                        let _ = KillTimer(None, bounce_timer_id);
                        bounce_timer_id = 0;
                        let cfg = shared_for_thread
                            .config
                            .read()
                            .map(|g| g.clone())
                            .unwrap_or_default();
                        let actions = shared_for_thread
                            .machine
                            .lock()
                            .map(|mut m| m.poll_timeouts(&cfg, Instant::now()))
                            .unwrap_or_default();
                        for act in actions {
                            let _ = shared_for_thread.tx.send(act);
                        }
                        continue;
                    }
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }

                if bounce_timer_id != 0 {
                    let _ = KillTimer(None, bounce_timer_id);
                }
                if let Some(h) = hook {
                    let _ = UnhookWindowsHookEx(h);
                }
            })?;

        Ok((
            Self {
                shared,
                stop_flag,
                thread_id: hook_thread_id,
                join: Some(join),
            },
            rx,
        ))
    }

    pub fn update_config(&self, config: CaptureTriggerConfig) {
        if let Ok(mut guard) = self.shared.config.write() {
            *guard = config;
        }
        if let Ok(mut mods) = self.shared.modifiers.lock() {
            *mods = ModifierState::default();
        }
        if let Ok(mut pressed) = self.shared.pressed_hotkey_vks.lock() {
            *pressed = false;
        }
        if let Ok(mut m) = self.shared.machine.lock() {
            m.reset();
        }
    }

    pub fn sync_recording_active(&self, active: bool) {
        if let Ok(mut m) = self.shared.machine.lock() {
            m.set_toggle_active(active);
        }
    }

    /// See [`CaptureTriggerStateMachine::lock_hands_free`].
    pub fn lock_hands_free(&self) -> bool {
        self.shared
            .machine
            .lock()
            .map(|mut m| m.lock_hands_free())
            .unwrap_or(false)
    }

    pub fn set_indicator_menu_open(&self, open: bool) {
        if let Ok(mut m) = self.shared.machine.lock() {
            m.set_indicator_menu_open(open);
        }
    }
}

impl Drop for HotkeyListenerHandle {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        let tid = self.thread_id.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hold_mode_starts_and_stops_dictation() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0),
            vec![CaptureTriggerAction::StartDictation]
        );
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(300)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert!(sm.has_pending_hold_release());
        assert_eq!(
            sm.poll_timeouts(&cfg, t0 + Duration::from_millis(324)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert_eq!(
            sm.poll_timeouts(&cfg, t0 + Duration::from_millis(325)),
            vec![CaptureTriggerAction::StopDictation]
        );
        assert!(!sm.has_pending_hold_release());
    }

    #[test]
    fn command_chord_suppresses_dictation_release() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();
        assert_eq!(
            sm.process_key_state(true, true, &cfg, t0),
            vec![CaptureTriggerAction::StartOrToggleCommand]
        );
        // Releasing shift first ends command without triggering StopDictation
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_millis(100)),
            vec![CaptureTriggerAction::EndCommand]
        );
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(150)),
            vec![]
        );
    }

    #[test]
    fn double_tap_locks_and_third_tap_stops() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig {
            double_tap_lock_enabled: true,
            ..Default::default()
        };
        let t0 = Instant::now();
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0),
            vec![CaptureTriggerAction::StartDictation]
        );
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(50)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert_eq!(
            sm.poll_timeouts(&cfg, t0 + Duration::from_millis(75)),
            vec![CaptureTriggerAction::StopDictation]
        );
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_millis(120)),
            vec![CaptureTriggerAction::LockHandsFree]
        );
        // Releasing while locked must keep recording active
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(200)),
            vec![]
        );
        // Next tap stops
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_millis(900)),
            vec![CaptureTriggerAction::StopDictation]
        );
    }

    #[test]
    fn spacebar_locks_hands_free_dictation_and_next_tap_stops() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();

        let (acts, swallow) = sm.process_input(
            KeyInput { trigger_down: true, ..Default::default() },
            &cfg,
            t0,
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StartDictation]);
        assert!(!swallow);

        // Tapping Space while holding locks hands-free and swallows Space.
        let (acts, swallow) = sm.process_input(
            KeyInput { trigger_down: true, space_pressed: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(120),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::LockHandsFree]);
        assert!(swallow);

        // Releasing trigger keeps hands-free recording alive.
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: false, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(200),
        );
        assert!(acts.is_empty());

        // Next tap stops dictation cleanly.
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_secs(2),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StopDictation]);
    }

    #[test]
    fn memo_chord_starts_and_stops_memo_and_supports_space_lock() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();

        // Hold Right Alt + Ctrl -> Voice Memo
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ctrl_down: true, ..Default::default() },
            &cfg,
            t0,
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StartMemo]);

        // Release Ctrl -> stops Memo and ignores subsequent trigger release
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ctrl_down: false, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(150),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StopMemo]);

        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: false, ctrl_down: false, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(200),
        );
        assert!(acts.is_empty());

        // Memo + Space locks hands-free memo, next tap emits StopMemo.
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ctrl_down: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(400),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StartMemo]);

        let (acts, swallow) = sm.process_input(
            KeyInput { trigger_down: true, ctrl_down: true, space_pressed: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(500),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::LockHandsFree]);
        assert!(swallow);

        // Releasing Ctrl while trigger is still held after Space-lock must stay locked.
        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ctrl_down: false, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(550),
        );
        assert!(acts.is_empty());

        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: false, ctrl_down: false, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(600),
        );
        assert!(acts.is_empty());

        let (acts, _) = sm.process_input(
            KeyInput { trigger_down: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(900),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StopMemo]);
    }

    #[test]
    fn escape_cancels_active_recording_and_swallows_key() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();

        // When idle, Escape is NOT swallowed.
        let (acts, swallow) = sm.process_input(
            KeyInput { escape_pressed: true, ..Default::default() },
            &cfg,
            t0,
        );
        assert!(acts.is_empty());
        assert!(!swallow);

        // Start & Space-lock hands-free recording.
        let _ = sm.process_input(KeyInput { trigger_down: true, ..Default::default() }, &cfg, t0 + Duration::from_millis(50));
        let _ = sm.process_input(KeyInput { trigger_down: true, space_pressed: true, ..Default::default() }, &cfg, t0 + Duration::from_millis(100));
        let _ = sm.process_input(KeyInput { trigger_down: false, ..Default::default() }, &cfg, t0 + Duration::from_millis(150));

        // Pressing Esc cancels active recording and swallows Escape.
        let (acts, swallow) = sm.process_input(
            KeyInput { escape_pressed: true, ..Default::default() },
            &cfg,
            t0 + Duration::from_millis(500),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::CancelDictation]);
        assert!(swallow);
    }

    #[test]
    fn clicking_to_lock_survives_the_trigger_release_and_next_tap_stops() {
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();
        let at = |ms| t0 + Duration::from_millis(ms);
        let held = KeyInput { trigger_down: true, ..Default::default() };
        let memo = KeyInput { ctrl_down: true, ..held };
        let command = KeyInput { shift_down: true, ..held };
        for (press, stop) in [
            (held, CaptureTriggerAction::StopDictation),
            (memo, CaptureTriggerAction::StopMemo),
            (command, CaptureTriggerAction::StopDictation),
        ] {
            let mut sm = CaptureTriggerStateMachine::default();
            assert_eq!(sm.process_input(press, &cfg, t0).0.len(), 1);
            assert!(sm.lock_hands_free());
            // Every key of the chord comes up, in either order, and the recording goes on.
            assert!(sm.process_input(held, &cfg, at(300)).0.is_empty());
            assert!(sm.process_input(KeyInput::default(), &cfg, at(350)).0.is_empty());
            assert!(sm.lock_hands_free(), "locking twice changes nothing");
            assert_eq!(sm.process_input(held, &cfg, at(2000)).0, vec![stop]);
        }
    }

    #[test]
    fn clicking_to_lock_does_nothing_once_the_trigger_was_released() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();
        let _ = sm.process_key_state(true, false, &cfg, t0);
        let _ = sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(300));
        assert!(!sm.lock_hands_free());
        // The next press is an ordinary new dictation.
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_secs(2)),
            vec![CaptureTriggerAction::StartDictation]
        );
    }

    #[test]
    fn escape_closes_an_open_indicator_menu_before_it_cancels() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig::default();
        let t0 = Instant::now();
        let esc = KeyInput { trigger_down: true, escape_pressed: true, ..Default::default() };
        let _ = sm.process_key_state(true, false, &cfg, t0);
        sm.set_indicator_menu_open(true);
        assert_eq!(
            sm.process_input(esc, &cfg, t0 + Duration::from_millis(100)),
            (vec![CaptureTriggerAction::CloseIndicatorMenu], true)
        );
        assert_eq!(
            sm.process_input(esc, &cfg, t0 + Duration::from_millis(400)),
            (vec![CaptureTriggerAction::CancelDictation], true)
        );
        // A recording that ended takes its menu with it.
        sm.set_indicator_menu_open(true);
        sm.set_toggle_active(false);
        assert_eq!(sm.process_input(KeyInput { trigger_down: false, ..esc }, &cfg, t0 + Duration::from_secs(1)), (vec![], false));
    }

    #[test]
    fn memo_disabled_when_control_is_trigger() {
        let mut cfg = CaptureTriggerConfig::default();
        cfg.primary = HotkeyTrigger::from_wire("rightCtrl");
        assert!(!cfg.memo_available());
        assert!(cfg.command_available());

        let mut cfg2 = CaptureTriggerConfig::default();
        cfg2.primary = HotkeyTrigger::from_wire("ctrlShiftSpace");
        assert!(!cfg2.memo_available());
        assert!(!cfg2.command_available());
        assert!(cfg2.uses_space());
    }

    #[test]
    fn shift_and_altgr_modifier_tracking_is_exact_on_keyup() {
        let mut mods = ModifierState::default();
        mods.update_from_vk(VK_LSHIFT.0 as u32, 0x2A, true);
        assert!(mods.shift());
        mods.update_from_vk(VK_LSHIFT.0 as u32, 0x2A, false);
        assert!(!mods.shift());

        // Synthetic AltGr LControl must NOT mark Ctrl as down.
        mods.update_from_vk(VK_LCONTROL.0 as u32, SCAN_ALTGR_SYNTHETIC_LCTRL, true);
        assert!(!mods.ctrl());
        // Real Left Ctrl marks Ctrl down, then keyup clears it.
        mods.update_from_vk(VK_LCONTROL.0 as u32, 0x1D, true);
        assert!(mods.ctrl());
        mods.update_from_vk(VK_LCONTROL.0 as u32, 0x1D, false);
        assert!(!mods.ctrl());
    }

    #[test]
    fn sub_25ms_key_bounce_rescues_hold_instead_of_stopping_or_locking() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig {
            double_tap_lock_enabled: true,
            hold_lock_enabled: true,
            ..Default::default()
        };
        let t0 = Instant::now();
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0),
            vec![CaptureTriggerAction::StartDictation]
        );
        // Transient contact release + re-press 12 ms later (< 25 ms): rescues hold!
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(100)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_millis(112)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert!(!sm.locked_hands_free);
        assert!(sm.hold_started_at.is_some());

        // Real release later stops cleanly instead of staying locked.
        assert_eq!(
            sm.process_key_state(false, false, &cfg, t0 + Duration::from_millis(300)),
            Vec::<CaptureTriggerAction>::new()
        );
        assert_eq!(
            sm.poll_timeouts(&cfg, t0 + Duration::from_millis(325)),
            vec![CaptureTriggerAction::StopDictation]
        );
        assert!(!sm.locked_hands_free);
    }

    #[test]
    fn deliberate_double_tap_at_26ms_gap_locks_hands_free() {
        let mut sm = CaptureTriggerStateMachine::default();
        let cfg = CaptureTriggerConfig {
            double_tap_lock_enabled: true,
            ..Default::default()
        };
        let t0 = Instant::now();
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0),
            vec![CaptureTriggerAction::StartDictation]
        );
        assert!(sm
            .process_key_state(false, false, &cfg, t0 + Duration::from_millis(100))
            .is_empty());
        assert_eq!(
            sm.process_key_state(true, false, &cfg, t0 + Duration::from_millis(126)),
            vec![CaptureTriggerAction::LockHandsFree]
        );
        assert!(sm.locked_hands_free);
    }

    #[test]
    fn space_chord_typing_suppression_and_disarm_when_idle_or_locked() {
        let cfg = CaptureTriggerConfig::default();

        // 1. Intervening key during 250 ms Space grace disarms the reverse lock chord.
        let mut sm = CaptureTriggerStateMachine::default();
        let t0 = Instant::now();
        let _ = sm.process_input(
            KeyInput {
                space_pressed: true,
                ..Default::default()
            },
            &cfg,
            t0,
        );
        let _ = sm.process_input(
            KeyInput {
                space_released: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(40),
        );
        let _ = sm.process_input(
            KeyInput {
                intervening_key_down: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(80),
        );
        let (acts, _) = sm.process_input(
            KeyInput {
                trigger_down: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(120),
        );
        assert_eq!(acts, vec![CaptureTriggerAction::StartDictation]);
        assert!(!sm.locked_hands_free);

        // 2. Recent typing (< 350 ms) prevents Space from arming lock chord.
        let mut sm2 = CaptureTriggerStateMachine::default();
        let _ = sm2.process_input(
            KeyInput {
                intervening_key_down: true,
                ..Default::default()
            },
            &cfg,
            t0,
        );
        let _ = sm2.process_input(
            KeyInput {
                space_pressed: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(100),
        );
        let _ = sm2.process_input(
            KeyInput {
                space_released: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(140),
        );
        let (acts2, _) = sm2.process_input(
            KeyInput {
                trigger_down: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(180),
        );
        assert_eq!(acts2, vec![CaptureTriggerAction::StartDictation]);
        assert!(!sm2.locked_hands_free);

        // 3. After > 350 ms pause, Space release + Trigger within 250 ms locks hands-free.
        let (acts3, _) = sm2.process_input(
            KeyInput {
                trigger_down: false,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(260),
        );
        assert!(acts3.is_empty());
        let _ = sm2.poll_timeouts(&cfg, t0 + Duration::from_millis(290));
        let _ = sm2.process_input(
            KeyInput {
                space_pressed: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(700),
        );
        let _ = sm2.process_input(
            KeyInput {
                space_released: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(740),
        );
        let (acts4, _) = sm2.process_input(
            KeyInput {
                trigger_down: true,
                ..Default::default()
            },
            &cfg,
            t0 + Duration::from_millis(820),
        );
        assert_eq!(acts4, vec![CaptureTriggerAction::LockHandsFree]);
        assert!(sm2.locked_hands_free);
    }

    #[test]
    fn physical_typing_tracker_ignores_modifiers_and_injected_keys() {
        LAST_PHYSICAL_TYPING_MS.store(0, Ordering::SeqCst);
        assert!(!is_user_actively_typing(350));

        // Modifiers and injected keys must not count as active physical typing.
        record_physical_key_event(VK_LSHIFT.0 as u32, true, false);
        record_physical_key_event(0x41, true, true);
        assert!(!is_user_actively_typing(350));

        // Physical 'A' keydown sets recent typing activity; keyup leaves it recent.
        record_physical_key_event(0x41, true, false);
        assert!(is_user_actively_typing(350));
        LAST_PHYSICAL_TYPING_MS.store(0, Ordering::SeqCst);
    }
}
