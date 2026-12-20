use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use chrono::{Duration as ChronoDuration, Utc};
use serde_json::json;
use sha2::{Digest, Sha256};
use tao::dpi::{LogicalPosition, LogicalSize};
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoop, EventLoopBuilder};
use tao::platform::windows::WindowExtWindows;
use tao::window::WindowId;
use tempfile::TempDir;
use wry::WebContext;

use crate::app_state::{
    AppState, HostEvent, IndicatorMicOption, IndicatorModelTransferState, IndicatorVisualState,
    Surface, SurfaceTarget,
};
use crate::db::{
    ActionItem, Bookmark, DictationRecord, DictionaryWordRecord, FolderRecord, MeetingRecord,
    MemoRecord, Person, SmartLinkDTO,
};
use crate::meetings::{CompanionMode, InterruptedMeetingMarkerStore, MeetingPhase};
use crate::paths::AppPaths;
use crate::ui::windows::{
    create_indicator_window, create_webview_for_surface, eval_push, eval_reply,
    position_companion_window, GuiEvent, IndicatorWindow,
};
use crate::win32::window_chrome::{
    capture_hwnd_png, capture_screen_around_hwnd_png, monitor_work_area_for_hwnd, restore_or_focus_hwnd,
};

#[derive(Clone)]
struct TourStep {
    file_name: &'static str,
    action: TourAction,
    wait_ms: u64,
}

#[derive(Clone)]
enum TourAction {
    FocusMain,
    MainNav(serde_json::Value),
    MainReloadLight,
    CaptureLiveMeetingMain,
    CaptureCompanionPanel,
    CaptureCompanionDock,
    CaptureCompanionDetect,
    CaptureOnboarding,
    CaptureIndicatorPill,
    CaptureIndicatorLockedMic,
    CaptureIndicatorProcessing,
    CaptureIndicatorDone,
    CaptureIndicatorError,
    CaptureIndicatorWordLearn,
    CaptureIndicatorPasteHint,
    CaptureIndicatorOrb,
    CaptureIndicatorMeeting,
    CaptureIndicatorImmediateRecording,
    CaptureIndicatorModelDownload,
    CaptureIndicatorOrbModelDownload,
    CaptureContinueBar,
    CaptureCompanionRejoin,
}

fn push_indicator_tour(ind: &IndicatorWindow, w: f64, h: f64, vis: &IndicatorVisualState, extra_js: Option<&str>) {
    ind.window.set_inner_size(LogicalSize::new(w, h));
    let phys = ind.window.inner_size();
    let _ = ind.webview.set_bounds(wry::Rect {
        position: wry::dpi::PhysicalPosition::new(0, 0).into(),
        size: wry::dpi::PhysicalSize::new(phys.width, phys.height).into(),
    });
    ind.window.set_visible(true);
    let mut js = format!(
        "window.__resonantIndicatorUpdate && window.__resonantIndicatorUpdate({});",
        serde_json::to_string(vis).unwrap_or_default()
    );
    if let Some(more) = extra_js {
        js.push_str(more);
    }
    let _ = ind.webview.evaluate_script(&js);
}

