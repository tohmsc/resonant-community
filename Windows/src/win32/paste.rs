use serde::{Deserialize, Serialize};
use std::mem::size_of;
use std::time::Duration;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{
    GetLastError, GlobalFree, SetLastError, ERROR_SUCCESS, HANDLE, HGLOBAL, HWND,
};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, EnumClipboardFormats, GetClipboardData,
    GetClipboardSequenceNumber, OpenClipboard, SetClipboardData,
};
use windows::Win32::System::Memory::{
    GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
    VIRTUAL_KEY, VK_CONTROL, VK_RETURN, VK_V,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, GetForegroundWindow, HWND_MESSAGE, WINDOW_EX_STYLE,
    WINDOW_STYLE,
};

const CF_TEXT: u32 = 1;
const CF_BITMAP: u32 = 2;
const CF_OEMTEXT: u32 = 7;
const CF_DIB: u32 = 8;
const CF_PALETTE: u32 = 9;
const CF_UNICODETEXT: u32 = 13;
const CF_HDROP: u32 = 15;
const CF_LOCALE: u32 = 16;
const CF_DIBV5: u32 = 17;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PasteDeliveryMode {
    Automatic,
    Clipboard,
    Keystroke,
}

impl PasteDeliveryMode {
    pub fn from_wire(raw: &str) -> Self {
        match raw {
            "clipboard" => Self::Clipboard,
            "keystroke" => Self::Keystroke,
            _ => Self::Automatic,
        }
    }
}

#[derive(Debug, Clone)]
pub struct PasteOutcome {
    pub copied_to_clipboard: bool,
    pub pasted: bool,
    pub auto_sent: bool,
    pub method_used: &'static str,
}

#[derive(Default)]
pub struct DeliveryGuard<'a> {
    pub expected_hwnd: Option<isize>,
    pub pre_dispatch_check: Option<&'a dyn Fn() -> bool>,
    pub auto_send_check: Option<&'a dyn Fn() -> bool>,
}

pub(crate) fn evaluate_pre_dispatch(
    expected_hwnd: Option<isize>,
    current_hwnd: isize,
    validator_ok: bool,
) -> bool {
    if let Some(exp) = expected_hwnd.filter(|&h| h != 0) {
        if current_hwnd != exp {
            return false;
        }
    }
    validator_ok
}

pub fn normalize_line_endings_for_paste(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\n', "\r\n")
}

fn vk_input(vk: VIRTUAL_KEY, up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: 0,
                dwFlags: if up { KEYEVENTF_KEYUP } else { Default::default() },
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn unicode_unit_inputs(unit: u16) -> [INPUT; 2] {
    [
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: unit,
                    dwFlags: KEYEVENTF_UNICODE,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        },
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: unit,
                    dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        },
    ]
}

fn send_ctrl_v() -> bool {
    let inputs = [
        vk_input(VK_CONTROL, false),
        vk_input(VK_V, false),
        vk_input(VK_V, true),
        vk_input(VK_CONTROL, true),
    ];
    let sent = unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) };
    sent as usize == inputs.len()
}

fn send_enter_key() -> bool {
    let inputs = [vk_input(VK_RETURN, false), vk_input(VK_RETURN, true)];
    let sent = unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) };
    sent as usize == inputs.len()
}

fn should_abort_inter_chunk(
    chunk_idx: usize,
    focus_changed: bool,
    started_key_ms: u64,
    current_key_ms: u64,
) -> bool {
    chunk_idx > 0 && (focus_changed || current_key_ms > started_key_ms)
}

fn should_abort_unicode_dispatch(
    chunk_idx: usize,
    has_explicit_target: bool,
    focus_changed: bool,
    started_key_ms: u64,
    current_key_ms: u64,
) -> bool {
    (chunk_idx == 0 && has_explicit_target && focus_changed)
        || should_abort_inter_chunk(chunk_idx, focus_changed, started_key_ms, current_key_ms)
}

fn target_window_still_focused(expected_hwnd: Option<isize>) -> bool {
    expected_hwnd
        .filter(|&h| h != 0)
        .is_none_or(|exp| unsafe { GetForegroundWindow() }.0 as isize == exp)
}

