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
    /// The style in use, or `None` while only the Glass Pill / Glass Circle forms are offered.
    pub indicator_style: Option<String>,
    pub glass_circle_active: bool,
    pub glass_circle_requires_telemetry_disclosure: bool,
    pub glass_circle_position_pinned: bool,
    pub has_custom_indicator_position: bool,
    pub displays: Vec<crate::settings::DisplayOption>,
    pub pinned_display_id: Option<i64>,
    pub active_display_id: Option<i64>,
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
            glass_circle_active: false,
            glass_circle_requires_telemetry_disclosure: false,
            glass_circle_position_pinned: false,
            has_custom_indicator_position: false,
            displays: Vec::new(),
            pinned_display_id: None,
            active_display_id: None,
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
    SelectGlassPill,
    SelectGlassCircle,
    SelectIndicatorStyle(String),
    OpenLabsSettings,
    TogglePinCirclePosition,
    ResetIndicatorPosition,
    TogglePinIndicatorToThisScreen,
    FollowActiveScreen,
    PinIndicatorToDisplay(i64),
    SelectLanguage(String),
    OpenSettings,
    CheckForUpdates,
    Quit,
}

impl TrayAction {
    /// Returns true for menu actions backed by a Win32 `CheckMenuItem`, whose native click
    /// handler toggles the OS checkmark before the app processes the event.
    pub fn toggles_check_item(&self) -> bool {
        matches!(
            self,
            Self::SelectMicrophone(_)
                | Self::SelectGlassPill
                | Self::SelectGlassCircle
                | Self::SelectIndicatorStyle(_)
                | Self::TogglePinCirclePosition
                | Self::TogglePinIndicatorToThisScreen
                | Self::FollowActiveScreen
                | Self::PinIndicatorToDisplay(_)
                | Self::SelectLanguage(_)
        )
    }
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
    glass_pill_item: Option<MenuId>,
    glass_circle_item: MenuId,
    labs_indicators_item: Option<MenuId>,
    indicator_items: HashMap<MenuId, String>,
    pin_circle_position: Option<MenuId>,
    reset_indicator_position: MenuId,
    pin_indicator_this_screen: MenuId,
    follow_active_screen: MenuId,
    display_items: HashMap<MenuId, i64>,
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

/// Win32 menus read `&` as "underline the next letter", so a name that contains one
/// ("Bang & Olufsen", "Q&A") has to double it to be shown as written.
fn menu_text(name: &str) -> String {
    name.replace('&', "&&")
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

/// Mac `displayMenuLabel`: a display keeps its own name; only when two screens share a name
/// does the primary get "(Primary)" and the others an ordinal. Blank names (some Windows
/// drivers report none) fall back to "Display N".
fn display_menu_label(idx: usize, displays: &[crate::settings::DisplayOption]) -> String {
    let name_of = |i: usize, d: &crate::settings::DisplayOption| {
        let trimmed = d.name.trim();
        if trimmed.is_empty() {
            format!("Display {}", i + 1)
        } else {
            trimmed.to_string()
        }
    };
    let display = &displays[idx];
    let name = name_of(idx, display);
    let matching: Vec<(usize, &crate::settings::DisplayOption)> = displays
        .iter()
        .enumerate()
        .filter(|(i, d)| name_of(*i, d) == name)
        .collect();
    if matching.len() <= 1 {
        return name;
    }
    if display.is_primary {
        return format!("{name} (Primary)");
    }
    let ordinal_base = if matching.iter().any(|(_, d)| d.is_primary) { 2 } else { 1 };
    let position = matching
        .iter()
        .filter(|(_, d)| !d.is_primary)
        .position(|(_, d)| d.id == display.id)
        .unwrap_or(0);
    format!("{name} ({})", position + ordinal_base)
}

fn build_tray_menu(ctx: &TrayMenuContext) -> anyhow::Result<(Menu, MenuIds)> {
    let menu = Menu::new();
    let item_open = MenuItem::new("&Open Resonant", true, None);
    let dict_label = if ctx.is_dictating {
        "Stop &dictation"
    } else {
        "Start &dictation"
    };
    let item_dictate = MenuItem::new(dict_label, true, None);
    let item_memo = MenuItem::new("Record a &voice memo", !ctx.is_dictating, None);
    let item_paste = MenuItem::new("&Paste last transcript", ctx.has_last_transcript, None);

    let meeting_label = if ctx.is_meeting_recording {
        match ctx.meeting_title.as_deref().filter(|t| !t.trim().is_empty()) {
            Some(title) => format!("Stop &recording \u{201c}{}\u{201d}", menu_text(&short_title(title))),
            None => "Stop &recording the meeting".to_string(),
        }
    } else {
        "&Record a meeting".to_string()
    };
    let item_meeting = MenuItem::new(&meeting_label, true, None);
    let pause_label = if ctx.meeting_paused {
        "Res&ume recording"
    } else {
        "Pa&use recording"
    };
    let item_meeting_pause = MenuItem::new(pause_label, ctx.is_meeting_recording, None);
    let item_meeting_bookmark = MenuItem::new(
        "&Bookmark this moment",
        ctx.is_meeting_recording && !ctx.meeting_paused,
        None,
    );
    let item_meeting_companion =
        MenuItem::new("Open meeting &companion", ctx.is_meeting_recording, None);

    let mut mic_items = HashMap::new();
    let mic_sub = Submenu::new("&Microphone", true);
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
            let item = CheckMenuItem::new(menu_text(name), true, ctx.mic_selection == *uid, None);
            mic_items.insert(item.id().clone(), uid.clone());
            mic_sub.append(&item)?;
        }
    }