/// Runs a real WebView2 visual E2E tour capturing live Win32 window screenshots to `out_dir`.
pub fn run_visual_tour(out_dir: &Path, tokio_rt: tokio::runtime::Handle) -> Result<()> {
    std::fs::create_dir_all(out_dir).context("create visual tour output dir")?;

    let tmp = TempDir::new().context("create isolated temp workspace for visual tour")?;
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio_rt)?;
    seed_tour_data(&state)?;

    let event_loop: EventLoop<GuiEvent> = EventLoopBuilder::<GuiEvent>::with_user_event().build();
    let proxy = event_loop.create_proxy();

    let sink_proxy = proxy.clone();
    state.set_host_sink(Some(Arc::new(move |ev| {
        let _ = sink_proxy.send_event(GuiEvent::Host(ev));
    })));

    let webview_dir = state.paths.data_root.join("webview2");
    std::fs::create_dir_all(&webview_dir)?;
    let mut web_ctx = WebContext::new(Some(webview_dir));

    let main_win = create_webview_for_surface(
        &event_loop,
        &mut web_ctx,
        Arc::clone(&state),
        proxy.clone(),
        Surface::Main,
        "/?theme=dark",
        false,
    )?;
    restore_or_focus_hwnd(main_win.window.hwnd());

    let companion_win = create_webview_for_surface(
        &event_loop,
        &mut web_ctx,
        Arc::clone(&state),
        proxy.clone(),
        Surface::Companion,
        "/?view=companion&theme=dark",
        true,
    )?;
    // Production Companion keeps WDA_EXCLUDEFROMCAPTURE enabled for screen-share privacy;
    // only the visual tour disables it on this temporary window so PrintWindow captures pixels.
    let _ = crate::win32::window_chrome::set_exclude_from_capture(companion_win.window.hwnd(), false);
    companion_win.window.set_visible(false);

    let onboarding_win = create_webview_for_surface(
        &event_loop,
        &mut web_ctx,
        Arc::clone(&state),
        proxy.clone(),
        Surface::Onboarding,
        "/?view=onboarding&theme=dark",
        false,
    )?;
    onboarding_win.window.set_visible(false);

    let indicator_win = create_indicator_window(
        &event_loop,
        &mut web_ctx,
        Arc::clone(&state),
        proxy.clone(),
        false,
    )?;

    // Transparent, topmost surfaces (companion, indicators) are captured from the composited
    // screen. A neutral wallpaper window behind them keeps the real desktop out of the shots.
    let backdrop_win = {
        let wa = monitor_work_area_for_hwnd(main_win.window.hwnd());
        let (x, y, w, h) = wa
            .map(|a| (a.work_x, a.work_y, a.work_w, a.work_h))
            .unwrap_or((0.0, 0.0, 1280.0, 800.0));
        tao::window::WindowBuilder::new()
            .with_title("Resonant tour backdrop")
            .with_decorations(false)
            .with_visible(false)
            .with_position(LogicalPosition::new(x, y))
            .with_inner_size(LogicalSize::new(w, h))
            .build(&event_loop)?
    };
    let _backdrop_view = wry::WebViewBuilder::new()
        .with_html(
            "<!doctype html><html><body style=\"margin:0;height:100vh;background:             radial-gradient(120% 90% at 20% 10%,#c9d6ea 0,#8fa7cc 45%,#4f6a99 100%)\"></body></html>",
        )
        .build(&backdrop_win)?;

    let steps = vec![
        TourStep {
            file_name: "live_01_feed_dark.png",
            action: TourAction::FocusMain,
            // First paint loads the bundle and the home snapshot; give a busy machine time.
            wait_ms: 3500,
        },
        TourStep {
            file_name: "live_02_settings_general.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "general" })),
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_03_settings_dictation.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "dictation" })),
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_04_settings_models.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "speech-models" })),
            wait_ms: 600,
        },
        TourStep {
            file_name: "live_05_settings_indicators.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "indicators" })),
            wait_ms: 1100,
        },
        TourStep {
            file_name: "live_06_settings_meetings.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "meetings" })),
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_07_settings_ai.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "ai" })),
            wait_ms: 2000,
        },
        TourStep {
            file_name: "live_08_settings_mcp.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "mcp" })),
            wait_ms: 600,
        },
        TourStep {
            file_name: "live_09_settings_privacy.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "privacy" })),
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_10_settings_support.png",
            action: TourAction::MainNav(json!({ "screen": "settings", "section": "account" })),
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_11_insights.png",
            action: TourAction::MainNav(json!({ "screen": "insights" })),
            wait_ms: 1200,
        },
        TourStep {
            file_name: "live_12_meeting_detail.png",
            action: TourAction::MainNav(json!({ "screen": "meetings", "itemId": "meet-tour-1" })),
            wait_ms: 800,
        },
        TourStep {
            file_name: "live_13_feed_light.png",
            action: TourAction::MainReloadLight,
            wait_ms: 1100,
        },
        TourStep {
            file_name: "live_14_live_meeting_dark.png",
            action: TourAction::CaptureLiveMeetingMain,
            wait_ms: 1100,
        },
        TourStep {
            file_name: "live_15_companion.png",
            action: TourAction::CaptureCompanionPanel,
            wait_ms: 700,
        },
        TourStep {
            file_name: "live_16_companion_dock.png",
            action: TourAction::CaptureCompanionDock,
            wait_ms: 600,
        },
        TourStep {
            file_name: "live_17_companion_detect.png",
            action: TourAction::CaptureCompanionDetect,
            wait_ms: 600,
        },
        TourStep {
            file_name: "live_18_onboarding.png",
            action: TourAction::CaptureOnboarding,
            wait_ms: 700,
        },
        TourStep {
            file_name: "live_19_indicator_pill.png",
            action: TourAction::CaptureIndicatorPill,
            wait_ms: 600,
        },
        TourStep {
            file_name: "live_20_indicator_locked_mic.png",
            action: TourAction::CaptureIndicatorLockedMic,
            wait_ms: 650,
        },
        TourStep {
            file_name: "live_21_indicator_processing.png",
            action: TourAction::CaptureIndicatorProcessing,
            wait_ms: 500,
        },
        TourStep {
            file_name: "live_22_indicator_done.png",
            action: TourAction::CaptureIndicatorDone,
            wait_ms: 500,
        },
        TourStep {
            file_name: "live_23_indicator_error.png",
            action: TourAction::CaptureIndicatorError,
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_24_indicator_word_learn.png",
            action: TourAction::CaptureIndicatorWordLearn,
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_25_indicator_paste_hint.png",
            action: TourAction::CaptureIndicatorPasteHint,
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_26_indicator_orb.png",
            action: TourAction::CaptureIndicatorOrb,
            wait_ms: 850,
        },
        TourStep {
            file_name: "live_27_indicator_meeting.png",
            action: TourAction::CaptureIndicatorMeeting,
            wait_ms: 700,
        },
        TourStep {
            file_name: "live_28_indicator_immediate_recording.png",
            action: TourAction::CaptureIndicatorImmediateRecording,
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_29_indicator_model_download.png",
            action: TourAction::CaptureIndicatorModelDownload,
            wait_ms: 550,
        },
        TourStep {
            file_name: "live_30_indicator_orb_model_download.png",
            action: TourAction::CaptureIndicatorOrbModelDownload,
            wait_ms: 850,
        },
        TourStep {
            file_name: "live_32_meeting_continue_bar.png",
            action: TourAction::CaptureContinueBar,
            wait_ms: 950,
        },
        TourStep {
            file_name: "live_33_companion_rejoin.png",
            action: TourAction::CaptureCompanionRejoin,
            wait_ms: 700,
        },
    ];

    let out_dir_owned = out_dir.to_path_buf();
    let tour_proxy = proxy;
    let steps_bg = steps.clone();
    let (ack_tx, ack_rx) = std::sync::mpsc::sync_channel::<()>(1);
    std::thread::Builder::new()
        .name("resonant-e2e-driver".to_string())
        .spawn(move || {
            for (idx, step) in steps_bg.iter().enumerate() {
                if tour_proxy
                    .send_event(GuiEvent::Custom(format!("tour-prep:{idx}")))
                    .is_err()
                {
                    return;
                }
                let _ = ack_rx.recv();
                std::thread::sleep(Duration::from_millis(step.wait_ms));
                if tour_proxy
                    .send_event(GuiEvent::Custom(format!("tour-snap:{idx}")))
                    .is_err()
                {
                    return;
                }
                let _ = ack_rx.recv();
                std::thread::sleep(Duration::from_millis(100));
            }
            let _ = tour_proxy.send_event(GuiEvent::Custom("tour-done".to_string()));
        })?;

    let mut id_map: HashMap<WindowId, Surface> = HashMap::new();
    id_map.insert(main_win.window.id(), Surface::Main);
    id_map.insert(companion_win.window.id(), Surface::Companion);
    id_map.insert(onboarding_win.window.id(), Surface::Onboarding);

    event_loop.run(move |event, _elwt, control_flow| {
        *control_flow = ControlFlow::Wait;

        match event {
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => {
                *control_flow = ControlFlow::Exit;
            }
            Event::UserEvent(GuiEvent::Host(host_ev)) => match host_ev {
                HostEvent::Push {
                    target,
                    name,
                    payload,
                    ..
                } => match target {
                    SurfaceTarget::All => {
                        eval_push(&main_win.webview, &name, &payload);
                        eval_push(&companion_win.webview, &name, &payload);
                        eval_push(&onboarding_win.webview, &name, &payload);
                    }
                    SurfaceTarget::One(Surface::Main) => eval_push(&main_win.webview, &name, &payload),
                    SurfaceTarget::One(Surface::Companion) => {
                        eval_push(&companion_win.webview, &name, &payload);
                    }
                    SurfaceTarget::One(Surface::Onboarding) => {
                        eval_push(&onboarding_win.webview, &name, &payload);
                    }
                    SurfaceTarget::One(Surface::Auth) => {}
                },
                HostEvent::SyncGeneration(new_gen) => {
                    for sw in [&main_win, &companion_win, &onboarding_win] {
                        let _ = sw.webview.evaluate_script(&format!(
                            "window.__resonantSyncGeneration && window.__resonantSyncGeneration({new_gen});"
                        ));
                    }
                }
                _ => {}
            },
            Event::UserEvent(GuiEvent::Custom(cmd)) => {
                if let Some(rest) = cmd.strip_prefix("reply:") {
                    let mut parts = rest.splitn(5, ':');
                    if let (Some(s), Some(inst_s), Some(id_s), Some(ok_s), Some(payload)) =
                        (parts.next(), parts.next(), parts.next(), parts.next(), parts.next())
                    {
                        if let (Ok(inst_id), Ok(id)) = (inst_s.parse::<u64>(), id_s.parse::<u64>()) {
                            let sw = match s {
                                "Main" => &main_win,
                                "Companion" => &companion_win,
                                "Onboarding" => &onboarding_win,
                                _ => &main_win,
                            };
                            if sw.instance_id == inst_id {
                                eval_reply(&sw.webview, id, ok_s == "1", payload);
                            }
                        }
                    }
                } else if cmd.starts_with("indicator-clickthrough:") {
                    // Tour captures via PrintWindow regardless of hit-test transparency.
                } else if let Some(idx_s) = cmd.strip_prefix("tour-prep:") {
                    if let Ok(idx) = idx_s.parse::<usize>() {
                        if let Some(step) = steps.get(idx) {
                            match &step.action {
                                TourAction::FocusMain => {
                                    main_win.window.set_visible(true);
                                    restore_or_focus_hwnd(main_win.window.hwnd());
                                }
                                TourAction::MainNav(route) => {
                                    main_win.window.set_visible(true);
                                    eval_push(&main_win.webview, "nav.open", route);
                                }
                                TourAction::MainReloadLight => {
                                    let _ = main_win.webview.evaluate_script(
                                        "window.location.href = 'https://resonant.localhost/?theme=light';",
                                    );
                                }
                                TourAction::CaptureLiveMeetingMain => {
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.phase = Some(MeetingPhase::Recording);
                                        m.title = Some("Windows Parity Launch Review".to_string());
                                        m.app_name = Some("Microsoft Teams".to_string());
                                        m.started_at_iso = Some(Utc::now().to_rfc3339());
                                        m.paused = false;
                                        m.accumulated_active_secs = 84.0;
                                        m.resumed_at = Some(std::time::Instant::now());
                                    }
                                    main_win.window.set_visible(true);
                                    restore_or_focus_hwnd(main_win.window.hwnd());
                                    let _ = main_win.webview.evaluate_script(
                                        "window.location.href = 'https://resonant.localhost/?theme=dark';",
                                    );
                                }
                                TourAction::CaptureCompanionPanel => {
                                    main_win.window.set_visible(false);
                                    backdrop_win.set_visible(true);
                                    restore_or_focus_hwnd(backdrop_win.hwnd());
                                    position_companion_window(
                                        &companion_win.window,
                                        &companion_win.webview,
                                        CompanionMode::Panel,
                                    );
                                    companion_win.window.set_visible(true);
                                    restore_or_focus_hwnd(companion_win.window.hwnd());
                                    eval_push(
                                        &companion_win.webview,
                                        "companion.mode",
                                        &json!({ "mode": "panel" }),
                                    );
                                    eval_push(&companion_win.webview, "meeting.changed", &serde_json::Value::Null);
                                }
                                TourAction::CaptureCompanionDock => {
                                    position_companion_window(
                                        &companion_win.window,
                                        &companion_win.webview,
                                        CompanionMode::Dock,
                                    );
                                    companion_win.window.set_visible(true);
                                    restore_or_focus_hwnd(companion_win.window.hwnd());
                                    eval_push(
                                        &companion_win.webview,
                                        "companion.mode",
                                        &json!({ "mode": "dock" }),
                                    );
                                }
                                TourAction::CaptureCompanionDetect => {
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.phase = Some(MeetingPhase::Detecting);
                                        m.title = Some("Weekly Product Sync".to_string());
                                        m.app_name = Some("Zoom".to_string());
                                        m.resumed_at = None;
                                    }
                                    position_companion_window(
                                        &companion_win.window,
                                        &companion_win.webview,
                                        CompanionMode::Detect,
                                    );
                                    companion_win.window.set_visible(true);
                                    restore_or_focus_hwnd(companion_win.window.hwnd());
                                    eval_push(&companion_win.webview, "meeting.changed", &serde_json::Value::Null);
                                    eval_push(
                                        &companion_win.webview,
                                        "companion.mode",
                                        &json!({ "mode": "detect" }),
                                    );
                                }
                                TourAction::CaptureOnboarding => {
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.phase = None;
                                    }
                                    companion_win.window.set_visible(false);
                                    onboarding_win.window.set_visible(true);
                                    restore_or_focus_hwnd(onboarding_win.window.hwnd());
                                }
                                TourAction::CaptureIndicatorPill => {
                                    onboarding_win.window.set_visible(false);
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "recording".into(),
                                        mode: Some("dictation".into()),
                                        level: 0.72,
                                        hue: 0.6,
                                        hotkey_label: Some("Right Alt".into()),
                                        hotkey_mode: Some("hold".into()),
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        preview_text: Some("The invoice is $250 for 21 seats at 2:50 p.m.".into()),
                                        mic_name: Some("Shure MV7".into()),
                                        mic_selection: Some("automatic".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorLockedMic => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "recording".into(),
                                        mode: Some("dictation".into()),
                                        locked: Some(true),
                                        elapsed_seconds: Some(42.0),
                                        level: 0.58,
                                        hue: 0.6,
                                        hotkey_label: Some("Right Alt".into()),
                                        hotkey_mode: Some("hold".into()),
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        preview_text: Some("Hands-free lock with fallback microphone warning".into()),
                                        mic_name: Some("Realtek Microphone Array".into()),
                                        mic_fallback: Some(true),
                                        mic_unavailable_name: Some("Shure MV7".into()),
                                        mic_selection: Some("automatic".into()),
                                        available_mics: Some(vec![
                                            IndicatorMicOption {
                                                id: "mic-realtek".into(),
                                                name: "Realtek Microphone Array".into(),
                                                is_default: true,
                                            },
                                            IndicatorMicOption {
                                                id: "mic-headset".into(),
                                                name: "USB Headset Microphone".into(),
                                                is_default: false,
                                            },
                                        ]),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(
                                        &indicator_win,
                                        760.0,
                                        260.0,
                                        &vis,
                                        Some("document.getElementById('gp-slot').dispatchEvent(new PointerEvent('pointermove', { bubbles: true }));"),
                                    );
                                }
                                TourAction::CaptureIndicatorProcessing => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "processing".into(),
                                        mode: Some("dictation".into()),
                                        level: 0.0,
                                        hue: 0.6,
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        processing_stage: Some("Refining with local LLM…".into()),
                                        mic_name: Some("Shure MV7".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorDone => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "done".into(),
                                        mode: Some("dictation".into()),
                                        hue: 0.6,
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        done_text: Some("Pasted".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorError => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "error".into(),
                                        mode: Some("dictation".into()),
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        error_title: Some("Microphone issue".into()),
                                        error_message: Some("No active input device found.".into()),
                                        error_action_label: Some("Choose microphone".into()),
                                        error_action_kind: Some("openAudioSettings".into()),
                                        mic_name: Some("None".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorWordLearn => {
                                    let vis = IndicatorVisualState {
                                        kind: "wordLearn".into(),
                                        style: "bottomPill".into(),
                                        state: "active".into(),
                                        spoken: Some("parakeet t d t".into()),
                                        written: Some("Parakeet TDT".into()),
                                        count: Some(2),
                                        word_learn_kind: Some("confirm".into()),
                                        word_learn_duration_ms: Some(8000),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorPasteHint => {
                                    let vis = IndicatorVisualState {
                                        kind: "pasteHint".into(),
                                        style: "bottomPill".into(),
                                        state: "active".into(),
                                        text: Some("Copied to clipboard. Press to paste:".into()),
                                        paste_hint_kind: Some("clipboard".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 480.0, 220.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorOrb => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "glassOrb".into(),
                                        state: "recording".into(),
                                        level: 0.85,
                                        hue: 0.65,
                                        glass_orb_size: "large".into(),
                                        glass_orb_tint: "indigo".into(),
                                        glass_orb_opacity: 0.95,
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 220.0, 220.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorMeeting => {
                                    let vis = IndicatorVisualState {
                                        kind: "meeting".into(),
                                        style: "screenEdge".into(),
                                        state: "recording".into(),
                                        level: 0.65,
                                        phase: Some("recording".into()),
                                        title: Some("Windows Parity Launch Review".into()),
                                        duration_seconds: Some(124.0),
                                        muted: Some(false),
                                        paused: Some(false),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 140.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorImmediateRecording => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "recording".into(),
                                        mode: Some("dictation".into()),
                                        level: 0.0,
                                        hue: 0.6,
                                        hotkey_label: Some("Right Alt".into()),
                                        hotkey_mode: Some("hold".into()),
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        preview_text: None,
                                        mic_name: None,
                                        mic_selection: Some("automatic".into()),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorModelDownload => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "bottomPill".into(),
                                        state: "idle".into(),
                                        bottom_pill_layout: "glass".into(),
                                        model_maker: "nvidia".into(),
                                        model_transfer: Some(IndicatorModelTransferState {
                                            model_name: "Parakeet Ultra".into(),
                                            status_text: "Downloading Parakeet Ultra…".into(),
                                            detail_text: Some("Preparing files…".into()),
                                            progress: Some(0.64),
                                            is_loading: false,
                                        }),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 760.0, 260.0, &vis, None);
                                }
                                TourAction::CaptureIndicatorOrbModelDownload => {
                                    let vis = IndicatorVisualState {
                                        kind: "dictation".into(),
                                        style: "glassOrb".into(),
                                        state: "idle".into(),
                                        hue: 0.65,
                                        glass_orb_size: "large".into(),
                                        glass_orb_tint: "indigo".into(),
                                        glass_orb_opacity: 0.95,
                                        model_transfer: Some(IndicatorModelTransferState {
                                            model_name: "Parakeet Ultra".into(),
                                            status_text: "Loading Parakeet Ultra…".into(),
                                            detail_text: None,
                                            progress: None,
                                            is_loading: true,
                                        }),
                                        ..Default::default()
                                    };
                                    push_indicator_tour(&indicator_win, 320.0, 248.0, &vis, None);
                                }
                                TourAction::CaptureContinueBar => {
                                    indicator_win.window.set_visible(false);
                                    backdrop_win.set_visible(false);
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.phase = None;
                                        m.session_id = None;
                                        m.continuing_meeting_id = None;
                                        m.continuing_meeting_title = None;
                                    }
                                    let _ = InterruptedMeetingMarkerStore::save(
                                        &state.paths.interrupted_meeting_file(),
                                        "meet-tour-1",
                                        Utc::now() - ChronoDuration::minutes(8),
                                    );
                                    main_win.window.set_visible(true);
                                    restore_or_focus_hwnd(main_win.window.hwnd());
                                    eval_push(&main_win.webview, "nav.open", &json!({ "screen": "home" }));
                                    eval_push(&main_win.webview, "meeting.changed", &serde_json::Value::Null);
                                    let _ = main_win.webview.evaluate_script(
                                        "setTimeout(() => document.querySelector('.mc-main')?.click(), 300);",
                                    );
                                }
                                TourAction::CaptureCompanionRejoin => {
                                    main_win.window.set_visible(false);
                                    backdrop_win.set_visible(true);
                                    restore_or_focus_hwnd(backdrop_win.hwnd());
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.phase = Some(MeetingPhase::Detecting);
                                        m.title = Some("Windows Parity Launch Review".to_string());
                                        m.app_name = Some("Microsoft Teams".to_string());
                                        m.continuing_meeting_id = Some("meet-tour-1".to_string());
                                        m.continuing_meeting_title = Some("Windows Parity Launch Review".to_string());
                                        m.resumed_at = None;
                                    }
                                    position_companion_window(
                                        &companion_win.window,
                                        &companion_win.webview,
                                        CompanionMode::Detect,
                                    );
                                    companion_win.window.set_visible(true);
                                    restore_or_focus_hwnd(companion_win.window.hwnd());
                                    eval_push(&companion_win.webview, "meeting.changed", &serde_json::Value::Null);
                                    eval_push(
                                        &companion_win.webview,
                                        "companion.mode",
                                        &json!({ "mode": "detect" }),
                                    );
                                }
                            }
                        }
                    }
                    let _ = ack_tx.send(());
                } else if let Some(idx_s) = cmd.strip_prefix("tour-snap:") {
                    if let Ok(idx) = idx_s.parse::<usize>() {
                        if let Some(step) = steps.get(idx) {
                            let hwnd = match &step.action {
                                TourAction::CaptureCompanionPanel
                                | TourAction::CaptureCompanionDock
                                | TourAction::CaptureCompanionDetect
                                | TourAction::CaptureCompanionRejoin => companion_win.window.hwnd(),
                                TourAction::CaptureOnboarding => onboarding_win.window.hwnd(),
                                TourAction::CaptureIndicatorPill
                                | TourAction::CaptureIndicatorLockedMic
                                | TourAction::CaptureIndicatorProcessing
                                | TourAction::CaptureIndicatorDone
                                | TourAction::CaptureIndicatorError
                                | TourAction::CaptureIndicatorWordLearn
                                | TourAction::CaptureIndicatorPasteHint
                                | TourAction::CaptureIndicatorOrb
                                | TourAction::CaptureIndicatorMeeting
                                | TourAction::CaptureIndicatorImmediateRecording
                                | TourAction::CaptureIndicatorModelDownload
                                | TourAction::CaptureIndicatorOrbModelDownload => {
                                    indicator_win.window.hwnd()
                                }
                                _ => main_win.window.hwnd(),
                            };
                            let target_png = out_dir_owned.join(step.file_name);
                            let transparent = !matches!(
                                &step.action,
                                TourAction::FocusMain
                                    | TourAction::MainNav(_)
                                    | TourAction::MainReloadLight
                                    | TourAction::CaptureLiveMeetingMain
                                    | TourAction::CaptureOnboarding
                                    | TourAction::CaptureContinueBar
                            );
                            let _ = if transparent {
                                capture_screen_around_hwnd_png(hwnd, 24, &target_png)
                                    .or_else(|_| capture_hwnd_png(hwnd, &target_png))
                            } else {
                                capture_hwnd_png(hwnd, &target_png)
                            };
                        }
                    }
                    let _ = ack_tx.send(());
                } else if cmd == "tour-done" {
                    let mut captured = Vec::new();
                    let mut prev_nav_hash: Option<(String, String)> = None;
                    for (idx, step) in steps.iter().enumerate() {
                        let path = out_dir_owned.join(step.file_name);
                        let bytes = std::fs::read(&path).unwrap_or_else(|e| {
                            eprintln!("Missing visual tour screenshot {}: {e}", path.display());
                            std::process::exit(1);
                        });
                        if bytes.len() <= 2048 {
                            eprintln!(
                                "Visual tour screenshot {} looks blank/too small ({} bytes)",
                                path.display(),
                                bytes.len()
                            );
                            std::process::exit(1);
                        }
                        let digest = format!("{:x}", Sha256::digest(&bytes));
                        if (1..=11).contains(&idx) {
                            if let Some((ref prev_name, ref prev_digest)) = prev_nav_hash {
                                if prev_digest == &digest {
                                    eprintln!(
                                        "Visual tour navigation stalled: {} is identical to {} ({})",
                                        step.file_name, prev_name, digest
                                    );
                                    std::process::exit(1);
                                }
                            }
                            prev_nav_hash = Some((step.file_name.to_string(), digest.clone()));
                        }
                        captured.push(json!({
                            "file": step.file_name,
                            "bytes": bytes.len(),
                            "sha256": &digest[..12],
                        }));
                    }
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&json!({
                            "ok": true,
                            "captured": captured,
                        }))
                        .unwrap_or_default()
                    );
                    *control_flow = ControlFlow::Exit;
                }
            }
            _ => {}
        }
    });
}

fn seed_tour_data(state: &AppState) -> Result<()> {
    state.settings.update(|s| {
        s.onboarding_completed = true;
        s.local_api_enabled = true;
    })?;

    let now = Utc::now();
    let d1 = DictationRecord {
        id: "dict-tour-1".to_string(),
        title: "The invoice is $250 for 21 seats at 2:50 p.m.".to_string(),
        text: "The invoice is $250 for 21 seats at 2:50 p.m. Please send confirmation before Friday."
            .to_string(),
        raw_text: Some(
            "the invoice is two hundred fifty dollars for twenty one seats at two fifty p m please send confirmation before friday"
                .to_string(),
        ),
        created_at: now.to_rfc3339(),
        app_name: Some("VS Code".to_string()),
        bundle_id: Some("win.code.exe".to_string()),
        url: None,
        duration_seconds: 7.4,
        word_count: 16,
        folder_path: None,
        audio_path: None,
        tags: vec!["billing".to_string()],
        context_json: None,
        mode: "dictation".to_string(),
        external_id: None,
    };
    state.store.insert_dictation(&d1)?;
    let _ = state.archive.write_dictation(&d1);

    let d2 = DictationRecord {
        id: "dict-tour-2".to_string(),
        title: "Ship release zip with DirectML runtime beside binary".to_string(),
        text: "Ship release zip with DirectML runtime beside binary and verify hotkey lock mode."
            .to_string(),
        raw_text: None,
        created_at: (now - ChronoDuration::days(1)).to_rfc3339(),
        app_name: Some("VS Code".to_string()),
        bundle_id: Some("win.code.exe".to_string()),
        url: None,
        duration_seconds: 12.6,
        word_count: 14,
        folder_path: None,
        audio_path: None,
        tags: vec![],
        context_json: None,
        mode: "dictation".to_string(),
        external_id: None,
    };
    state.store.insert_dictation(&d2)?;

    let d3 = DictationRecord {
        id: "dict-tour-3".to_string(),
        title: "Follow up on WASAPI loopback sample-rate conversion".to_string(),
        text: "Follow up on WASAPI loopback sample-rate conversion and speaker diarization thresholds."
            .to_string(),
        raw_text: None,
        created_at: (now - ChronoDuration::days(3)).to_rfc3339(),
        app_name: Some("Microsoft Edge".to_string()),
        bundle_id: Some("win.msedge.exe".to_string()),
        url: None,
        duration_seconds: 9.8,
        word_count: 11,
        folder_path: None,
        audio_path: None,
        tags: vec![],
        context_json: None,
        mode: "dictation".to_string(),
        external_id: None,
    };
    state.store.insert_dictation(&d3)?;

    let memo1 = MemoRecord {
        id: "memo-tour-1".to_string(),
        title: "Packaging & DirectML verification".to_string(),
        text: "Verify DirectML.dll beside resonant.exe and confirm PerMonitorV2 DPI scaling on Windows 11.".to_string(),
        created_at: (now - ChronoDuration::minutes(22)).to_rfc3339(),
        duration_seconds: 5.2,
        word_count: 13,
        audio_path: None,
        tags: vec!["release".to_string()],
    };
    state.store.insert_memo(&memo1)?;
    let _ = state.archive.write_memo(&memo1);

    state.store.insert_folder(&FolderRecord {
        id: "folder-eng".to_string(),
        name: "Engineering".to_string(),
        emoji: None,
        built_in: false,
        created_at: (now - ChronoDuration::days(5)).to_rfc3339(),
    })?;

    let meet1 = MeetingRecord {
        id: "meet-tour-1".to_string(),
        title: "Windows Parity Launch Review".to_string(),
        started_at: (now - ChronoDuration::hours(2)).to_rfc3339(),
        ended_at: Some((now - ChronoDuration::minutes(95)).to_rfc3339()),
        scheduled_start: None,
        scheduled_end: None,
        duration_seconds: 1500.0,
        word_count: 1840,
        app_name: Some("Microsoft Teams".to_string()),
        conferencing_url: Some("https://teams.microsoft.com/l/meetup-join/tour".to_string()),
        organizer: Some("Maya Patel".to_string()),
        calendar_name: Some("Engineering".to_string()),
        location: Some("Microsoft Teams".to_string()),
        calendar_account: None,
        is_recurring: false,
        summary: Some("Confirmed WASAPI loopback, DirectML Parakeet TDT v3 inference, ITN rules, and 150 WebUI bridge RPCs.".to_string()),
        enhanced_notes: Some("### Discussion\n- **Audio & STT**: WASAPI loopback + Parakeet TDT v3 DirectML verified.\n- **Security**: Secrets encrypted via Windows DPAPI.\n\n### Next Steps\n- [ ] Publish signed Windows ZIP artifact (Maya)".to_string()),
        user_notes: Some("Remember to check glass orb overlay on 4K displays.".to_string()),
        post_meeting_notes: None,
        action_items: vec![ActionItem {
            id: Some("ai-1".to_string()),
            text: "Publish signed Windows bundle alongside DirectML.dll".to_string(),
            owner: Some("Maya Patel".to_string()),
            due: Some("Friday".to_string()),
            done: false,
            seconds: Some(142.0),
        }],
        bookmarks: vec![Bookmark {
            label: "DirectML fallback confirmed".to_string(),
            seconds: 95.0,
        }],
        people: vec![
            Person {
                name: Some("Maya Patel".to_string()),
                email: Some("maya@resonant.example".to_string()),
            },
            Person {
                name: Some("Alex Kim".to_string()),
                email: Some("alex.k@partner.example".to_string()),
            },
        ],
        transcript_md: Some("**Maya Patel** (0:18)\nParakeet v3 DirectML initialized cleanly with CPU fallback.\n\n**Alex Kim** (1:35)\nITN formatted two hundred fifty dollars as $250.".to_string()),
        refined_transcript_md: None,
        speaker_aliases: HashMap::new(),
        has_audio: false,
        audio_path: None,
        folder_id: Some("folder-eng".to_string()),
        pinned: false,
        template_id: Some("topics".to_string()),
        active_jsonl_path: None,
        tags: vec!["launch".to_string()],
        enhanced_notes_engine: None,
        calendar_event_id: None,
        screen_scenes: Vec::new(),
    };
    state.store.insert_meeting(&meet1)?;
    let _ = state.archive.write_meeting(&meet1);

    state.store.insert_dictionary_word(&DictionaryWordRecord {
        id: "dict-w-1".to_string(),
        spoken: "direct m l".to_string(),
        written: "DirectML".to_string(),
        auto_learned: false,
        suppressed: false,
        created_at: now.to_rfc3339(),
    })?;
    state.store.insert_smart_link(&SmartLinkDTO {
        id: "sl-1".to_string(),
        trigger: "roadmap".to_string(),
        url: "https://www.onresonant.com/roadmap".to_string(),
        label: "Resonant Roadmap".to_string(),
        is_enabled: true,
    })?;

    Ok(())
}