fn build_unicode_inputs(text: &str) -> Vec<INPUT> {
    let mut inputs = Vec::new();
    for unit in text.encode_utf16() {
        if unit == b'\n' as u16 {
            inputs.push(vk_input(VK_RETURN, false));
            inputs.push(vk_input(VK_RETURN, true));
        } else if unit != b'\r' as u16 {
            let pair = unicode_unit_inputs(unit);
            inputs.push(pair[0]);
            inputs.push(pair[1]);
        }
    }
    inputs
}

fn send_unicode_inputs_checked(inputs: &[INPUT], expected_hwnd_override: Option<isize>) -> bool {
    if inputs.is_empty() {
        return true;
    }
    let explicit_hwnd = expected_hwnd_override.filter(|&h| h != 0);
    let expected_hwnd = explicit_hwnd
        .map(|h| HWND(h as *mut std::ffi::c_void))
        .unwrap_or_else(|| unsafe { GetForegroundWindow() });
    let started_key_ms = crate::win32::hotkeys::last_physical_key_ms();
    let mut ok = true;
    for (idx, chunk) in inputs.chunks(64).enumerate() {
        let focus_changed = !expected_hwnd.is_invalid()
            && unsafe { GetForegroundWindow() } != expected_hwnd;
        let current_key_ms = crate::win32::hotkeys::last_physical_key_ms();
        if should_abort_unicode_dispatch(
            idx,
            explicit_hwnd.is_some(),
            focus_changed,
            started_key_ms,
            current_key_ms,
        ) {
            return false;
        }
        let sent = unsafe { SendInput(chunk, size_of::<INPUT>() as i32) };
        if sent as usize != chunk.len() {
            ok = false;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    ok
}

struct ClipboardLock {
    hwnd: HWND,
}

impl ClipboardLock {
    fn acquire() -> anyhow::Result<Self> {
        let hwnd = unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("STATIC"),
                PCWSTR::null(),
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
        }
        .map_err(|e| anyhow::anyhow!("Failed to create clipboard owner window: {e}"))?;
        let mut last_err = None;
        for attempt in 0..6 {
            match unsafe { OpenClipboard(Some(hwnd)) } {
                Ok(()) => return Ok(Self { hwnd }),
                Err(e) => {
                    last_err = Some(e);
                    if attempt < 5 {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                }
            }
        }
        let _ = unsafe { DestroyWindow(hwnd) };
        Err(anyhow::anyhow!(
            "Failed to open Windows clipboard: {}",
            last_err
                .map(|e| e.to_string())
                .unwrap_or_else(|| "busy".to_string())
        ))
    }
}

impl Drop for ClipboardLock {
    fn drop(&mut self) {
        let _ = unsafe { CloseClipboard() };
        let _ = unsafe { DestroyWindow(self.hwnd) };
    }
}

fn read_clipboard_raw(format: u32) -> Option<Vec<u8>> {
    let handle = unsafe { GetClipboardData(format) }.ok()?;
    if handle.0.is_null() {
        return None;
    }
    let hmem = HGLOBAL(handle.0);
    let size = unsafe { GlobalSize(hmem) };
    if size == 0 {
        return None;
    }
    let ptr = unsafe { GlobalLock(hmem) };
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, size) }.to_vec();
    let _ = unsafe { GlobalUnlock(hmem) };
    Some(bytes)
}

fn set_clipboard_format_raw(format: u32, bytes: &[u8]) -> anyhow::Result<()> {
    let alloc_len = bytes.len().max(1);
    let hmem = unsafe { GlobalAlloc(GMEM_MOVEABLE, alloc_len) }?;
    let ptr = unsafe { GlobalLock(hmem) };
    if ptr.is_null() {
        let _ = unsafe { GlobalFree(Some(hmem)) };
        anyhow::bail!("GlobalLock returned null while staging clipboard data");
    }
    if !bytes.is_empty() {
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr as *mut u8, bytes.len()) };
    } else {
        unsafe { std::ptr::write(ptr as *mut u8, 0) };
    }
    let _ = unsafe { GlobalUnlock(hmem) };
    if let Err(err) = unsafe { SetClipboardData(format, Some(HANDLE(hmem.0))) } {
        let _ = unsafe { GlobalFree(Some(hmem)) };
        return Err(err.into());
    }
    Ok(())
}