    let glass_circle_label = if ctx.glass_circle_requires_telemetry_disclosure {
        "Glass Circle\u{2026}"
    } else {
        "Glass Circle"
    };
    let mut indicator_items = HashMap::new();
    let ind_sub = Submenu::new("Dictation &indicator", true);
    let glass_circle_item = CheckMenuItem::new(
        glass_circle_label,
        true,
        ctx.glass_circle_active,
        None,
    );
    let mut glass_pill_item = None;
    let mut labs_indicators_item = None;
    if ctx.indicator_style.is_none() {
        let pill_item = CheckMenuItem::new("Glass Pill", true, !ctx.glass_circle_active, None);
        glass_pill_item = Some(pill_item.id().clone());
        ind_sub.append(&pill_item)?;
        ind_sub.append(&glass_circle_item)?;
        ind_sub.append(&PredefinedMenuItem::separator())?;
        let labs_item = MenuItem::new("More indicators in Labs\u{2026}", true, None);
        labs_indicators_item = Some(labs_item.id().clone());
        ind_sub.append(&labs_item)?;
    } else {
        for (id, label) in INDICATOR_STYLE_OPTIONS {
            let checked = !ctx.glass_circle_active && ctx.indicator_style.as_deref() == Some(*id);
            let item = CheckMenuItem::new(*label, true, checked, None);
            indicator_items.insert(item.id().clone(), (*id).to_string());
            ind_sub.append(&item)?;
            if *id == "bottomPill" {
                ind_sub.append(&glass_circle_item)?;
            }
        }
    }
    let pin_circle_item = ctx.glass_circle_active.then(|| {
        CheckMenuItem::new(
            "Pi&n circle position",
            true,
            ctx.glass_circle_position_pinned,
            None,
        )
    });
    let item_reset_ind_pos = MenuItem::new(
        "Rese&t indicator position",
        ctx.has_custom_indicator_position,
        None,
    );
    // The Mac keeps Pin and Reset together at the top level while the circle is in use.
    let reset_at_top_level = ctx.indicator_style.is_none() || ctx.glass_circle_active;
    if !reset_at_top_level {
        ind_sub.append(&PredefinedMenuItem::separator())?;
        ind_sub.append(&item_reset_ind_pos)?;
    }

