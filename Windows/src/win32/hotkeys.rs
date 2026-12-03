use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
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
    CallNextHookEx, DispatchMessageW, GetMessageW, PostThreadMessageW, SetWindowsHookExW,
    TranslateMessage, UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, MSG, WH_KEYBOARD_LL,
    WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP,
};

const SCAN_ALTGR_SYNTHETIC_LCTRL: u32 = 0x21D;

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
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct KeyInput {
    pub trigger_down: bool,
    pub shift_down: bool,
    pub ctrl_down: bool,
    pub space_pressed: bool,
    pub escape_pressed: bool,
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
    last_tap_at: Option<Instant>,
    locked_hands_free: bool,
    toggle_active: bool,
    recording_active: bool,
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
        self.locked_hands_free = false;
        self.toggle_active = false;
        self.recording_active = false;
    }

    pub fn set_toggle_active(&mut self, active: bool) {
        self.toggle_active = active;
        self.recording_active = active;
        if !active {
            self.locked_hands_free = false;
            self.memo_active = false;
        }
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
                ctrl_down: false,
                space_pressed: false,
                escape_pressed: false,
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

        // Global Esc cancels any active dictation / memo / command / hands-free session.
        if input.escape_pressed
            && (self.recording_active
                || self.locked_hands_free
                || self.toggle_active
                || self.memo_active
                || self.command_chord_down)
        {
            self.command_chord_down = false;
            self.command_chord_started_command = false;
            self.memo_chord_down = false;
            self.memo_active = false;
            self.locked_hands_free = false;
            self.toggle_active = false;
            self.recording_active = false;
            self.hold_started_at = None;
            self.last_tap_at = None;
            self.suppress_trigger_until_released = input.trigger_down;
            self.trigger_down = input.trigger_down;
            actions.push(CaptureTriggerAction::CancelDictation);
            return (actions, true);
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
            self.memo_chord_down = false;
            self.suppress_trigger_until_released = input.trigger_down;
            self.trigger_down = input.trigger_down;
            actions.push(CaptureTriggerAction::LockHandsFree);
            return (actions, true);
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
                    self.toggle_active = !self.toggle_active;
                    self.recording_active = self.toggle_active;
                    actions.push(if self.toggle_active {
                        CaptureTriggerAction::StartDictation
                    } else {
                        CaptureTriggerAction::StopDictation
                    });
                }
                HotkeyMode::Hold => {
                    if cfg.double_tap_lock_enabled {
                        if let Some(prev) = self.last_tap_at {
                            if now.duration_since(prev) <= Duration::from_millis(380) {
                                self.locked_hands_free = true;
                                self.recording_active = true;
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
            if cfg.mode == HotkeyMode::Hold && !self.locked_hands_free {
                if self.hold_started_at.take().is_some() {
                    self.recording_active = false;
                    actions.push(CaptureTriggerAction::StopDictation);
                }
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
}

static HOOK_STATE: std::sync::OnceLock<Arc<HookSharedState>> = std::sync::OnceLock::new();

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
                let cfg = state.config.read().map(|g| g.clone()).unwrap_or_default();

                let mods = {
                    let mut m = state.modifiers.lock().unwrap();
                    let prev_space = m.space;
                    let prev_esc = m.escape;
                    m.update_from_vk(vk, scan_code, key_is_down);
                    let space_pressed =
                        key_is_down && vk == VK_SPACE.0 as u32 && !prev_space;
                    let escape_pressed =
                        key_is_down && vk == VK_ESCAPE.0 as u32 && !prev_esc;
                    (*m, space_pressed, escape_pressed)
                };
                let (mod_state, space_pressed, escape_pressed) = mods;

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

                let (actions, swallow) = {
                    let mut machine = state.machine.lock().unwrap();
                    machine.process_input(
                        KeyInput {
                            trigger_down: next_down,
                            shift_down: mod_state.shift(),
                            ctrl_down: mod_state.ctrl(),
                            space_pressed,
                            escape_pressed,
                        },
                        &cfg,
                        Instant::now(),
                    )
                };
                swallow_key = swallow;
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
        let shared = Arc::new(HookSharedState {
            config: RwLock::new(initial_config),
            machine: std::sync::Mutex::new(CaptureTriggerStateMachine::default()),
            tx,
            modifiers: std::sync::Mutex::new(ModifierState::default()),
            pressed_hotkey_vks: std::sync::Mutex::new(false),
        });
        let _ = HOOK_STATE.set(shared.clone());

        let stop_flag = Arc::new(AtomicBool::new(false));
        let thread_id = Arc::new(std::sync::atomic::AtomicU32::new(0));
        let stop_clone = stop_flag.clone();
        let tid_clone = thread_id.clone();

        let join = std::thread::Builder::new()
            .name("resonant-hotkey-hook".to_string())
            .spawn(move || unsafe {
                let tid = windows::Win32::System::Threading::GetCurrentThreadId();
                tid_clone.store(tid, Ordering::SeqCst);

                let hmod = GetModuleHandleW(None).ok().map(|h| HINSTANCE(h.0));
                let hook: Option<HHOOK> =
                    SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard_proc), hmod, 0).ok();

                let mut msg = MSG::default();
                while !stop_clone.load(Ordering::SeqCst)
                    && GetMessageW(&mut msg, None, 0, 0).as_bool()
                {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }

                if let Some(h) = hook {
                    let _ = UnhookWindowsHookEx(h);
                }
            })?;

        Ok((
            Self {
                shared,
                stop_flag,
                thread_id,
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
            vec![CaptureTriggerAction::StopDictation]
        );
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
}