fn write_clipboard_formats(formats: &[(u32, Vec<u8>)]) -> anyhow::Result<()> {
    unsafe { EmptyClipboard() }?;
    for (fmt, bytes) in formats {
        set_clipboard_format_raw(*fmt, bytes)?;
    }
    Ok(())
}

fn write_clipboard_unicode(text: &str) -> anyhow::Result<()> {
    let normalized = normalize_line_endings_for_paste(text);
    let mut units: Vec<u16> = normalized.encode_utf16().collect();
    units.push(0);
    let mut bytes = Vec::with_capacity(units.len() * 2);
    for u in units {
        bytes.extend_from_slice(&u.to_le_bytes());
    }
    unsafe { EmptyClipboard() }?;
    set_clipboard_format_raw(CF_UNICODETEXT, &bytes)
}

pub fn copy_to_clipboard(text: &str) -> anyhow::Result<()> {
    let _lock = ClipboardLock::acquire()?;
    write_clipboard_unicode(text)
}

pub fn read_clipboard_text() -> Option<String> {
    let _lock = ClipboardLock::acquire().ok()?;
    let bytes = read_clipboard_raw(CF_UNICODETEXT)?;
    if bytes.len() < 2 {
        return None;
    }
    let units: Vec<u16> = bytes
        .chunks_exact(2)
        .map(|chunk| u16::from_le_bytes([chunk[0], chunk[1]]))
        .take_while(|&u| u != 0)
        .collect();
    let text = String::from_utf16(&units).ok()?;
    if text.is_empty() {
        None
    } else {
        Some(text)
    }
}

enum PriorClipboard {
    Formats(Vec<(u32, Vec<u8>)>),
    Empty,
    Unsupported,
}

fn collect_clipboard_formats_with<F>(mut next_fmt: F) -> Result<Vec<u32>, ()>
where
    F: FnMut(u32) -> Result<u32, ()>,
{
    let mut present = Vec::new();
    let mut fmt = 0u32;
    loop {
        let next = next_fmt(fmt)?;
        if next == 0 {
            return Ok(present);
        }
        present.push(next);
        fmt = next;
    }
}

fn capture_prior_clipboard_locked() -> PriorClipboard {
    let Ok(present) = collect_clipboard_formats_with(|fmt| {
        unsafe { SetLastError(ERROR_SUCCESS) };
        let next = unsafe { EnumClipboardFormats(fmt) };
        if next == 0 && unsafe { GetLastError() } != ERROR_SUCCESS {
            Err(())
        } else {
            Ok(next)
        }
    }) else {
        return PriorClipboard::Unsupported;
    };
    if present.is_empty() {
        return PriorClipboard::Empty;
    }
    let has_dib = present.contains(&CF_DIB) || present.contains(&CF_DIBV5);
    let has_unicode = present.contains(&CF_UNICODETEXT);
    let mut saved = Vec::new();
    for f in present {
        // Skip OS-synthesized companion handles when their authoritative representation is captured.
        if ((f == CF_BITMAP || f == CF_PALETTE) && has_dib)
            || ((f == CF_TEXT || f == CF_OEMTEXT) && has_unicode)
        {
            continue;
        }
        if !matches!(
            f,
            CF_TEXT | CF_OEMTEXT | CF_DIB | CF_UNICODETEXT | CF_HDROP | CF_LOCALE | CF_DIBV5
        ) {
            return PriorClipboard::Unsupported;
        }
        let Some(bytes) = read_clipboard_raw(f) else {
            return PriorClipboard::Unsupported;
        };
        saved.push((f, bytes));
    }
    if saved.is_empty() {
        PriorClipboard::Unsupported
    } else {
        PriorClipboard::Formats(saved)
    }
}

