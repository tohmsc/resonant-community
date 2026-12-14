use std::collections::HashMap;

use anyhow::Context;
use muda::{CheckMenuItem, Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem, Submenu};
use tray_icon::{Icon, TrayIcon, TrayIconBuilder, TrayIconEvent};

const TRAY_IDLE_PNG: &[u8] = include_bytes!("../../assets/tray_idle.png");
const TRAY_RECORDING_PNG: &[u8] = include_bytes!("../../assets/tray_recording.png");
const TRAY_MEETING_PNG: &[u8] = include_bytes!("../../assets/tray_meeting.png");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayVisualState {
    Idle,
    Recording,
    Meeting,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrayMenuContext {
    pub is_dictating: bool,
    pub is_meeting_recording: bool,
    pub meeting_paused: bool,
    pub meeting_title: Option<String>,
    pub has_last_transcript: bool,
    pub mic_selection: String,
    pub mics: Vec<(String, String)>, // (uid, name)
    /// The style in use, or `None` while only the Glass Pill is offered.
    pub indicator_style: Option<String>,
    pub has_custom_indicator_position: bool,
    pub transcription_language: String,
    pub primed_languages: Vec<String>,
}

impl Default for TrayMenuContext {
    fn default() -> Self {
        Self {
            is_dictating: false,
            is_meeting_recording: false,
            meeting_paused: false,
            meeting_title: None,
            has_last_transcript: false,
            mic_selection: "automatic".to_string(),
            mics: Vec::new(),
            indicator_style: None,
            has_custom_indicator_position: false,
            transcription_language: "auto".to_string(),
            primed_languages: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TrayAction {
    OpenMain,
    ToggleDictation,
    StartMemo,
    PasteLastTranscript,
    ToggleMeeting,
    ToggleMeetingPause,
    BookmarkMeeting,
    OpenCompanion,
    SelectMicrophone(String),
    SelectIndicatorStyle(String),
    ResetIndicatorPosition,
    SelectLanguage(String),
    OpenSettings,
    CheckForUpdates,
    Quit,
}

const INDICATOR_STYLE_OPTIONS: &[(&str, &str)] = &[
    ("bottomPill", "Bottom Pill"),
    ("glassOrb", "Glass Orb"),
    ("notch", "Top Bar"),
    ("caretDot", "Caret Dot"),
    ("bezelSlit", "Bezel Slit"),
    ("leftMarginSliver", "Left Margin Sliver"),
    ("cornerChamfer", "Corner Chamfer"),
    ("windowCornerPip", "Window Corner Pip"),
    ("menuBarGlyph", "System Tray Glyph"),
];

struct MenuIds {
    open: MenuId,
    dictate: MenuId,
    memo: MenuId,
    paste_last: MenuId,
    meeting: MenuId,
    meeting_pause: MenuId,
    meeting_bookmark: MenuId,
    meeting_companion: MenuId,
    mic_items: HashMap<MenuId, String>,
    indicator_items: HashMap<MenuId, String>,
    reset_indicator_position: MenuId,
    language_items: HashMap<MenuId, String>,
    settings: MenuId,
    updates: MenuId,
    quit: MenuId,
}

/// Windows menus use sentence case (Microsoft style); long meeting titles are cut so the
/// menu stays a readable width.
fn short_title(title: &str) -> String {
    let t = title.trim();
    if t.chars().count() <= 32 {
        t.to_string()
    } else {
        format!("{}\u{2026}", t.chars().take(31).collect::<String>().trim_end())
    }
}

fn short_language_badge(code: &str) -> String {
    let normalized = code.trim().to_ascii_lowercase();
    if normalized.is_empty() || normalized == "auto" {
        "Auto".to_string()
    } else {
        normalized
            .split(['-', '_'])
            .next()
            .unwrap_or(&normalized)
            .to_ascii_uppercase()
    }
}

fn language_display_name(code: &str) -> String {
    let normalized = code.trim().to_ascii_lowercase();
    if normalized.is_empty() || normalized == "auto" {
        return "Auto-detect".to_string();
    }
    let base = normalized.split(['-', '_']).next().unwrap_or(&normalized);
    let label = match base {
        "en" => "English",
        "de" => "German",
        "fr" => "French",
        "es" => "Spanish",
        "it" => "Italian",
        "pt" => "Portuguese",
        "nl" => "Dutch",
        "sv" => "Swedish",
        "da" => "Danish",
        "fi" => "Finnish",
        "nb" | "no" => "Norwegian",
        "pl" => "Polish",
        "cs" => "Czech",
        "el" => "Greek",
        "hu" => "Hungarian",
        "ro" => "Romanian",
        "ru" => "Russian",
        "uk" => "Ukrainian",
        "tr" => "Turkish",
        "ar" => "Arabic",
        "hi" => "Hindi",
        "ja" => "Japanese",
        "ko" => "Korean",
        "zh" => "Chinese",
        "vi" => "Vietnamese",
        _ => return base.to_ascii_uppercase(),
    };
    format!("{label} ({})", base.to_ascii_uppercase())
}

fn build_tray_menu(ctx: &TrayMenuContext) -> anyhow::Result<(Menu, MenuIds)> {
    let menu = Menu::new();
    let item_open = MenuItem::new("Open Resonant", true, None);
    let dict_label = if ctx.is_dictating {
        "Stop dictation"
    } else {
        "Start dictation"
    };
    let item_dictate = MenuItem::new(dict_label, true, None);
    let item_memo = MenuItem::new("Record a voice memo", !ctx.is_dictating, None);
    let item_paste = MenuItem::new("Paste last transcript", ctx.has_last_transcript, None);

    let meeting_label = if ctx.is_meeting_recording {
        match ctx.meeting_title.as_deref().filter(|t| !t.trim().is_empty()) {
            Some(title) => format!("Stop recording \u{201c}{}\u{201d}", short_title(title)),
            None => "Stop recording the meeting".to_string(),
        }
    } else {
        "Record a meeting".to_string()
    };
    let item_meeting = MenuItem::new(&meeting_label, true, None);
    let pause_label = if ctx.meeting_paused {
        "Resume recording"
    } else {
        "Pause recording"
    };
    let item_meeting_pause = MenuItem::new(pause_label, ctx.is_meeting_recording, None);
    let item_meeting_bookmark = MenuItem::new(
        "Bookmark this moment",
        ctx.is_meeting_recording && !ctx.meeting_paused,
        None,
    );
    let item_meeting_companion =
        MenuItem::new("Open meeting companion", ctx.is_meeting_recording, None);

    let mut mic_items = HashMap::new();
    let mic_sub = Submenu::new("Microphone", true);
    let auto_item = CheckMenuItem::new(
        "Automatic",
        true,
        ctx.mic_selection == "automatic",
        None,
    );
    mic_items.insert(auto_item.id().clone(), "automatic".to_string());
    mic_sub.append(&auto_item)?;

    let sys_item = CheckMenuItem::new(
        "System default",
        true,
        ctx.mic_selection == "systemDefault",
        None,
    );
    mic_items.insert(sys_item.id().clone(), "systemDefault".to_string());
    mic_sub.append(&sys_item)?;

    if !ctx.mics.is_empty() {
        mic_sub.append(&PredefinedMenuItem::separator())?;
        for (uid, name) in &ctx.mics {
            let item = CheckMenuItem::new(name, true, ctx.mic_selection == *uid, None);
            mic_items.insert(item.id().clone(), uid.clone());
            mic_sub.append(&item)?;
        }
    }

    let mut indicator_items = HashMap::new();
    let ind_sub = Submenu::new("Dictation indicator", true);
    for (id, label) in INDICATOR_STYLE_OPTIONS {
        let item = CheckMenuItem::new(*label, true, ctx.indicator_style.as_deref() == Some(*id), None);
        indicator_items.insert(item.id().clone(), (*id).to_string());
        ind_sub.append(&item)?;
    }
    let item_reset_ind_pos = MenuItem::new(
        "Reset indicator position",
        ctx.has_custom_indicator_position,
        None,
    );
    if ctx.indicator_style.is_some() {
        ind_sub.append(&PredefinedMenuItem::separator())?;
        ind_sub.append(&item_reset_ind_pos)?;
    }

    let active_lang = {
        let trimmed = ctx.transcription_language.trim().to_ascii_lowercase();
        if trimmed.is_empty() {
            "auto".to_string()
        } else {
            trimmed
        }
    };
    let mut language_items = HashMap::new();
    let lang_sub = Submenu::new(
        format!("Language: {}", short_language_badge(&active_lang)),
        true,
    );
    let auto_lang_item = CheckMenuItem::new("Auto-detect", true, active_lang == "auto", None);
    language_items.insert(auto_lang_item.id().clone(), "auto".to_string());
    lang_sub.append(&auto_lang_item)?;

    let mut listed_langs: Vec<String> = ctx.primed_languages.clone();
    if listed_langs.is_empty() {
        listed_langs.push("en".to_string());
    }
    if active_lang != "auto" && !listed_langs.iter().any(|c| c == &active_lang) {
        listed_langs.push(active_lang.clone());
    }
    if !listed_langs.is_empty() {
        lang_sub.append(&PredefinedMenuItem::separator())?;
        for code in listed_langs {
            let item = CheckMenuItem::new(
                language_display_name(&code),
                true,
                active_lang == code,
                None,
            );
            language_items.insert(item.id().clone(), code);
            lang_sub.append(&item)?;
        }
    }

    let item_settings = MenuItem::new("Settings…", true, None);
    let item_updates = MenuItem::new("Check for updates…", true, None);
    let item_quit = MenuItem::new("Quit Resonant", true, None);

    let ids = MenuIds {
        open: item_open.id().clone(),
        dictate: item_dictate.id().clone(),
        memo: item_memo.id().clone(),
        paste_last: item_paste.id().clone(),
        meeting: item_meeting.id().clone(),
        meeting_pause: item_meeting_pause.id().clone(),
        meeting_bookmark: item_meeting_bookmark.id().clone(),
        meeting_companion: item_meeting_companion.id().clone(),
        mic_items,
        indicator_items,
        reset_indicator_position: item_reset_ind_pos.id().clone(),
        language_items,
        settings: item_settings.id().clone(),
        updates: item_updates.id().clone(),
        quit: item_quit.id().clone(),
    };

    menu.append(&item_open)?;
    menu.append(&PredefinedMenuItem::separator())?;
    menu.append(&item_dictate)?;
    menu.append(&item_memo)?;
    menu.append(&item_paste)?;
    menu.append(&PredefinedMenuItem::separator())?;
    menu.append(&item_meeting)?;
    menu.append(&item_meeting_pause)?;
    menu.append(&item_meeting_bookmark)?;
    menu.append(&item_meeting_companion)?;
    menu.append(&PredefinedMenuItem::separator())?;
    menu.append(&mic_sub)?;
    if ctx.indicator_style.is_some() {
        menu.append(&ind_sub)?;
    } else {
        // Glass Pill only (the Mac default): dragging still moves it, so keep the reset.
        menu.append(&item_reset_ind_pos)?;
    }
    menu.append(&lang_sub)?;
    menu.append(&PredefinedMenuItem::separator())?;
    menu.append(&item_settings)?;
    menu.append(&item_updates)?;
    menu.append(&item_quit)?;

    Ok((menu, ids))
}

pub struct TrayController {
    tray: TrayIcon,
    icon_idle: Icon,
    icon_recording: Icon,
    icon_meeting: Icon,
    ids: MenuIds,
    last_ctx: TrayMenuContext,
}

impl TrayController {
    pub fn new() -> anyhow::Result<Self> {
        let icon_idle = decode_tray_icon(TRAY_IDLE_PNG)?;
        let icon_recording = decode_tray_icon(TRAY_RECORDING_PNG)?;
        let icon_meeting = decode_tray_icon(TRAY_MEETING_PNG)?;

        let ctx = TrayMenuContext::default();
        let (menu, ids) = build_tray_menu(&ctx)?;

        let tray = TrayIconBuilder::new()
            .with_menu(Box::new(menu))
            .with_tooltip("Resonant")
            .with_icon(icon_idle.clone())
            .build()
            .context("Failed to create Windows system tray icon")?;

        Ok(Self {
            tray,
            icon_idle,
            icon_recording,
            icon_meeting,
            ids,
            last_ctx: ctx,
        })
    }

    pub fn set_state(&self, state: TrayVisualState) {
        let (icon, tooltip) = match state {
            TrayVisualState::Idle => (&self.icon_idle, "Resonant"),
            TrayVisualState::Recording => (&self.icon_recording, "Resonant — Dictating"),
            TrayVisualState::Meeting => (&self.icon_meeting, "Resonant — Recording meeting"),
        };
        let _ = self.tray.set_icon(Some(icon.clone()));
        let _ = self.tray.set_tooltip(Some(tooltip));
    }

    pub fn sync_context(&mut self, ctx: TrayMenuContext) {
        if ctx == self.last_ctx {
            return;
        }
        if let Ok((menu, ids)) = build_tray_menu(&ctx) {
            self.tray.set_menu(Some(Box::new(menu)));
            self.ids = ids;
            self.last_ctx = ctx;
        }
    }

    pub fn poll_actions(&self) -> Vec<TrayAction> {
        let mut actions = Vec::new();
        while let Ok(ev) = TrayIconEvent::receiver().try_recv() {
            if matches!(
                ev,
                TrayIconEvent::Click {
                    button: tray_icon::MouseButton::Left,
                    button_state: tray_icon::MouseButtonState::Up,
                    ..
                } | TrayIconEvent::DoubleClick { .. }
            ) {
                actions.push(TrayAction::OpenMain);
            }
        }
        while let Ok(ev) = MenuEvent::receiver().try_recv() {
            if ev.id == self.ids.open {
                actions.push(TrayAction::OpenMain);
            } else if ev.id == self.ids.dictate {
                actions.push(TrayAction::ToggleDictation);
            } else if ev.id == self.ids.memo {
                actions.push(TrayAction::StartMemo);
            } else if ev.id == self.ids.paste_last {
                actions.push(TrayAction::PasteLastTranscript);
            } else if ev.id == self.ids.meeting {
                actions.push(TrayAction::ToggleMeeting);
            } else if ev.id == self.ids.meeting_pause {
                actions.push(TrayAction::ToggleMeetingPause);
            } else if ev.id == self.ids.meeting_bookmark {
                actions.push(TrayAction::BookmarkMeeting);
            } else if ev.id == self.ids.meeting_companion {
                actions.push(TrayAction::OpenCompanion);
            } else if let Some(uid) = self.ids.mic_items.get(&ev.id) {
                actions.push(TrayAction::SelectMicrophone(uid.clone()));
            } else if let Some(style) = self.ids.indicator_items.get(&ev.id) {
                actions.push(TrayAction::SelectIndicatorStyle(style.clone()));
            } else if ev.id == self.ids.reset_indicator_position {
                actions.push(TrayAction::ResetIndicatorPosition);
            } else if let Some(code) = self.ids.language_items.get(&ev.id) {
                actions.push(TrayAction::SelectLanguage(code.clone()));
            } else if ev.id == self.ids.settings {
                actions.push(TrayAction::OpenSettings);
            } else if ev.id == self.ids.updates {
                actions.push(TrayAction::CheckForUpdates);
            } else if ev.id == self.ids.quit {
                actions.push(TrayAction::Quit);
            }
        }
        actions
    }
}

fn decode_tray_icon(bytes: &[u8]) -> anyhow::Result<Icon> {
    let img = image::load_from_memory(bytes)
        .context("Failed to decode embedded tray PNG")?
        .into_rgba8();
    let (w, h) = img.dimensions();
    Icon::from_rgba(img.into_raw(), w, h).context("Failed to construct tray_icon::Icon")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_tray_pngs_decode_cleanly() {
        assert!(decode_tray_icon(TRAY_IDLE_PNG).is_ok());
        assert!(decode_tray_icon(TRAY_RECORDING_PNG).is_ok());
        assert!(decode_tray_icon(TRAY_MEETING_PNG).is_ok());
    }

    #[test]
    fn tray_menu_builds_with_dynamic_context() {
        let ctx = TrayMenuContext {
            is_dictating: false,
            is_meeting_recording: true,
            meeting_paused: false,
            meeting_title: Some("Design Review".to_string()),
            has_last_transcript: true,
            mic_selection: "mic-1".to_string(),
            mics: vec![("mic-1".to_string(), "Shure MV7".to_string())],
            indicator_style: Some("bottomPill".to_string()),
            has_custom_indicator_position: true,
            transcription_language: "de".to_string(),
            primed_languages: vec!["en".to_string(), "de".to_string()],
        };
        let (menu, ids) = build_tray_menu(&ctx).unwrap();
        assert_eq!(menu.items().len(), 18);
        assert_eq!(ids.mic_items.len(), 3);
        assert_eq!(ids.indicator_items.len(), INDICATOR_STYLE_OPTIONS.len());
        assert_eq!(ids.language_items.len(), 3);
        let _ = ids.reset_indicator_position;

        // Glass-only: the style submenu is hidden, "Reset indicator position" moves to the top level.
        let glass_only = TrayMenuContext { indicator_style: None, ..ctx };
        assert_eq!(build_tray_menu(&glass_only).unwrap().0.items().len(), 18);
    }
}
