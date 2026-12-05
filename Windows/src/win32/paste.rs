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
    CreateWindowExW, DestroyWindow, HWND_MESSAGE, WINDOW_EX_STYLE, WINDOW_STYLE,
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

fn send_unicode_text(text: &str) -> bool {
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
    if inputs.is_empty() {
        return true;
    }
    let mut ok = true;
    for chunk in inputs.chunks(64) {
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
        let pasted = send_unicode_text(text);
        if keep_clipboard {
            let _ = copy_to_clipboard(text);
        }
        let auto_sent = if pasted && auto_send {
            std::thread::sleep(Duration::from_millis(25));
            send_enter_key()
        } else {
            false
        };
        return Ok(PasteOutcome {
            copied_to_clipboard: keep_clipboard,
            pasted,
            auto_sent,
            method_used: "unicode-sendinput",
        });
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
        let pasted = send_unicode_text(text);
        let auto_sent = if pasted && auto_send {
            std::thread::sleep(Duration::from_millis(25));
            send_enter_key()
        } else {
            false
        };
        return Ok(PasteOutcome {
            copied_to_clipboard: false,
            pasted,
            auto_sent,
            method_used: "unicode-sendinput-preserve-clipboard",
        });
    };

    std::thread::sleep(Duration::from_millis(18));
    let pasted = send_ctrl_v();

    let auto_sent = if pasted && auto_send {
        std::thread::sleep(Duration::from_millis(35));
        send_enter_key()
    } else {
        false
    };

    if !keep_clipboard {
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
    }

    Ok(PasteOutcome {
        copied_to_clipboard: keep_clipboard,
        pasted,
        auto_sent,
        method_used: "clipboard-ctrl-v",
    })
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
}