fn focus_target_intact(
    baseline_hwnd: isize,
    baseline_focus_hwnd: isize,
    auto_send_check: Option<&dyn Fn() -> bool>,
) -> bool {
    if !target_window_still_focused(Some(baseline_hwnd)) {
        return false;
    }
    if baseline_focus_hwnd != 0
        && crate::win32::context::window_focus_hwnd(baseline_hwnd) != baseline_focus_hwnd
    {
        return false;
    }
    auto_send_check.map(|f| f()).unwrap_or(true)
}

#[allow(clippy::too_many_arguments)]
fn finish_unicode_stage<FBuild, FReady, FSend, FCopy, FEnterCheck, FEnter>(
    text: &str,
    keep_clipboard: bool,
    auto_send: bool,
    method_used: &'static str,
    build_inputs: FBuild,
    pre_dispatch: FReady,
    send_chunks: FSend,
    mut copy_fn: FCopy,
    can_auto_send: FEnterCheck,
    do_enter: FEnter,
) -> PasteOutcome
where
    FBuild: FnOnce(&str) -> Vec<INPUT>,
    FReady: FnOnce() -> bool,
    FSend: FnOnce(&[INPUT]) -> bool,
    FCopy: FnMut(&str) -> bool,
    FEnterCheck: FnOnce() -> bool,
    FEnter: FnOnce() -> bool,
{
    let inputs = build_inputs(text);
    if !pre_dispatch() {
        let copied = copy_fn(text);
        return PasteOutcome {
            copied_to_clipboard: copied,
            pasted: false,
            auto_sent: false,
            method_used: "clipboard-only-target-changed",
        };
    }
    let pasted = if inputs.is_empty() {
        true
    } else {
        send_chunks(&inputs)
    };
    if !pasted {
        let copied = copy_fn(text);
        return PasteOutcome {
            copied_to_clipboard: copied,
            pasted: false,
            auto_sent: false,
            method_used: "clipboard-only-target-changed",
        };
    }
    let copied = if keep_clipboard { copy_fn(text) } else { false };
    let auto_sent = if auto_send && can_auto_send() {
        do_enter()
    } else {
        false
    };
    PasteOutcome {
        copied_to_clipboard: copied,
        pasted: true,
        auto_sent,
        method_used,
    }
}

fn send_unicode_with_guard(
    text: &str,
    keep_clipboard: bool,
    auto_send: bool,
    method_used: &'static str,
    guard: &DeliveryGuard<'_>,
) -> PasteOutcome {
    let baseline_hwnd = guard
        .expected_hwnd
        .filter(|&h| h != 0)
        .unwrap_or_else(|| unsafe { GetForegroundWindow() }.0 as isize);
    let baseline_focus_hwnd = crate::win32::context::window_focus_hwnd(baseline_hwnd);
    let expected_hwnd = guard.expected_hwnd;
    let pre_dispatch_check = guard.pre_dispatch_check;
    let auto_send_check = guard.auto_send_check;
    finish_unicode_stage(
        text,
        keep_clipboard,
        auto_send,
        method_used,
        build_unicode_inputs,
        || {
            let current_hwnd = unsafe { GetForegroundWindow() }.0 as isize;
            let validator_ok = pre_dispatch_check.map(|f| f()).unwrap_or(true);
            evaluate_pre_dispatch(expected_hwnd, current_hwnd, validator_ok)
        },
        |inputs| send_unicode_inputs_checked(inputs, expected_hwnd),
        |t| copy_to_clipboard(t).is_ok(),
        || {
            std::thread::sleep(Duration::from_millis(25));
            focus_target_intact(baseline_hwnd, baseline_focus_hwnd, auto_send_check)
        },
        send_enter_key,
    )
}