    // Same rules as the Mac menu bar: the display choice only shows when there is more than
    // one screen, or when the indicator is pinned (so a pin can be undone after unplugging).
    let show_display_menu = ctx.displays.len() > 1 || ctx.pinned_display_id.is_some();
    let active_display = ctx
        .active_display_id
        .filter(|id| ctx.displays.iter().any(|d| d.id == *id));
    let is_pinned_to_active =
        ctx.pinned_display_id.is_some() && ctx.pinned_display_id == active_display;
    let item_pin_this_screen = CheckMenuItem::new(
        "Pin indicator to this scr&een",
        active_display.is_some(),
        is_pinned_to_active,
        None,
    );

    let display_sub = Submenu::new("Indicator displa&y", true);
    let item_follow_active = CheckMenuItem::new(
        "Follow active screen",
        true,
        ctx.pinned_display_id.is_none(),
        None,
    );
    display_sub.append(&item_follow_active)?;

    let mut display_items = HashMap::new();
    let pinned_missing = ctx
        .pinned_display_id
        .is_some_and(|pid| !ctx.displays.iter().any(|d| d.id == pid));
    if !ctx.displays.is_empty() || pinned_missing {
        display_sub.append(&PredefinedMenuItem::separator())?;
        for (idx, disp) in ctx.displays.iter().enumerate() {
            let mut label = menu_text(&display_menu_label(idx, &ctx.displays));
            if ctx.displays.len() > 1 && active_display == Some(disp.id) {
                label.push_str(" (this screen)");
            }
            let item = CheckMenuItem::new(
                &label,
                true,
                ctx.pinned_display_id == Some(disp.id),
                None,
            );
            display_items.insert(item.id().clone(), disp.id);
            display_sub.append(&item)?;
        }
        if pinned_missing {
            let disconnected = CheckMenuItem::new("Disconnected display", false, true, None);
            display_sub.append(&disconnected)?;
        }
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
        format!("&Language: {}", short_language_badge(&active_lang)),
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

    let item_settings = MenuItem::new("&Settings…", true, None);
    let item_updates = MenuItem::new("Check &for updates…", true, None);
    let item_quit = MenuItem::new("&Quit Resonant", true, None);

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
        glass_pill_item,
        glass_circle_item: glass_circle_item.id().clone(),
        labs_indicators_item,
        indicator_items,
        pin_circle_position: pin_circle_item.as_ref().map(|i| i.id().clone()),
        reset_indicator_position: item_reset_ind_pos.id().clone(),
        pin_indicator_this_screen: item_pin_this_screen.id().clone(),
        follow_active_screen: item_follow_active.id().clone(),
        display_items,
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
    menu.append(&ind_sub)?;
    if let Some(ref pin_circle) = pin_circle_item {
        menu.append(pin_circle)?;
    }
    if reset_at_top_level {
        // Glass Pill/Circle only, or the circle in use: dragging moves the indicator, so keep Reset accessible.
        menu.append(&item_reset_ind_pos)?;
    }
    if show_display_menu {
        if active_display.is_some() {
            menu.append(&item_pin_this_screen)?;
        }
        menu.append(&display_sub)?;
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
        self.force_sync_context(ctx);
    }

    /// Rebuilds and reinstalls the Win32 tray menu unconditionally so authoritative checkmarks
    /// are restored even when a `CheckMenuItem` click does not alter `TrayMenuContext`.
    pub fn force_sync_context(&mut self, ctx: TrayMenuContext) {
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
            } else if self.ids.glass_pill_item.as_ref() == Some(&ev.id) {
                actions.push(TrayAction::SelectGlassPill);
            } else if ev.id == self.ids.glass_circle_item {
                actions.push(TrayAction::SelectGlassCircle);
            } else if self.ids.labs_indicators_item.as_ref() == Some(&ev.id) {
                actions.push(TrayAction::OpenLabsSettings);
            } else if let Some(style) = self.ids.indicator_items.get(&ev.id) {
                actions.push(TrayAction::SelectIndicatorStyle(style.clone()));
            } else if self.ids.pin_circle_position.as_ref() == Some(&ev.id) {
                actions.push(TrayAction::TogglePinCirclePosition);
            } else if ev.id == self.ids.reset_indicator_position {
                actions.push(TrayAction::ResetIndicatorPosition);
            } else if ev.id == self.ids.pin_indicator_this_screen {
                actions.push(TrayAction::TogglePinIndicatorToThisScreen);
            } else if ev.id == self.ids.follow_active_screen {
                actions.push(TrayAction::FollowActiveScreen);
            } else if let Some(&display_id) = self.ids.display_items.get(&ev.id) {
                actions.push(TrayAction::PinIndicatorToDisplay(display_id));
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
            glass_circle_active: false,
            glass_circle_requires_telemetry_disclosure: false,
            glass_circle_position_pinned: false,
            has_custom_indicator_position: true,
            displays: vec![
                crate::settings::DisplayOption {
                    id: 1,
                    name: "Built-in Display".to_string(),
                    is_primary: true,
                },
                crate::settings::DisplayOption {
                    id: 2,
                    name: "Dell U2723QE".to_string(),
                    is_primary: false,
                },
            ],
            pinned_display_id: Some(2),
            active_display_id: Some(1),
            transcription_language: "de".to_string(),
            primed_languages: vec!["en".to_string(), "de".to_string()],
        };
        let (menu, ids) = build_tray_menu(&ctx).unwrap();
        assert_eq!(menu.items().len(), 20);
        assert_eq!(ids.mic_items.len(), 3);
        assert_eq!(ids.indicator_items.len(), INDICATOR_STYLE_OPTIONS.len());
        assert_eq!(ids.display_items.len(), 2);
        assert_eq!(ids.language_items.len(), 3);
        assert!(ids.pin_circle_position.is_none());
        let _ = (
            &ids.reset_indicator_position,
            &ids.pin_indicator_this_screen,
            &ids.follow_active_screen,
        );

        // Glass-only: Dictation indicator submenu stays present with Glass Pill + Glass Circle,
        // while "Reset indicator position" stays on the top level (+1 item).
        let glass_only = TrayMenuContext { indicator_style: None, ..ctx.clone() };
        assert_eq!(build_tray_menu(&glass_only).unwrap().0.items().len(), 21);

        // Circle active also adds top-level "Pin circle position" (+1 item).
        let circle_only = TrayMenuContext {
            glass_circle_active: true,
            glass_circle_position_pinned: true,
            ..glass_only.clone()
        };
        let (circle_menu, circle_ids) = build_tray_menu(&circle_only).unwrap();
        assert!(circle_ids.pin_circle_position.is_some());
        assert_eq!(circle_menu.items().len(), 22);

        // One screen and no pin: nothing to choose, so both display items stay hidden (Mac parity).
        let single = TrayMenuContext {
            displays: vec![crate::settings::DisplayOption {
                id: 1,
                name: "Built-in Display".to_string(),
                is_primary: true,
            }],
            pinned_display_id: None,
            ..glass_only.clone()
        };
        assert_eq!(build_tray_menu(&single).unwrap().0.items().len(), 19);

        // Pinned to a screen that was unplugged: the submenu stays so the pin can be undone,
        // but "Pin indicator to this screen" has no screen to act on.
        let unplugged = TrayMenuContext { pinned_display_id: Some(9), active_display_id: None, ..single };
        assert_eq!(build_tray_menu(&unplugged).unwrap().0.items().len(), 20);
    }