#[allow(clippy::too_many_arguments)]
fn finish_ctrl_v_stage<FReady, FClip, FTarget, FCtrlV, FEnter, FRestore>(
    keep_clipboard: bool,
    auto_send: bool,
    pre_dispatch: FReady,
    clipboard_still_ours: FClip,
    target_still_focused: FTarget,
    do_ctrl_v: FCtrlV,
    do_enter: FEnter,
    spawn_restore: FRestore,
) -> PasteOutcome
where
    FReady: FnOnce() -> bool,
    FClip: FnOnce() -> bool,
    FTarget: FnOnce() -> bool,
    FCtrlV: FnOnce() -> bool,
    FEnter: FnOnce() -> bool,
    FRestore: FnOnce(),
{
    if !pre_dispatch() {
        // Text was already placed on clipboard; keep it there and skip Ctrl+V / Enter / restore.
        return PasteOutcome {
            copied_to_clipboard: true,
            pasted: false,
            auto_sent: false,
            method_used: "clipboard-only-target-changed",
        };
    }
    // Last check before Ctrl+V: something else was copied since we staged the text. Pasting
    // now would insert that instead, so leave the newer clipboard alone and paste nothing.
    if !clipboard_still_ours() {
        return PasteOutcome {
            copied_to_clipboard: false,
            pasted: false,
            auto_sent: false,
            method_used: "none-clipboard-changed",
        };
    }
    let pasted = do_ctrl_v();
    let auto_sent = if pasted && auto_send && target_still_focused() {
        do_enter()
    } else {
        false
    };
    if !keep_clipboard {
        spawn_restore();
    }
    PasteOutcome {
        copied_to_clipboard: keep_clipboard,
        pasted,
        auto_sent,
        method_used: "clipboard-ctrl-v",
    }
}

/// Copies and/or pastes dictated text into the currently focused Windows control.
/// Atomically snapshots and restores all supported prior clipboard formats under `OpenClipboard`,
/// falling back to direct keystroke delivery whenever unsupported formats would otherwise be lost.
pub fn deliver_text(
    text: &str,
    auto_paste: bool,
    keep_clipboard: bool,
    auto_send: bool,
    mode: PasteDeliveryMode,
) -> anyhow::Result<PasteOutcome> {
    deliver_text_with_guard(
        text,
        auto_paste,
        keep_clipboard,
        auto_send,
        mode,
        DeliveryGuard::default(),
    )
}

/// Guarded variant of [`deliver_text`] that verifies `guard.expected_hwnd`,
/// `guard.pre_dispatch_check`, and `guard.auto_send_check` right before sending `Ctrl+V`,
/// Unicode keystrokes, or `Enter`.
pub fn deliver_text_with_guard(
    text: &str,
    auto_paste: bool,
    keep_clipboard: bool,
    auto_send: bool,
    mode: PasteDeliveryMode,
    guard: DeliveryGuard<'_>,
) -> anyhow::Result<PasteOutcome> {
    if !auto_paste {
        if keep_clipboard {
            copy_to_clipboard(text)?;
        }
        return Ok(PasteOutcome {
            copied_to_clipboard: keep_clipboard,
            pasted: false,
            auto_sent: false,
            method_used: if keep_clipboard { "clipboard-only" } else { "none" },
        });
    }

    let use_keystroke = matches!(mode, PasteDeliveryMode::Keystroke)
        || (matches!(mode, PasteDeliveryMode::Automatic) && text.len() <= 24 && !text.contains('\n'));

    if use_keystroke {
        return Ok(send_unicode_with_guard(
            text,
            keep_clipboard,
            auto_send,
            "unicode-sendinput",
            &guard,
        ));
    }

    let captured = {
        let _lock = ClipboardLock::acquire()?;
        let prior = if !keep_clipboard {
            capture_prior_clipboard_locked()
        } else {
            PriorClipboard::Empty
        };
        if !keep_clipboard && matches!(prior, PriorClipboard::Unsupported) {
            None
        } else {
            if let Err(err) = write_clipboard_unicode(text) {
                match &prior {
                    PriorClipboard::Formats(formats) => {
                        let _ = write_clipboard_formats(formats);
                    }
                    PriorClipboard::Empty => {
                        let _ = unsafe { EmptyClipboard() };
                    }
                    PriorClipboard::Unsupported => {}
                }
                return Err(err);
            }
            let seq = unsafe { GetClipboardSequenceNumber() };
            Some((prior, seq))
        }
    };

    let Some((prior, seq_after_set)) = captured else {
        // Unsupported clipboard format present and keep_clipboard is false: paste via Unicode
        // keystrokes rather than calling EmptyClipboard() and losing the user's clipboard data.
        return Ok(send_unicode_with_guard(
            text,
            false,
            auto_send,
            "unicode-sendinput-preserve-clipboard",
            &guard,
        ));
    };

    std::thread::sleep(Duration::from_millis(18));
    let expected_hwnd = guard.expected_hwnd;
    let pre_dispatch_check = guard.pre_dispatch_check;
    let auto_send_check = guard.auto_send_check;
    let baseline_hwnd = expected_hwnd
        .filter(|&h| h != 0)
        .unwrap_or_else(|| unsafe { GetForegroundWindow() }.0 as isize);
    let baseline_focus_hwnd = crate::win32::context::window_focus_hwnd(baseline_hwnd);
    Ok(finish_ctrl_v_stage(
        keep_clipboard,
        auto_send,
        || {
            let fg = unsafe { GetForegroundWindow() }.0 as isize;
            let ok = pre_dispatch_check.map(|f| f()).unwrap_or(true);
            evaluate_pre_dispatch(expected_hwnd, fg, ok)
        },
        || {
            // Clipboard managers can re-post the same text, which bumps the sequence too.
            let live_seq = unsafe { GetClipboardSequenceNumber() };
            live_seq == seq_after_set
                || read_clipboard_text().is_some_and(|live| {
                    normalize_line_endings_for_paste(&live) == normalize_line_endings_for_paste(text)
                })
        },
        || {
            std::thread::sleep(Duration::from_millis(35));
            focus_target_intact(baseline_hwnd, baseline_focus_hwnd, auto_send_check)
        },
        send_ctrl_v,
        send_enter_key,
        || {
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(280));
                let Ok(_lock) = ClipboardLock::acquire() else {
                    return;
                };
                if unsafe { GetClipboardSequenceNumber() } != seq_after_set {
                    return;
                }
                match prior {
                    PriorClipboard::Formats(formats) => {
                        let _ = write_clipboard_formats(&formats);
                    }
                    PriorClipboard::Empty => {
                        let _ = unsafe { EmptyClipboard() };
                    }
                    PriorClipboard::Unsupported => {}
                }
            });
        },
    ))
}