    /// A label as it is shown: access-key markers removed, `&&` back to `&`.
    fn shown(label: &str) -> String {
        label.replace("&&", "\0").replace('&', "").replace('\0', "&")
    }

    fn top_level_labels(ctx: &TrayMenuContext) -> Vec<String> {
        let (menu, _) = build_tray_menu(ctx).unwrap();
        menu.items()
            .into_iter()
            .filter_map(|item| match item {
                muda::MenuItemKind::Check(c) => Some(c.text()),
                muda::MenuItemKind::MenuItem(m) => Some(m.text()),
                muda::MenuItemKind::Submenu(s) => Some(s.text()),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn top_level_access_keys_are_unique_and_names_keep_their_ampersand() {
        assert_eq!(menu_text("Bang & Olufsen"), "Bang && Olufsen");
        for recording in [false, true] {
            let labels = top_level_labels(&TrayMenuContext {
                is_dictating: recording,
                is_meeting_recording: recording,
                meeting_paused: recording,
                meeting_title: Some("Q&A".to_string()),
                glass_circle_active: true,
                pinned_display_id: Some(1),
                active_display_id: Some(1),
                displays: vec![crate::settings::DisplayOption {
                    id: 1,
                    name: "Studio Display".to_string(),
                    is_primary: true,
                }],
                ..Default::default()
            });
            let mut seen = std::collections::HashSet::new();
            for label in &labels {
                let single = label.replace("&&", "");
                let (_, rest) = single.split_once('&').unwrap_or_else(|| panic!("{label}: no access key"));
                let key = rest.chars().next().unwrap().to_ascii_lowercase();
                assert!(seen.insert(key), "{label}: access key {key} is taken");
            }
            assert_eq!(labels.iter().any(|l| shown(l) == "Stop recording \u{201c}Q&A\u{201d}"), recording);
        }
    }

    #[test]
    fn pin_and_reset_stay_together_while_the_circle_is_in_use() {
        for indicator_style in [None, Some("bottomPill".to_string())] {
            let labels: Vec<String> = top_level_labels(&TrayMenuContext {
                indicator_style,
                glass_circle_active: true,
                ..Default::default()
            })
            .iter()
            .map(|l| shown(l))
            .collect();
            let pin = labels.iter().position(|l| l == "Pin circle position").unwrap();
            assert_eq!(labels[pin + 1], "Reset indicator position");
        }
    }

    fn indicator_submenu_checks(ctx: &TrayMenuContext) -> Vec<(String, Option<bool>)> {
        let (menu, _) = build_tray_menu(ctx).unwrap();
        let ind_sub = menu
            .items()
            .into_iter()
            .find_map(|item| match item {
                muda::MenuItemKind::Submenu(sub) if shown(&sub.text()) == "Dictation indicator" => Some(sub),
                _ => None,
            })
            .expect("Dictation indicator submenu must always be present");
        ind_sub
            .items()
            .into_iter()
            .map(|item| match item {
                muda::MenuItemKind::Check(c) => (c.text(), Some(c.is_checked())),
                muda::MenuItemKind::MenuItem(m) => (m.text(), None),
                muda::MenuItemKind::Predefined(_) => ("---".to_string(), None),
                muda::MenuItemKind::Submenu(s) => (s.text(), None),
                muda::MenuItemKind::Icon(i) => (i.text(), None),
            })
            .collect()
    }

    #[test]
    fn indicator_submenu_offers_glass_pill_and_circle_with_single_checkmark_and_disclosure() {
        // Glass-only Pill selected, telemetry disclosure needed for Circle -> "Glass Circle…"
        let glass_pill = TrayMenuContext {
            indicator_style: None,
            glass_circle_active: false,
            glass_circle_requires_telemetry_disclosure: true,
            ..Default::default()
        };
        let entries = indicator_submenu_checks(&glass_pill);
        assert_eq!(
            entries,
            vec![
                ("Glass Pill".to_string(), Some(true)),
                ("Glass Circle\u{2026}".to_string(), Some(false)),
                ("---".to_string(), None),
                ("More indicators in Labs\u{2026}".to_string(), None),
            ]
        );
        assert_eq!(entries.iter().filter(|(_, c)| *c == Some(true)).count(), 1);

        // Glass-only Circle selected
        let glass_circle = TrayMenuContext {
            indicator_style: None,
            glass_circle_active: true,
            glass_circle_requires_telemetry_disclosure: false,
            ..Default::default()
        };
        let entries = indicator_submenu_checks(&glass_circle);
        assert_eq!(
            entries,
            vec![
                ("Glass Pill".to_string(), Some(false)),
                ("Glass Circle".to_string(), Some(true)),
                ("---".to_string(), None),
                ("More indicators in Labs\u{2026}".to_string(), None),
            ]
        );
        assert_eq!(entries.iter().filter(|(_, c)| *c == Some(true)).count(), 1);

        // Full mode: Glass Circle sits immediately after Bottom Pill and only Circle is checked when active.
        let full_circle = TrayMenuContext {
            indicator_style: Some("bottomPill".to_string()),
            glass_circle_active: true,
            glass_circle_requires_telemetry_disclosure: false,
            ..Default::default()
        };
        let entries = indicator_submenu_checks(&full_circle);
        assert_eq!(entries[0], ("Bottom Pill".to_string(), Some(false)));
        assert_eq!(entries[1], ("Glass Circle".to_string(), Some(true)));
        assert_eq!(entries.iter().filter(|(_, c)| *c == Some(true)).count(), 1);

        // Full mode: another style (e.g. Glass Orb) checked keeps both Bottom Pill and Circle unchecked.
        let full_orb = TrayMenuContext {
            indicator_style: Some("glassOrb".to_string()),
            glass_circle_active: false,
            glass_circle_requires_telemetry_disclosure: true,
            ..Default::default()
        };
        let entries = indicator_submenu_checks(&full_orb);
        assert_eq!(entries[0], ("Bottom Pill".to_string(), Some(false)));
        assert_eq!(entries[1], ("Glass Circle\u{2026}".to_string(), Some(false)));
        assert_eq!(entries[2], ("Glass Orb".to_string(), Some(true)));
        assert_eq!(entries.iter().filter(|(_, c)| *c == Some(true)).count(), 1);
    }

    #[test]
    fn display_labels_match_mac_rules() {
        let d = |id: i64, name: &str, is_primary: bool| crate::settings::DisplayOption {
            id,
            name: name.to_string(),
            is_primary,
        };
        let unique = vec![d(1, "Built-in Display", true), d(2, "DELL U2723QE", false)];
        assert_eq!(display_menu_label(0, &unique), "Built-in Display");
        assert_eq!(display_menu_label(1, &unique), "DELL U2723QE");

        let twins = vec![
            d(1, "Generic PnP Monitor", true),
            d(2, "Generic PnP Monitor", false),
            d(3, "Generic PnP Monitor", false),
        ];
        assert_eq!(display_menu_label(0, &twins), "Generic PnP Monitor (Primary)");
        assert_eq!(display_menu_label(1, &twins), "Generic PnP Monitor (2)");
        assert_eq!(display_menu_label(2, &twins), "Generic PnP Monitor (3)");

        let blank = vec![d(1, " ", false)];
        assert_eq!(display_menu_label(0, &blank), "Display 1");
    }

    #[test]
    fn checkable_tray_actions_flag_native_checkmark_toggles() {
        for act in [
            TrayAction::SelectMicrophone("mic-1".into()),
            TrayAction::SelectGlassPill,
            TrayAction::SelectGlassCircle,
            TrayAction::SelectIndicatorStyle("bottomPill".into()),
            TrayAction::TogglePinCirclePosition,
            TrayAction::TogglePinIndicatorToThisScreen,
            TrayAction::FollowActiveScreen,
            TrayAction::PinIndicatorToDisplay(1),
            TrayAction::SelectLanguage("en".into()),
        ] {
            assert!(act.toggles_check_item(), "{act:?} must force tray resync");
        }
        for act in [
            TrayAction::OpenMain,
            TrayAction::OpenLabsSettings,
            TrayAction::ResetIndicatorPosition,
            TrayAction::OpenSettings,
            TrayAction::Quit,
        ] {
            assert!(!act.toggles_check_item(), "{act:?} is not a check item");
        }
    }
}