/// Simple token diff after paste to detect manual user corrections (e.g. "kuber netes" -> "Kubernetes").
pub fn extract_post_paste_corrections(before_text: &str, after_text: &str) -> Vec<(String, String)> {
    let before_words: Vec<&str> = before_text.split_whitespace().collect();
    let after_words: Vec<&str> = after_text.split_whitespace().collect();
    if before_words.len() != after_words.len() || before_words.is_empty() {
        return Vec::new();
    }

    let mut corrections = Vec::new();
    for (b, a) in before_words.iter().zip(after_words.iter()) {
        let clean_b = b.trim_matches(|c: char| !c.is_alphanumeric());
        let clean_a = a.trim_matches(|c: char| !c.is_alphanumeric());
        if !clean_b.is_empty()
            && !clean_a.is_empty()
            && clean_b != clean_a
            && clean_a.len() <= 40
            && clean_b.len() <= 40
        {
            corrections.push((clean_b.to_string(), clean_a.to_string()));
        }
    }
    corrections
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_crlf_cleanly() {
        assert_eq!(
            normalize_line_endings_for_paste("line 1\nline 2\r\nline 3"),
            "line 1\r\nline 2\r\nline 3"
        );
    }

    #[test]
    fn extracts_single_word_corrections() {
        let pairs = extract_post_paste_corrections(
            "Meet with Jon at Resonent tomorrow",
            "Meet with John at Resonant tomorrow",
        );
        assert_eq!(
            pairs,
            vec![
                ("Jon".to_string(), "John".to_string()),
                ("Resonent".to_string(), "Resonant".to_string()),
            ]
        );
    }

    #[test]
    fn win32_clipboard_lock_writes_reads_and_restores_atomically() {
        let _lock = ClipboardLock::acquire().expect("acquire owner HWND clipboard lock");
        let host_prior = capture_prior_clipboard_locked();
        if !matches!(host_prior, PriorClipboard::Unsupported) {
            write_clipboard_unicode("Resonant owner HWND clipboard test").expect("write UTF-16");
            match capture_prior_clipboard_locked() {
                PriorClipboard::Formats(formats) => {
                    let utf16 = formats
                        .iter()
                        .find(|(fmt, _)| *fmt == CF_UNICODETEXT)
                        .map(|(_, b)| b.clone())
                        .expect("CF_UNICODETEXT captured");
                    let u16s: Vec<u16> = utf16
                        .chunks_exact(2)
                        .map(|c| u16::from_le_bytes([c[0], c[1]]))
                        .collect();
                    let decoded = String::from_utf16_lossy(&u16s);
                    assert!(decoded.starts_with("Resonant owner HWND clipboard test"));
                }
                _ => panic!("expected captured clipboard formats"),
            }
            match host_prior {
                PriorClipboard::Formats(fmts) => write_clipboard_formats(&fmts).unwrap(),
                PriorClipboard::Empty => unsafe { EmptyClipboard() }.unwrap(),
                PriorClipboard::Unsupported => {}
            }
        }
    }

    #[test]
    fn enum_error_is_unsupported_while_clean_zero_is_empty() {
        let empty = collect_clipboard_formats_with(|_| Ok(0));
        assert_eq!(empty, Ok(Vec::new()));

        let failed_first = collect_clipboard_formats_with(|_| Err(()));
        assert_eq!(failed_first, Err(()));

        let mut seq = [Ok(CF_UNICODETEXT), Ok(1), Err(())].into_iter();
        let failed_mid = collect_clipboard_formats_with(|_| seq.next().unwrap());
        assert_eq!(failed_mid, Err(()));

        let mut multi = [Ok(CF_UNICODETEXT), Ok(16), Ok(0)].into_iter();
        let formats = collect_clipboard_formats_with(|_| multi.next().unwrap());
        assert_eq!(formats, Ok(vec![CF_UNICODETEXT, 16]));
    }

    #[test]
    fn inter_chunk_typing_guard_aborts_after_first_chunk_on_focus_or_keystroke() {
        assert!(!should_abort_inter_chunk(0, true, 100, 200));
        assert!(!should_abort_inter_chunk(1, false, 100, 100));
        assert!(should_abort_inter_chunk(1, true, 100, 100));
        assert!(should_abort_inter_chunk(1, false, 100, 101));

        // Explicit target checks chunk 0 too when focus has already moved.
        assert!(should_abort_unicode_dispatch(0, true, true, 100, 100));
        assert!(!should_abort_unicode_dispatch(0, true, false, 100, 100));
    }

    #[test]
    fn pre_dispatch_evaluation_and_ctrl_v_stage_abort_preserve_clipboard() {
        assert!(evaluate_pre_dispatch(None, 42, true));
        assert!(!evaluate_pre_dispatch(None, 42, false));
        assert!(evaluate_pre_dispatch(Some(0), 42, true));
        assert!(evaluate_pre_dispatch(Some(42), 42, true));
        assert!(!evaluate_pre_dispatch(Some(42), 99, true));
        assert!(!evaluate_pre_dispatch(Some(42), 42, false));

        let mut sent_ctrl_v = false;
        let mut sent_enter = false;
        let mut restored = false;
        let aborted = finish_ctrl_v_stage(
            false,
            true,
            || false,
            || true,
            || true,
            || {
                sent_ctrl_v = true;
                true
            },
            || {
                sent_enter = true;
                true
            },
            || {
                restored = true;
            },
        );
        assert!(!sent_ctrl_v);
        assert!(!sent_enter);
        assert!(!restored);
        assert!(aborted.copied_to_clipboard);
        assert!(!aborted.pasted);
        assert!(!aborted.auto_sent);
        assert_eq!(aborted.method_used, "clipboard-only-target-changed");

        let mut ok_ctrl_v = false;
        let mut ok_enter = false;
        let mut ok_restore = false;
        let dispatched = finish_ctrl_v_stage(
            false,
            true,
            || true,
            || true,
            || true,
            || {
                ok_ctrl_v = true;
                true
            },
            || {
                ok_enter = true;
                true
            },
            || {
                ok_restore = true;
            },
        );
        assert!(ok_ctrl_v);
        assert!(ok_enter);
        assert!(ok_restore);
        assert!(!dispatched.copied_to_clipboard);
        assert!(dispatched.pasted);
        assert!(dispatched.auto_sent);
        assert_eq!(dispatched.method_used, "clipboard-ctrl-v");

        // Ctrl+V: intra-window control drift suppresses Enter even when pasted == true.
        let mut ctrl_v_suppressed_enter = false;
        let blocked_enter = finish_ctrl_v_stage(
            false,
            true,
            || true,
            || true,
            || false,
            || true,
            || {
                ctrl_v_suppressed_enter = true;
                true
            },
            || {},
        );
        assert!(blocked_enter.pasted);
        assert!(!blocked_enter.auto_sent);
        assert!(!ctrl_v_suppressed_enter);
    }

    #[test]
    fn a_newer_clipboard_stops_paste_enter_and_restore() {
        let touched = std::cell::Cell::new(false);
        let touch = || {
            touched.set(true);
            true
        };
        let outcome = finish_ctrl_v_stage(
            false,
            true,
            || true,
            || false,
            || true,
            touch,
            touch,
            || {
                touch();
            },
        );
        assert!(!touched.get());
        assert!(!outcome.pasted && !outcome.copied_to_clipboard && !outcome.auto_sent);
    }

    #[test]
    fn unicode_stage_validates_after_buffer_prep_copies_on_abort_and_guards_enter() {
        // 1. Pre-dispatch validator must run AFTER build_inputs, and abort copies even when keep_clipboard == false.
        let events = std::cell::RefCell::new(Vec::new());
        let mut copied_text = None;
        let mut sent_inputs = false;
        let aborted = finish_unicode_stage(
            "HELLO",
            false,
            true,
            "unicode-sendinput",
            |t| {
                events.borrow_mut().push("build");
                build_unicode_inputs(t)
            },
            || {
                events.borrow_mut().push("validate");
                false
            },
            |_| {
                sent_inputs = true;
                true
            },
            |t| {
                copied_text = Some(t.to_string());
                true
            },
            || true,
            || true,
        );
        assert_eq!(*events.borrow(), vec!["build", "validate"]);
        assert!(!sent_inputs);
        assert!(!aborted.pasted);
        assert!(!aborted.auto_sent);
        assert!(aborted.copied_to_clipboard);
        assert_eq!(copied_text.as_deref(), Some("HELLO"));
        assert_eq!(aborted.method_used, "clipboard-only-target-changed");

        // 2. Interrupted mid-chunk Unicode dispatch falls back to clipboard even when keep_clipboard == false.
        let mut copied_on_interrupt = None;
        let mut enter_after_interrupt = false;
        let interrupted = finish_unicode_stage(
            "WORLD",
            false,
            true,
            "unicode-sendinput",
            build_unicode_inputs,
            || true,
            |_| false,
            |t| {
                copied_on_interrupt = Some(t.to_string());
                true
            },
            || true,
            || {
                enter_after_interrupt = true;
                true
            },
        );
        assert!(!interrupted.pasted);
        assert!(!interrupted.auto_sent);
        assert!(interrupted.copied_to_clipboard);
        assert_eq!(copied_on_interrupt.as_deref(), Some("WORLD"));
        assert!(!enter_after_interrupt);
        assert_eq!(interrupted.method_used, "clipboard-only-target-changed");

        // 3. Control focus drift before Enter suppresses auto_send on Unicode path too.
        let mut enter_called = false;
        let enter_blocked = finish_unicode_stage(
            "OK",
            false,
            true,
            "unicode-sendinput",
            build_unicode_inputs,
            || true,
            |_| true,
            |_| true,
            || false,
            || {
                enter_called = true;
                true
            },
        );
        assert!(enter_blocked.pasted);
        assert!(!enter_blocked.auto_sent);
        assert!(!enter_called);
        assert_eq!(enter_blocked.method_used, "unicode-sendinput");
    }
}
