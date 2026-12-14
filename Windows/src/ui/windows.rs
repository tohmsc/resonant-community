use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tao::dpi::{LogicalPosition, LogicalSize};
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoop, EventLoopBuilder, EventLoopProxy};
use tao::platform::windows::{WindowBuilderExtWindows, WindowExtWindows};
use tao::window::{Icon, Window, WindowBuilder, WindowId};
use tracing::{info, warn};
use wry::http::Response;
use wry::{WebContext, WebView, WebViewBuilder, WebViewBuilderExtWindows};

use crate::app_state::{AppState, HostEvent, IndicatorVisualState, Surface, SurfaceTarget};
use crate::audio::enumerate_capture_devices;
use crate::meetings::{CompanionMode, MeetingPhase};
use crate::models::catalog::is_dictation_model_downloaded;
use crate::ui::bridge::{extract_params, is_allowed_origin};
use crate::ui::tray::{TrayAction, TrayController, TrayMenuContext};
use crate::win32::shell::open_url;
use crate::win32::window_chrome::{
    apply_window_chrome, install_frameless_window_chrome, install_session_power_listener,
    is_windows_11, is_windows_dark_mode, monitor_work_area_for_display_or_active_context,
    monitor_work_area_for_hwnd, restore_or_focus_hwnd, set_exclude_from_capture,
    set_session_end_handler, set_topmost_noactivate, set_window_click_through,
    show_hwnd_noactivate, show_window_system_menu, subclass_webview_children_for_nchittest,
    supports_system_backdrop, theme_background_rgba, update_maximize_button_rect,
    WindowBackdropStyle, WindowCornerStyle,
};

static NEXT_INSTANCE_ID: AtomicU64 = AtomicU64::new(1);

const WEBUI_INDEX_HTML: &[u8] = include_bytes!("../../../Sources/Resonant/WebUIBundle/index.html");
const INDICATOR_HTML: &[u8] = include_bytes!("../../assets/indicator.html");
const GEIST_FONT: &[u8] = include_bytes!("../../assets/geist-latin.woff2");
const APP_ICON_ICO: &[u8] = include_bytes!("../../assets/resonant.ico");

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HitRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

pub fn point_in_regions(regions: &[HitRect], x: f64, y: f64) -> bool {
    regions.iter().any(|r| {
        r.width > 0.0
            && r.height > 0.0
            && x >= r.x
            && x <= r.x + r.width
            && y >= r.y
            && y <= r.y + r.height
    })
}

#[derive(Debug, Clone)]
pub enum GuiEvent {
    Host(HostEvent),
    Tick,
    IndicatorRegions(Vec<HitRect>),
    #[allow(dead_code)]
    Custom(String),
}

pub struct SurfaceWindow {
    pub surface: Surface,
    pub instance_id: u64,
    pub generation: u64,
    pub window: Window,
    pub webview: WebView,
}

pub struct IndicatorWindow {
    pub window: Window,
    pub webview: WebView,
    pub visible: bool,
    pub last_style: String,
    pub interactive_regions: Vec<HitRect>,
    pub click_through: bool,
}

pub fn load_app_icon() -> Option<Icon> {
    let img = image::load_from_memory(APP_ICON_ICO).ok()?.into_rgba8();
    let (w, h) = img.dimensions();
    Icon::from_rgba(img.into_raw(), w, h).ok()
}

pub fn resonant_origin() -> String {
    if let Ok(dev) = std::env::var("RESONANT_WEBUI_DEV_URL") {
        let trimmed = dev.trim().trim_end_matches('/');
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    "https://resonant.localhost".to_string()
}

pub fn build_webui_init_script(surface: Surface, instance_id: u64, generation: u64) -> String {
    build_webui_init_script_with_chrome(surface, instance_id, generation, false)
}

pub fn build_webui_init_script_with_chrome(
    surface: Surface,
    instance_id: u64,
    generation: u64,
    mica_active: bool,
) -> String {
    let surface_name = match surface {
        Surface::Main => "main",
        Surface::Companion => "companion",
        Surface::Auth => "auth",
        Surface::Onboarding => "onboarding",
    };
    let win_ver_class = if is_windows_11() { "win11" } else { "win10" };
    let mica_class = if mica_active {
        "win-mica"
    } else if surface == Surface::Companion && supports_system_backdrop() {
        "win-acrylic"
    } else {
        ""
    };
    format!(
        r#"(function() {{
  function markWin() {{
    if (document.documentElement) {{
      var cl = document.documentElement.classList;
      cl.add("platform-win", "{win_ver_class}");
      if ("{mica_class}") cl.add("{mica_class}");
      document.documentElement.style.setProperty("--win-radius", "8px");
    }}
  }}
  markWin();
  if (!document.documentElement) {{
    new MutationObserver(function(_m, obs) {{
      if (document.documentElement) {{
        markWin();
        obs.disconnect();
      }}
    }}).observe(document, {{ childList: true, subtree: true }});
  }}

  var currentGeneration = {generation};
  window.__resonantSyncGeneration = function(g) {{
    if (typeof g === "number" && isFinite(g)) {{
      currentGeneration = g;
    }}
  }};

  var seq = 1;
  var pending = new Map();
  window.__resonantReply = function(id, ok, payload) {{
    var entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    if (ok) {{
      entry.resolve(JSON.stringify(payload));
    }} else {{
      var msg = (payload && payload.error) ? payload.error : String(payload || "Bridge error");
      entry.reject(new Error(msg));
    }}
  }};

  window.webkit = window.webkit || {{}};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {{}};
  window.webkit.messageHandlers.resonant = {{
    postMessage: function(body) {{
      return new Promise(function(resolve, reject) {{
        var id = seq++;
        pending.set(id, {{ resolve: resolve, reject: reject }});
        try {{
          window.ipc.postMessage(JSON.stringify({{
            kind: "rpc",
            id: id,
            surface: "{surface_name}",
            instanceId: {instance_id},
            generation: currentGeneration,
            method: body && body.method,
            params: body ? body.params : null
          }}));
        }} catch (err) {{
          pending.delete(id);
          reject(err);
        }}
      }});
    }}
  }};

  window.__resonantWinChrome = function(action) {{
    try {{
      window.ipc.postMessage(JSON.stringify({{
        kind: "chrome",
        surface: "{surface_name}",
        action: action
      }}));
    }} catch (_e) {{}}
  }};

  window.__resonantWinChromeRect = function(rect) {{
    try {{
      if (!rect) return;
      window.ipc.postMessage(JSON.stringify({{
        kind: "chrome",
        surface: "{surface_name}",
        action: "maxRect",
        x: rect.x,
        y: rect.y,
        width: rect.width,
        height: rect.height
      }}));
    }} catch (_e) {{}}
  }};
}})();"#,
        surface_name = surface_name,
        instance_id = instance_id,
        generation = generation,
        win_ver_class = win_ver_class,
        mica_class = mica_class,
    )
}

pub fn build_indicator_init_script() -> &'static str {
    r#"(function() {
  if (document.documentElement) {
    document.documentElement.classList.add("platform-win");
  }
  window.chrome = window.chrome || {};
  var origPost = window.chrome.webview && window.chrome.webview.postMessage
    ? window.chrome.webview.postMessage.bind(window.chrome.webview)
    : null;
  window.chrome.webview = window.chrome.webview || {};
  window.chrome.webview.postMessage = function(msg) {
    try {
      var serialized = (typeof msg === "string") ? msg : JSON.stringify(msg);
      if (window.ipc && typeof window.ipc.postMessage === "function") {
        window.ipc.postMessage(serialized);
        return;
      }
      if (origPost) {
        origPost(serialized);
      }
    } catch (_e) {}
  };
})();"#
}

pub fn create_webview_for_surface(
    event_loop: &tao::event_loop::EventLoopWindowTarget<GuiEvent>,
    web_ctx: &mut WebContext,
    state: Arc<AppState>,
    proxy: EventLoopProxy<GuiEvent>,
    surface: Surface,
    url_path: &str,
    transparent: bool,
) -> anyhow::Result<SurfaceWindow> {
    let s = state.settings.snapshot();
    let app_icon = load_app_icon();

    // Windows 10 has no rounded DWM frame: tao's undecorated shadow keeps a 1px system
    // border plus invisible resize insets on the left, right and bottom (a light outline
    // around a dark window). Drop it there; resize edges come from our WM_NCHITTEST and
    // the 1px DWM frame extension keeps the drop shadow. Windows 11 keeps it for DWM
    // rounded corners and its theme-aware border.
    let mut wb = WindowBuilder::new()
        .with_decorations(false)
        .with_undecorated_shadow(is_windows_11());
    wb = match surface {
        Surface::Main => wb
            .with_title("Resonant")
            .with_inner_size(LogicalSize::new(1120.0, 740.0))
            .with_min_inner_size(LogicalSize::new(390.0, 560.0))
            .with_resizable(true)
            .with_skip_taskbar(!s.show_in_dock),
        Surface::Auth => wb
            .with_title("Sign in to Resonant")
            .with_inner_size(LogicalSize::new(440.0, 600.0))
            .with_resizable(false),
        Surface::Onboarding => wb
            .with_title("Welcome to Resonant")
            .with_inner_size(LogicalSize::new(680.0, 660.0))
            .with_resizable(false),
        Surface::Companion => {
            let (w, h) = CompanionMode::Dock.size_dip();
            wb.with_title("Resonant Meeting Companion")
                .with_inner_size(LogicalSize::new(w as f64, h as f64))
                .with_resizable(false)
                .with_transparent(true)
                .with_always_on_top(true)
                .with_skip_taskbar(true)
        }
    };
    if let Some(ic) = app_icon.clone() {
        wb = wb.with_window_icon(Some(ic.clone())).with_taskbar_icon(Some(ic));
    }

    let window = wb.build(event_loop)?;
    let hwnd = window.hwnd();
    let dark_mode = is_windows_dark_mode();
    let corner_style = if surface == Surface::Companion {
        companion_corner_style(CompanionMode::Dock)
    } else {
        WindowCornerStyle::Round
    };
    let backdrop = if !transparent && supports_system_backdrop() {
        WindowBackdropStyle::Mica
    } else {
        WindowBackdropStyle::None
    };
    let chrome_applied = apply_window_chrome(hwnd, dark_mode, corner_style, backdrop);
    let mica_active = chrome_applied && backdrop == WindowBackdropStyle::Mica;

    if surface == Surface::Companion {
        set_exclude_from_capture(hwnd, true);
        set_topmost_noactivate(hwnd);
    } else {
        let hover_proxy = proxy.clone();
        let hover_cb = Arc::new(move |hovered: bool| {
            let _ = hover_proxy.send_event(GuiEvent::Custom(format!(
                "maxhover:{surface:?}:{}",
                if hovered { 1 } else { 0 }
            )));
        });
        let theme_proxy = proxy.clone();
        let theme_cb = Arc::new(move |is_dark: bool| {
            let _ = theme_proxy.send_event(GuiEvent::Host(HostEvent::SystemThemeChanged(is_dark)));
        });
        install_frameless_window_chrome(
            hwnd,
            surface == Surface::Main,
            if surface == Surface::Main {
                Some(hover_cb)
            } else {
                None
            },
            if surface == Surface::Main {
                Some(theme_cb)
            } else {
                None
            },
        );
        if surface == Surface::Main {
            let shutdown_state = Arc::clone(&state);
            set_session_end_handler(
                hwnd,
                Arc::new(move || {
                    shutdown_state.prepare_for_shutdown();
                }),
            );
        }
        if matches!(surface, Surface::Main | Surface::Onboarding) {
            let sp_state = Arc::clone(&state);
            let destroy_state = Arc::clone(&state);
            let registered = install_session_power_listener(
                hwnd,
                Arc::new(move |ev| {
                    crate::runaway_guard::handle_session_power_event(&sp_state, ev);
                }),
                Some(Arc::new(move |destroyed_hwnd| {
                    destroy_state
                        .runaway_guard
                        .note_listener_destroyed(destroyed_hwnd);
                })),
            );
            state
                .runaway_guard
                .note_listener_registration(hwnd, registered);
            if !registered {
                tracing::warn!(hwnd, "WTSRegisterSessionNotification failed; dictation start reads the live session state until a retry succeeds");
            }
        }
    }

    let full_url = format!("{}{}", resonant_origin(), url_path);
    let instance_id = NEXT_INSTANCE_ID.fetch_add(1, Ordering::Relaxed);
    let generation = state.current_generation();
    let init_js = build_webui_init_script_with_chrome(surface, instance_id, generation, mica_active);

    let ipc_state = Arc::clone(&state);
    let ipc_proxy = proxy.clone();
    let ipc_dev = std::env::var("RESONANT_WEBUI_DEV_URL").ok();
    let nav_dev = ipc_dev.clone();

    let mut builder = WebViewBuilder::new_with_web_context(web_ctx)
        .with_https_scheme(true)
        .with_custom_protocol("resonant".into(), |_id, req| serve_custom_protocol(req.uri().path()))
        .with_initialization_script(&init_js)
        .with_ipc_handler(move |req| {
            let source_uri = req.uri().to_string();
            handle_webui_ipc(
                &ipc_state,
                &ipc_proxy,
                surface,
                instance_id,
                ipc_dev.as_deref(),
                &source_uri,
                req.body(),
            );
        })
        .with_navigation_handler(move |url| is_allowed_origin(&url, nav_dev.as_deref()))
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
        .with_url(&full_url);

    if transparent || mica_active {
        builder = builder
            .with_transparent(true)
            .with_background_color((0, 0, 0, 0));
    } else {
        builder = builder.with_background_color(theme_background_rgba(dark_mode));
    }

    let webview = builder.build(&window)?;
    if surface != Surface::Companion {
        subclass_webview_children_for_nchittest(hwnd);
    }
    Ok(SurfaceWindow {
        surface,
        instance_id,
        generation,
        window,
        webview,
    })
}

pub fn create_indicator_window(
    event_loop: &tao::event_loop::EventLoopWindowTarget<GuiEvent>,
    web_ctx: &mut WebContext,
    state: Arc<AppState>,
    proxy: EventLoopProxy<GuiEvent>,
    visible: bool,
) -> anyhow::Result<IndicatorWindow> {
    let window = WindowBuilder::new()
        .with_title("Resonant Indicator")
        .with_decorations(false)
        // A transparent overlay: no frame, shadow or resize insets around the surfaces it draws.
        .with_undecorated_shadow(false)
        .with_transparent(true)
        .with_always_on_top(true)
        .with_skip_taskbar(true)
        .with_visible(visible)
        .with_inner_size(LogicalSize::new(460.0, 220.0))
        .build(event_loop)?;

    let hwnd = window.hwnd();
    set_topmost_noactivate(hwnd);
    apply_indicator_click_through(&window, true);

    let ipc_state = Arc::clone(&state);
    let ipc_proxy = proxy;

    let webview = WebViewBuilder::new_with_web_context(web_ctx)
        .with_https_scheme(true)
        .with_custom_protocol("resonant".into(), |_id, req| serve_custom_protocol(req.uri().path()))
        .with_transparent(true)
        .with_background_color((0, 0, 0, 0))
        .with_initialization_script(build_indicator_init_script())
        .with_ipc_handler(move |req| {
            let source_uri = req.uri().to_string();
            handle_indicator_ipc(&ipc_state, &ipc_proxy, &source_uri, req.body());
        })
        .with_navigation_handler(move |url| is_allowed_origin(&url, None))
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
        .with_url("https://resonant.localhost/indicator.html")
        .build(&window)?;

    Ok(IndicatorWindow {
        window,
        webview,
        visible,
        last_style: "bottomPill".to_string(),
        interactive_regions: Vec::new(),
        click_through: true,
    })
}

fn serve_custom_protocol(path: &str) -> Response<Cow<'static, [u8]>> {
    let clean = path.trim_start_matches('/');
    let (mime, bytes): (&str, &'static [u8]) = if clean == "indicator.html" {
        ("text/html; charset=utf-8", INDICATOR_HTML)
    } else if clean == "geist-latin.woff2" {
        ("font/woff2", GEIST_FONT)
    } else {
        ("text/html; charset=utf-8", WEBUI_INDEX_HTML)
    };
    Response::builder()
        .status(200)
        .header("Content-Type", mime)
        .body(Cow::Borrowed(bytes))
        .unwrap_or_else(|_| Response::new(Cow::Borrowed(b"" as &[u8])))
}

/// Validates WebView IPC origin strictly from the native WebView source URI.
pub fn accept_webui_ipc_origin(source_uri: &str, dev_url: Option<&str>) -> bool {
    is_allowed_origin(source_uri, dev_url)
}

fn apply_indicator_click_through(window: &Window, click_through: bool) {
    if window.set_ignore_cursor_events(click_through).is_err() {
        set_window_click_through(window.hwnd(), click_through);
    }
}

fn handle_webui_ipc(
    state: &Arc<AppState>,
    proxy: &EventLoopProxy<GuiEvent>,
    surface: Surface,
    instance_id: u64,
    dev_url: Option<&str>,
    source_uri: &str,
    raw_body: &str,
) {
    let Ok(msg) = serde_json::from_str::<Value>(raw_body) else {
        return;
    };
    let kind = msg.get("kind").and_then(Value::as_str).unwrap_or("rpc");
    let id = msg.get("id").and_then(Value::as_u64).unwrap_or(0);
    if !accept_webui_ipc_origin(source_uri, dev_url) {
        if kind != "chrome" {
            let _ = proxy.send_event(GuiEvent::Custom(format!(
                "reply:{surface:?}:{instance_id}:{id}:0:{}",
                json!({ "error": "Untrusted origin" })
            )));
        }
        return;
    }

    if kind == "chrome" {
        let action = msg.get("action").and_then(Value::as_str).unwrap_or("");
        if action == "maxRect" {
            let x = msg.get("x").and_then(Value::as_f64).unwrap_or(0.0);
            let y = msg.get("y").and_then(Value::as_f64).unwrap_or(0.0);
            let w = msg.get("width").and_then(Value::as_f64).unwrap_or(0.0);
            let h = msg.get("height").and_then(Value::as_f64).unwrap_or(0.0);
            let _ = proxy.send_event(GuiEvent::Custom(format!(
                "maxrect:{surface:?}:{x}:{y}:{w}:{h}"
            )));
        } else {
            let _ = proxy.send_event(GuiEvent::Custom(format!("chrome:{surface:?}:{action}")));
        }
        return;
    }

    let method = msg
        .get("method")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let generation = msg.get("generation").and_then(Value::as_u64);
    let params = match extract_params(&msg) {
        Ok(p) => p,
        Err(e) => {
            let _ = proxy.send_event(GuiEvent::Custom(format!(
                "reply:{surface:?}:{instance_id}:{id}:0:{}",
                json!({ "error": e.message })
            )));
            return;
        }
    };

    let state_bg = Arc::clone(state);
    let proxy_bg = proxy.clone();
    state.tokio_rt.spawn(async move {
        let res = crate::ui::bridge::dispatch_bridge_rpc(
            state_bg,
            surface,
            &method,
            &params,
            generation,
        )
        .await;
        match res {
            Ok(val) => {
                let serialized = serde_json::to_string(&val).unwrap_or_else(|_| "null".to_string());
                let _ = proxy_bg.send_event(GuiEvent::Custom(format!(
                    "reply:{surface:?}:{instance_id}:{id}:1:{serialized}"
                )));
            }
            Err(err) => {
                let err_json = json!({ "error": err.message }).to_string();
                let _ = proxy_bg.send_event(GuiEvent::Custom(format!(
                    "reply:{surface:?}:{instance_id}:{id}:0:{err_json}"
                )));
            }
        }
    });
}

fn handle_indicator_ipc(
    state: &Arc<AppState>,
    proxy: &EventLoopProxy<GuiEvent>,
    source_uri: &str,
    raw_body: &str,
) {
    if !accept_webui_ipc_origin(source_uri, None) {
        return;
    }
    let Ok(msg) = serde_json::from_str::<Value>(raw_body) else {
        return;
    };
    if let Some(regions) = msg.get("indicatorRegions").and_then(Value::as_array) {
        let parsed: Vec<HitRect> = regions
            .iter()
            .filter_map(|v| {
                Some(HitRect {
                    x: v.get("x")?.as_f64()?,
                    y: v.get("y")?.as_f64()?,
                    width: v.get("width")?.as_f64()?,
                    height: v.get("height")?.as_f64()?,
                })
            })
            .collect();
        let _ = proxy.send_event(GuiEvent::IndicatorRegions(parsed));
    }
    if let Some(open) = msg.get("indicatorMenuOpen").and_then(Value::as_bool) {
        if let Ok(hh) = state.hotkey_handle.lock() {
            if let Some(ref h) = *hh {
                h.set_indicator_menu_open(open);
            }
        }
    }
    if let Some(in_use) = msg.get("indicatorInUse").and_then(Value::as_bool) {
        state.indicator_in_use.store(in_use, Ordering::SeqCst);
    }
    if let Some(act) = msg.get("indicatorAction").and_then(Value::as_str) {
        let st = Arc::clone(state);
        match act {
            "stop" | "dictation.stop" => {
                state.tokio_rt.spawn_blocking(move || {
                    let _ = st.stop_dictation();
                });
            }
            "cancel" | "dictation.cancel" => {
                st.cancel_dictation();
            }
            "command.cancel" => {
                st.cancel_active_command_run();
            }
            "command.dismissReply" => {
                st.dismiss_command_reply_indicator();
            }
            "command.copyReply" => {
                st.copy_last_command_reply();
                st.dismiss_command_reply_indicator();
            }
            "command.pasteReply" => {
                let st_paste = Arc::clone(&st);
                state.tokio_rt.spawn_blocking(move || {
                    st_paste.paste_last_command_reply();
                });
            }
            "command.openReply" => {
                let item_id = msg
                    .get("itemId")
                    .and_then(Value::as_str)
                    .map(|s| s.to_string());
                st.open_command_reply_in_main(item_id.as_deref());
                st.dismiss_command_reply_indicator();
            }
            "meeting.stop" => {
                state.tokio_rt.spawn_blocking(move || {
                    let _ = st.stop_meeting();
                });
            }
            "meeting.togglePause" => {
                st.toggle_meeting_pause();
            }
            "meeting.open" => {
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                    route: Some(json!({ "screen": "meetings" })),
                }));
            }
            "openMain" => {
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain { route: None }));
            }
            "startDictation" => {
                state.tokio_rt.spawn_blocking(move || {
                    if let Err(err) = st.clone().start_dictation("dictation") {
                        st.show_dictation_error(err.to_string());
                    }
                });
            }
            "wordLearn.save" => {
                if let (Some(spoken), Some(written)) = (
                    msg.get("spoken")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                    msg.get("written")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                ) {
                    let _ = st.store.insert_dictionary_word(&crate::db::DictionaryWordRecord {
                        id: uuid::Uuid::new_v4().to_string(),
                        spoken: spoken.to_string(),
                        written: written.to_string(),
                        auto_learned: true,
                        suppressed: false,
                        created_at: chrono::Utc::now().to_rfc3339(),
                    });
                    st.push("feed.changed", Value::Null);
                }
                st.restore_indicator_after_transient();
            }
            "wordLearn.suppress" => {
                if let (Some(spoken), Some(written)) = (
                    msg.get("spoken")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                    msg.get("written")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                ) {
                    st.suppress_word_learn(spoken, written);
                } else {
                    st.restore_indicator_after_transient();
                }
            }
            "wordLearn.undo" => {
                if let (Some(spoken), Some(written)) = (
                    msg.get("spoken")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                    msg.get("written")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|v| !v.is_empty()),
                ) {
                    st.undo_word_learn(spoken, written);
                } else {
                    st.restore_indicator_after_transient();
                }
            }
            "wordLearn.dismiss" | "pasteHint.dismiss" | "notice.dismiss" => {
                st.restore_indicator_after_transient();
            }
            "pasteRecovery.copy" => {
                st.copy_active_paste_recovery();
            }
            "pasteRecovery.paste" => {
                state.tokio_rt.spawn_blocking(move || {
                    st.retry_active_paste_recovery();
                });
            }
            "pasteRecovery.dismiss" => {
                st.dismiss_paste_recovery();
            }
            "modelStatus.useFallback" => {
                state.tokio_rt.spawn_blocking(move || {
                    if let Err(err) = st.switch_to_fallback_dictation_model() {
                        tracing::warn!(error = %err, "Failed switching to fallback speech model");
                    }
                });
            }
            "dictation.lock" => {
                st.lock_dictation_hands_free();
            }
            "dictation.retry" => {
                state.tokio_rt.spawn_blocking(move || {
                    if let Err(err) = st.clone().start_dictation("dictation") {
                        st.show_dictation_error(err.to_string());
                    }
                });
            }
            "mic.select" => {
                if let Some(sel) = msg
                    .get("micId")
                    .or_else(|| msg.get("id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                    .map(ToOwned::to_owned)
                {
                    state.tokio_rt.spawn_blocking(move || {
                        let _ = st.select_microphone_from_indicator(&sel);
                    });
                }
            }
            "models.menu" => {
                state.tokio_rt.spawn_blocking(move || st.show_indicator_models());
            }
            "model.select" => {
                if let Some(id) = msg.get("modelId").and_then(Value::as_str).map(ToOwned::to_owned) {
                    state.tokio_rt.spawn_blocking(move || {
                        // The pill can be a moment behind a model deleted in Settings.
                        if !is_dictation_model_downloaded(&st.paths.models_dir, &id) {
                            st.refresh_active_indicator();
                        } else if st.select_dictation_model(&id).is_ok() {
                            st.refresh_active_indicator();
                        }
                    });
                }
            }
            "error.openAudioSettings" => {
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                    route: Some(json!({ "screen": "settings", "section": "dictation" })),
                }));
            }
            "error.openModelsSettings" => {
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                    route: Some(json!({ "screen": "settings", "section": "speech-models" })),
                }));
            }
            "orb.move" => {
                if let (Some(x), Some(y)) = (
                    msg.get("x").and_then(Value::as_f64),
                    msg.get("y").and_then(Value::as_f64),
                ) {
                    if x.is_finite() && y.is_finite() {
                        let _ = st.settings.update(|s| {
                            s.glass_orb_position_x = x.clamp(0.02, 0.98);
                            s.glass_orb_position_y = y.clamp(0.05, 0.95);
                        });
                        if let Ok(dto) = serde_json::to_value(st.full_settings_dto()) {
                            st.push("settings.changed", dto);
                        }
                        st.refresh_active_indicator();
                    }
                }
            }
            "pill.move" => {
                if let (Some(x), Some(y)) = (
                    msg.get("x").and_then(Value::as_f64),
                    msg.get("y").and_then(Value::as_f64),
                ) {
                    if x.is_finite() && y.is_finite() {
                        let _ = st.settings.update(|s| {
                            s.bottom_pill_position_x = Some(x.clamp(0.02, 0.98));
                            s.bottom_pill_position_y = Some(y.clamp(0.02, 0.98));
                        });
                        if let Ok(dto) = serde_json::to_value(st.full_settings_dto()) {
                            st.push("settings.changed", dto);
                        }
                        st.refresh_active_indicator();
                        st.emit_host(HostEvent::RefreshTrayMenu);
                    }
                }
            }
            "circle.move" => {
                if let (Some(x), Some(y)) = (
                    msg.get("x").and_then(Value::as_f64),
                    msg.get("y").and_then(Value::as_f64),
                ) {
                    if x.is_finite() && y.is_finite() {
                        let _ = st.settings.update(|s| {
                            s.glass_circle_position_x = Some(x.clamp(0.02, 0.98));
                            s.glass_circle_position_y = Some(y.clamp(0.02, 0.98));
                        });
                        if let Ok(dto) = serde_json::to_value(st.full_settings_dto()) {
                            st.push("settings.changed", dto);
                        }
                        st.refresh_active_indicator();
                        st.emit_host(HostEvent::RefreshTrayMenu);
                    }
                }
            }
            "meeting.openCompanion" => {
                if let Ok(mut c) = st.companion.lock() {
                    c.set_mode("panel");
                }
                st.emit_host(HostEvent::SetCompanionMode("panel".to_string()));
                st.push_to(
                    Surface::Companion,
                    "companion.mode",
                    json!({ "mode": "panel" }),
                );
            }
            _ => {}
        }
    }
}

pub fn eval_push(webview: &WebView, name: &str, payload: &Value) {
    let name_js = serde_json::to_string(name).unwrap_or_else(|_| "\"\"".to_string());
    let payload_js = serde_json::to_string(payload).unwrap_or_else(|_| "null".to_string());
    let script = format!("window.__resonantPush && window.__resonantPush({name_js}, {payload_js});");
    let _ = webview.evaluate_script(&script);
}

pub fn eval_reply(webview: &WebView, id: u64, ok: bool, payload_json: &str) {
    let script = format!(
        "window.__resonantReply && window.__resonantReply({id}, {ok}, {payload_json});"
    );
    let _ = webview.evaluate_script(&script);
}

fn bottom_pill_geometry(
    vis: &IndicatorVisualState,
    mx: f64,
    my: f64,
    sw: f64,
    sh: f64,
) -> (f64, f64, f64, f64) {
    // The pill sits 18 DIP inside the window's bottom edge (room for its
    // shadow), so the window ends 2 DIP above the taskbar: a 20 DIP gap.
    let w = (sw - 32.0).clamp(460.0, 760.0);
    let h = 260.0;
    let x = if let Some(nx) = vis.bottom_pill_position_x {
        mx + (sw - w) * nx.clamp(0.02, 0.98)
    } else {
        mx + (sw - w) * 0.5
    };
    let y = if let Some(ny) = vis.bottom_pill_position_y {
        my + (sh - h) * ny.clamp(0.02, 0.98)
    } else {
        my + sh - h - 2.0
    };
    (w, h, x, y)
}

/// Computes the indicator window logical `(width, height, x, y)` within work area `(mx, my, sw, sh)`.
pub fn compute_indicator_geometry(
    vis: &IndicatorVisualState,
    mx: f64,
    my: f64,
    sw: f64,
    sh: f64,
) -> (f64, f64, f64, f64) {
    match vis.kind.as_str() {
        "commandReply" => {
            let w = (sw - 32.0).clamp(400.0, 560.0);
            let h = 260.0;
            (w, h, mx + (sw - w) * 0.5, my + sh - h - 16.0)
        }
        "wordLearn" | "pasteHint" | "notice" => {
            let w = (sw - 32.0).clamp(360.0, 520.0);
            let h = 220.0;
            (w, h, mx + (sw - w) * 0.5, my + sh - h - 16.0)
        }
        "meeting" => match vis.style.as_str() {
            "screenEdge" => {
                let w = 120.0;
                let h = 260.0;
                (w, h, mx + sw - w, my + (sh - h) * 0.42)
            }
            _ => {
                let w = (sw - 32.0).clamp(360.0, 620.0);
                let h = 110.0;
                (w, h, mx + (sw - w) * 0.5, my + sh - h - 14.0)
            }
        },
        _ => {
            if vis.kind == "dictation" && vis.state == "pasteRecovery" {
                return bottom_pill_geometry(vis, mx, my, sw, sh);
            }
            let has_transfer = vis.kind == "dictation"
                && vis.state == "idle"
                && vis.model_transfer.is_some();
            let has_runaway_warning = vis.kind == "dictation"
                && (vis.state == "recording" || vis.state == "listening")
                && vis
                    .runaway_warning_hint
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty());
            let needs_callout = has_transfer || has_runaway_warning;
            if vis.glass_circle_enabled == Some(true) {
                let w = (if needs_callout { 360.0_f64 } else { 340.0_f64 }).min(sw);
                let h = 240.0_f64.min(sh);
                let px = if let Some(nx) = vis.glass_circle_position_x {
                    mx + (sw - w) * nx.clamp(0.02, 0.98)
                } else {
                    mx + (sw - w) * 0.5
                };
                let py = if let Some(ny) = vis.glass_circle_position_y {
                    my + (sh - h) * ny.clamp(0.02, 0.98)
                } else {
                    my + 8.0
                };
                return (w, h, px, py);
            }
            match vis.style.as_str() {
                "glassOrb" => {
                    let (mut w, mut h): (f64, f64) = match vis.glass_orb_size.as_str() {
                        "small" => (140.0, 170.0),
                        "large" => (200.0, 230.0),
                        _ => (160.0, 195.0),
                    };
                    if needs_callout {
                        w = w.max(360.0).min(sw);
                        h = h.max(248.0).min(sh);
                    }
                    let px = mx + (sw - w) * vis.glass_orb_position_x.clamp(0.02, 0.98);
                    let py = my + (sh - h) * (1.0 - vis.glass_orb_position_y.clamp(0.05, 0.95));
                    (w, h, px, py)
                }
                "notch" => {
                    let w = (sw - 32.0).clamp(360.0, 620.0);
                    let h = 150.0;
                    (w, h, mx + (sw - w) * 0.5, my)
                }
                "bezelSlit" => {
                    let w = if needs_callout { 360.0 } else { 340.0 };
                    let h = if needs_callout { 136.0 } else { 76.0 };
                    (w, h, mx + (sw - w) * 0.5, my + sh - h - 6.0)
                }
                "menuBarGlyph" => {
                    let (w, h) = if needs_callout { (360.0, 136.0) } else { (180.0, 96.0) };
                    (w, h, mx + sw - w - 12.0, my + sh - h - 12.0)
                }
                "leftMarginSliver" | "leftSliver" => {
                    let w = if needs_callout { 360.0 } else { 200.0 };
                    let h = (sh * 0.5).max(200.0);
                    (w, h, mx, my + (sh - h) * 0.5)
                }
                "cornerChamfer" => {
                    let (w, h) = if needs_callout { (360.0, 156.0) } else { (160.0, 140.0) };
                    (w, h, mx + 10.0, my + sh - h - 10.0)
                }
                "caretDot" | "cursorDot" | "windowCornerPip" => (sw, sh, mx, my),
                // The Glass Pill and the bottom pill layouts; dragged positions persist (#220).
                _ => bottom_pill_geometry(vis, mx, my, sw, sh),
            }
        }
    }
}

/// Converts physical screen coordinates in `caret` and `window_rect` to monitor-local CSS DIPs.
pub fn normalize_indicator_coords_for_monitor(
    vis: &mut IndicatorVisualState,
    mx_phys: i32,
    my_phys: i32,
    scale: f64,
) {
    let s = scale.max(1.0);
    if let Some(ref mut c) = vis.caret {
        c.x = ((c.x - mx_phys) as f64 / s).round() as i32;
        c.y = ((c.y - my_phys) as f64 / s).round() as i32;
    }
    if let Some(ref mut r) = vis.window_rect {
        r.x = ((r.x - mx_phys) as f64 / s).round() as i32;
        r.y = ((r.y - my_phys) as f64 / s).round() as i32;
        r.width = ((r.width as f64) / s).round() as i32;
        r.height = ((r.height as f64) / s).round() as i32;
    }
}

pub fn position_indicator_window(
    window: &Window,
    webview: &WebView,
    vis: &mut IndicatorVisualState,
    pinned_display_id: Option<i64>,
) {
    let (mx, my, sw, sh, work_x_phys, work_y_phys, scale) =
        if let Some((wa, is_pinned)) =
            monitor_work_area_for_display_or_active_context(pinned_display_id, window.hwnd())
        {
            if is_pinned {
                let mon_left = wa.monitor_x_phys;
                let mon_top = wa.monitor_y_phys;
                let mon_right = mon_left + wa.monitor_w_phys;
                let mon_bottom = mon_top + wa.monitor_h_phys;
                if let Some(ref c) = vis.caret {
                    if c.x < mon_left || c.x >= mon_right || c.y < mon_top || c.y >= mon_bottom {
                        vis.caret = None;
                    }
                }
                if let Some(ref r) = vis.window_rect {
                    let r_right = r.x + r.width.max(1);
                    let r_bottom = r.y + r.height.max(1);
                    let intersects = r.x < mon_right
                        && r_right > mon_left
                        && r.y < mon_bottom
                        && r_bottom > mon_top;
                    if !intersects {
                        vis.window_rect = None;
                    }
                }
            }
            (
                wa.work_x,
                wa.work_y,
                wa.work_w,
                wa.work_h,
                (wa.work_x * wa.scale).round() as i32,
                (wa.work_y * wa.scale).round() as i32,
                wa.scale,
            )
        } else {
            let Some(monitor) = window.current_monitor().or_else(|| window.primary_monitor()) else {
                return;
            };
            let scale = monitor.scale_factor().max(1.0);
            let m_size = monitor.size();
            let m_pos = monitor.position();
            (
                m_pos.x as f64 / scale,
                m_pos.y as f64 / scale,
                m_size.width as f64 / scale,
                m_size.height as f64 / scale,
                m_pos.x,
                m_pos.y,
                scale,
            )
        };
    normalize_indicator_coords_for_monitor(vis, work_x_phys, work_y_phys, scale);

    let (w, h, x, y) = compute_indicator_geometry(vis, mx, my, sw, sh);
    vis.pill_menu_below = Some((y - my) < sh * 0.35);

    window.set_inner_size(LogicalSize::new(w, h));
    let phys = window.inner_size();
    let _ = webview.set_bounds(wry::Rect {
        position: wry::dpi::PhysicalPosition::new(0, 0).into(),
        size: wry::dpi::PhysicalSize::new(phys.width, phys.height).into(),
    });
    window.set_outer_position(LogicalPosition::new(x, y));
}

/// Keep the transparent pill/detect Companion free of DWM rectangular frame clipping so CSS
/// draws crisp rounded corners over per-pixel alpha transparency, while giving floating Panel
/// notes native Windows 11 rounded corners and Acrylic backdrop.
fn companion_corner_style(mode: CompanionMode) -> WindowCornerStyle {
    if mode == CompanionMode::Panel && is_windows_11() {
        WindowCornerStyle::Round
    } else {
        WindowCornerStyle::DoNotRound
    }
}

fn companion_backdrop_style(mode: CompanionMode) -> WindowBackdropStyle {
    if mode == CompanionMode::Panel && supports_system_backdrop() {
        WindowBackdropStyle::Acrylic
    } else {
        WindowBackdropStyle::None
    }
}

fn sync_companion_chrome(window: &Window, webview: &WebView, mode: CompanionMode, dark: bool) {
    let backdrop = companion_backdrop_style(mode);
    let applied = apply_window_chrome(window.hwnd(), dark, companion_corner_style(mode), backdrop);
    let acrylic_active = applied && backdrop == WindowBackdropStyle::Acrylic;
    let _ = webview.evaluate_script(&format!(
        "document.documentElement?.classList.toggle('win-acrylic', {});",
        if acrylic_active { "true" } else { "false" }
    ));
}

pub fn position_companion_window(window: &Window, webview: &WebView, mode: CompanionMode) {
    position_companion_window_at(window, webview, mode, 0.62, true, None);
}

pub fn position_companion_window_at(
    window: &Window,
    webview: &WebView,
    mode: CompanionMode,
    dock_fraction: f64,
    dock_is_right: bool,
    pinned_display_id: Option<i64>,
) {
    let (w_u, h_u) = mode.size_dip();
    let w = w_u as f64;
    let h = h_u as f64;
    window.set_inner_size(LogicalSize::new(w, h));
    let phys = window.inner_size();
    let _ = webview.set_bounds(wry::Rect {
        position: wry::dpi::PhysicalPosition::new(0, 0).into(),
        size: wry::dpi::PhysicalSize::new(phys.width, phys.height).into(),
    });

    let area = monitor_work_area_for_display_or_active_context(pinned_display_id, window.hwnd())
        .map(|(wa, _)| wa)
        .or_else(|| monitor_work_area_for_hwnd(window.hwnd()))
        .or_else(|| {
        let monitor = window.current_monitor().or_else(|| window.primary_monitor())?;
        let scale = monitor.scale_factor().max(1.0);
        let m_size = monitor.size();
        let m_pos = monitor.position();
        Some(crate::win32::window_chrome::MonitorWorkArea {
            monitor_x_phys: m_pos.x,
            monitor_y_phys: m_pos.y,
            monitor_w_phys: m_size.width as i32,
            monitor_h_phys: m_size.height as i32,
            work_x: m_pos.x as f64 / scale,
            work_y: m_pos.y as f64 / scale,
            work_w: m_size.width as f64 / scale,
            work_h: m_size.height as f64 / scale,
            full_x: m_pos.x as f64 / scale,
            full_y: m_pos.y as f64 / scale,
            full_w: m_size.width as f64 / scale,
            full_h: m_size.height as f64 / scale,
            scale,
        })
    });

    if let Some(wa) = area {
        let mx = wa.work_x;
        let my = wa.work_y;
        let sw = wa.work_w;
        let sh = wa.work_h;
        let frac = if dock_fraction.is_finite() {
            dock_fraction.clamp(0.08, 0.92)
        } else {
            0.62
        };
        let (x, y) = match mode {
            CompanionMode::Panel => {
                let edge_x = if dock_is_right {
                    mx + (sw - w - 12.0).max(0.0)
                } else {
                    mx + 12.0
                };
                let max_y = (my + sh - h - 12.0).max(my + 12.0);
                let panel_y = (my + ((sh - h).max(0.0) * frac)).clamp(my + 12.0, max_y);
                (edge_x, panel_y)
            }
            CompanionMode::Detect => (
                mx + (sw - w - 12.0).max(0.0),
                my + (sh - h - 16.0).max(16.0),
            ),
            CompanionMode::Dock | CompanionMode::DockOpen | CompanionMode::Closed => {
                let edge_x = if dock_is_right {
                    mx + (sw - w - 8.0).max(0.0)
                } else {
                    mx + 8.0
                };
                let dock_y = my + ((sh - h).max(0.0) * frac);
                (edge_x, dock_y)
            }
        };
        window.set_outer_position(LogicalPosition::new(x, y));
    }
    sync_companion_chrome(window, webview, mode, is_windows_dark_mode());
}

fn refresh_available_mics() -> Vec<(String, String)> {
    enumerate_capture_devices()
        .into_iter()
        .filter(|d| d.is_available)
        .map(|d| (d.id, d.name))
        .collect()
}

fn build_tray_context(state: &AppState, mics: &[(String, String)]) -> TrayMenuContext {
    let is_dictating = state
        .dictation
        .try_lock()
        .map(|d| d.is_recording)
        .unwrap_or(false);
    let (is_meeting_recording, meeting_paused, meeting_title) = state
        .meeting
        .try_lock()
        .map(|m| {
            (
                m.phase
                    .is_some_and(|p| matches!(p, MeetingPhase::Starting | MeetingPhase::Recording)),
                m.paused,
                m.title.clone(),
            )
        })
        .unwrap_or((false, false, None));
    let has_last_transcript = state.has_any_dictation.load(Ordering::Relaxed);
    let s = state.settings.snapshot();
    let has_custom_indicator_position = s.has_custom_indicator_position();
    TrayMenuContext {
        is_dictating,
        is_meeting_recording,
        meeting_paused,
        meeting_title,
        has_last_transcript,
        mic_selection: s.microphone_selection,
        mics: mics.to_vec(),
        indicator_style: s.labs_all_indicators_enabled.then_some(s.dictation_indicator_style),
        has_custom_indicator_position,
        transcription_language: s.transcription_language,
        primed_languages: s.primed_languages,
    }
}

pub fn run_gui_app(state: Arc<AppState>, quit_flag: Option<Arc<std::sync::atomic::AtomicBool>>) -> anyhow::Result<()> {
    let event_loop: EventLoop<GuiEvent> = EventLoopBuilder::<GuiEvent>::with_user_event().build();
    let proxy = event_loop.create_proxy();

    let sink_proxy = proxy.clone();
    state.set_host_sink(Some(Arc::new(move |ev| {
        let _ = sink_proxy.send_event(GuiEvent::Host(ev));
    })));

    let webview_dir = state.paths.data_root.join("webview2");
    std::fs::create_dir_all(&webview_dir)?;
    let mut web_ctx = WebContext::new(Some(webview_dir));

    let mut cached_mics = refresh_available_mics();
    let mut tray = match TrayController::new() {
        Ok(mut t) => {
            t.sync_context(build_tray_context(&state, &cached_mics));
            Some(t)
        }
        Err(err) => {
            warn!(error = %err, "Failed to initialize system tray icon; continuing with visible window");
            None
        }
    };

    let s = state.settings.snapshot();
    let mut windows_map: HashMap<Surface, SurfaceWindow> = HashMap::new();
    let mut id_to_surface: HashMap<WindowId, Surface> = HashMap::new();

    if !s.onboarding_completed {
        match create_webview_for_surface(
            &event_loop,
            &mut web_ctx,
            Arc::clone(&state),
            proxy.clone(),
            Surface::Onboarding,
            "/?view=onboarding",
            false,
        ) {
            Ok(sw) => {
                id_to_surface.insert(sw.window.id(), Surface::Onboarding);
                windows_map.insert(Surface::Onboarding, sw);
            }
            Err(e) => warn!(error = %e, "Failed opening onboarding window"),
        }
    } else {
        match create_webview_for_surface(
            &event_loop,
            &mut web_ctx,
            Arc::clone(&state),
            proxy.clone(),
            Surface::Main,
            "/",
            false,
        ) {
            Ok(sw) => {
                id_to_surface.insert(sw.window.id(), Surface::Main);
                windows_map.insert(Surface::Main, sw);
            }
            Err(e) => warn!(error = %e, "Failed opening main window"),
        }
    }

    let mut indicator = create_indicator_window(
        &event_loop,
        &mut web_ctx,
        Arc::clone(&state),
        proxy.clone(),
        false,
    )
    .ok();

    state.start_background_monitors();
    state.begin_gui_analytics_session();

    // Fresh onboarding: start the speech model download now so it is ready
    // by the practice step, and re-arm the practice gate when resuming there.
    if !s.onboarding_completed {
        state.prefetch_onboarding_model_if_needed();
        let resume = s.onboarding_resume_step.trim();
        if !resume.is_empty() {
            state.onboarding_enter_step(resume);
        }
    } else {
        state.preload_active_model_on_launch();
    }

    // Background ticker polling tray actions and overlay hover hit-testing cleanly.
    // Adapts between 25 ms when an overlay or active capture is live and 100 ms when idle.
    let fast_tick = Arc::new(AtomicBool::new(false));
    let tick_proxy = proxy.clone();
    let tick_fast = Arc::clone(&fast_tick);
    std::thread::Builder::new()
        .name("resonant-ui-tick".to_string())
        .spawn(move || loop {
            let sleep_ms = if tick_fast.load(Ordering::Relaxed) {
                25
            } else {
                100
            };
            std::thread::sleep(Duration::from_millis(sleep_ms));
            if tick_proxy.send_event(GuiEvent::Tick).is_err() {
                break;
            }
        })
        .ok();

    info!("Resonant Windows GUI event loop started");
    let mut last_tray_poll = Instant::now();
    let mut last_tray_sync = Instant::now();
    let mut last_mic_scan = Instant::now();
    let mut analytics_session_finished = false;

    event_loop.run(move |event, elwt, control_flow| {
        *control_flow = ControlFlow::Wait;

        if matches!(event, Event::LoopDestroyed) {
            state.prepare_for_shutdown();
            if !analytics_session_finished {
                analytics_session_finished = true;
                state.finish_gui_analytics_session();
            }
            *control_flow = ControlFlow::Exit;
            return;
        }

        if let Some(ref qf) = quit_flag {
            if qf.load(std::sync::atomic::Ordering::SeqCst) {
                state.prepare_for_shutdown();
                *control_flow = ControlFlow::Exit;
                return;
            }
        }

        match event {
            Event::WindowEvent { window_id, event, .. } => {
                if let Some(&surface) = id_to_surface.get(&window_id) {
                    match event {
                        WindowEvent::CloseRequested => {
                            if surface == Surface::Main && tray.is_some() {
                                if let Some(sw) = windows_map.get(&Surface::Main) {
                                    sw.window.set_visible(false);
                                }
                            } else {
                                close_surface_and_invalidate(
                                    &state,
                                    &mut windows_map,
                                    &mut id_to_surface,
                                    surface,
                                );
                                if surface == Surface::Main && tray.is_none() {
                                    state.prepare_for_shutdown();
                                    *control_flow = ControlFlow::Exit;
                                }
                            }
                        }
                        WindowEvent::Moved(pos) => {
                            if surface == Surface::Companion {
                                if let Some(sw) = windows_map.get(&Surface::Companion) {
                                    let is_dock = state
                                        .companion
                                        .lock()
                                        .map(|c| matches!(c.mode, CompanionMode::Dock))
                                        .unwrap_or(false);
                                    if is_dock {
                                        if let Some(wa) = monitor_work_area_for_hwnd(sw.window.hwnd()) {
                                            let (_, h_u) = CompanionMode::Dock.size_dip();
                                            let frac = (pos.y as f64 / wa.scale - wa.work_y)
                                                / (wa.work_h - h_u as f64).max(1.0);
                                            if let Ok(mut c) = state.companion.lock() {
                                                c.set_dock_fraction(frac);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        WindowEvent::Resized(_) => {
                            if let Some(sw) = windows_map.get(&surface) {
                                if surface != Surface::Companion {
                                    subclass_webview_children_for_nchittest(sw.window.hwnd());
                                }
                                if surface == Surface::Main {
                                    let max_now = sw.window.is_maximized();
                                    let _ = sw.webview.evaluate_script(&format!(
                                        "document.documentElement && document.documentElement.classList.toggle('win-maximized', {max_now});"
                                    ));
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }

            Event::UserEvent(GuiEvent::Tick) => {
                let ind_visible = indicator.as_ref().is_some_and(|ind| ind.visible);
                let active_capture = state
                    .dictation
                    .try_lock()
                    .map(|d| d.is_recording)
                    .unwrap_or(false)
                    || state
                        .meeting
                        .try_lock()
                        .map(|m| m.is_active_or_starting())
                        .unwrap_or(false);
                fast_tick.store(ind_visible || active_capture, Ordering::Relaxed);
                if let Some(ref mut ind) = indicator {
                    if ind.visible || !ind.click_through {
                        update_indicator_hit_test(ind);
                    }
                }
                if let Some(ref mut tr) = tray {
                    if last_tray_poll.elapsed() >= Duration::from_millis(50) {
                        last_tray_poll = Instant::now();
                        for act in tr.poll_actions() {
                            match act {
                                TrayAction::OpenMain => {
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain { route: None }));
                                }
                                TrayAction::ToggleDictation => {
                                    let st = Arc::clone(&state);
                                    let is_rec = st.dictation.lock().map(|d| d.is_recording).unwrap_or(false);
                                    if is_rec {
                                        state.tokio_rt.spawn_blocking(move || {
                                            let _ = st.stop_dictation();
                                        });
                                    } else {
                                        state.tokio_rt.spawn_blocking(move || {
                                            if let Err(err) = st.clone().start_dictation("dictation") {
                                                st.show_dictation_error(err.to_string());
                                            }
                                        });
                                    }
                                }
                                TrayAction::StartMemo => {
                                    let st = Arc::clone(&state);
                                    state.tokio_rt.spawn_blocking(move || {
                                        if let Err(err) = st.clone().start_dictation("memo") {
                                            st.show_dictation_error(err.to_string());
                                        }
                                    });
                                }
                                TrayAction::PasteLastTranscript => {
                                    let st = Arc::clone(&state);
                                    state.tokio_rt.spawn_blocking(move || {
                                        let _ = st.paste_last_transcript();
                                    });
                                }
                                TrayAction::ToggleMeeting => {
                                    let st = Arc::clone(&state);
                                    let active = st
                                        .meeting
                                        .lock()
                                        .map(|m| m.is_active_or_starting())
                                        .unwrap_or(false);
                                    if active {
                                        state.tokio_rt.spawn_blocking(move || {
                                            let _ = st.stop_meeting();
                                        });
                                    } else {
                                        state.tokio_rt.spawn_blocking(move || {
                                            let _ = st.start_meeting(None, false, false);
                                        });
                                    }
                                }
                                TrayAction::ToggleMeetingPause => {
                                    state.toggle_meeting_pause();
                                }
                                TrayAction::BookmarkMeeting => {
                                    if let Ok(mut m) = state.meeting.lock() {
                                        m.add_bookmark(None);
                                    }
                                    state.autosave_active_meeting();
                                    state.push("meeting.changed", Value::Null);
                                }
                                TrayAction::OpenCompanion => {
                                    if let Ok(mut c) = state.companion.lock() {
                                        c.set_mode("panel");
                                    }
                                    state.emit_host(HostEvent::SetCompanionMode("panel".to_string()));
                                    state.push_to(
                                        Surface::Companion,
                                        "companion.mode",
                                        json!({ "mode": "panel" }),
                                    );
                                }
                                TrayAction::SelectMicrophone(uid) => {
                                    let st = Arc::clone(&state);
                                    state.tokio_rt.spawn_blocking(move || {
                                        let _ = st.select_microphone_from_indicator(&uid);
                                    });
                                }
                                TrayAction::SelectIndicatorStyle(style) => {
                                    let _ = state.settings.update(|s| {
                                        s.dictation_indicator_style = style.clone();
                                        s.dictation_at_bottom = style == "bottomPill";
                                    });
                                    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                        state.push("settings.changed", dto);
                                    }
                                    state.refresh_active_indicator();
                                    state.emit_host(HostEvent::RefreshTrayMenu);
                                }
                                TrayAction::ResetIndicatorPosition => {
                                    let _ = state.reset_indicator_position();
                                }
                                TrayAction::SelectLanguage(code) => {
                                    let trimmed = code.trim().to_ascii_lowercase();
                                    let resolved = if trimmed.is_empty() {
                                        "auto".to_string()
                                    } else {
                                        trimmed
                                    };
                                    let _ = state.settings.update(|s| {
                                        s.transcription_language = resolved;
                                    });
                                    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                        state.push("settings.changed", dto);
                                    }
                                    state.refresh_active_indicator();
                                    state.emit_host(HostEvent::RefreshTrayMenu);
                                }
                                TrayAction::OpenSettings => {
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                                        route: Some(json!({ "screen": "settings", "section": "general" })),
                                    }));
                                }
                                TrayAction::CheckForUpdates => {
                                    let _ = open_url("https://www.onresonant.com/download?platform=windows&auto=0");
                                }
                                TrayAction::Quit => {
                                    state.prepare_for_shutdown();
                                    *control_flow = ControlFlow::Exit;
                                }
                            }
                        }
                    }
                    if last_mic_scan.elapsed() >= Duration::from_secs(15) {
                        last_mic_scan = Instant::now();
                        cached_mics = refresh_available_mics();
                    }
                    if last_tray_sync.elapsed() >= Duration::from_secs(1) {
                        last_tray_sync = Instant::now();
                        tr.sync_context(build_tray_context(&state, &cached_mics));
                    }
                }
            }

            Event::UserEvent(GuiEvent::IndicatorRegions(regions)) => {
                if let Some(ref mut ind) = indicator {
                    ind.interactive_regions = regions;
                    update_indicator_hit_test(ind);
                }
            }

            Event::UserEvent(GuiEvent::Custom(cmd)) => {
                if let Some(rest) = cmd.strip_prefix("reply:") {
                    // Format: reply:<SurfaceDebug>:<instance_id>:<id>:<ok>:<json>
                    let mut parts = rest.splitn(5, ':');
                    if let (Some(surf_s), Some(inst_s), Some(id_s), Some(ok_s), Some(payload)) =
                        (parts.next(), parts.next(), parts.next(), parts.next(), parts.next())
                    {
                        if let (Some(surface), Ok(inst_id), Ok(id)) = (
                            parse_surface_dbg(surf_s),
                            inst_s.parse::<u64>(),
                            id_s.parse::<u64>(),
                        ) {
                            if let Some(sw) = windows_map.get(&surface) {
                                if sw.instance_id == inst_id {
                                    eval_reply(&sw.webview, id, ok_s == "1", payload);
                                }
                            }
                        }
                    }
                } else if let Some(rest) = cmd.strip_prefix("chrome:") {
                    let mut parts = rest.splitn(2, ':');
                    if let (Some(surf_s), Some(action)) = (parts.next(), parts.next()) {
                        if let Some(surface) = parse_surface_dbg(surf_s) {
                            if let Some(sw) = windows_map.get(&surface) {
                                match action {
                                    "minimize" => sw.window.set_minimized(true),
                                    "maximize" => {
                                        if surface == Surface::Main {
                                            sw.window.set_maximized(!sw.window.is_maximized());
                                        }
                                    }
                                    "close" => {
                                        if surface == Surface::Main && tray.is_some() {
                                            sw.window.set_visible(false);
                                        } else {
                                            close_surface_and_invalidate(
                                                &state,
                                                &mut windows_map,
                                                &mut id_to_surface,
                                                surface,
                                            );
                                            if surface == Surface::Main && tray.is_none() {
                                                state.prepare_for_shutdown();
                                                *control_flow = ControlFlow::Exit;
                                            }
                                        }
                                    }
                                    "drag" => {
                                        let _ = sw.window.drag_window();
                                    }
                                    "sysmenu" => {
                                        show_window_system_menu(sw.window.hwnd());
                                    }
                                    _ => {}
                                }
                            }
                        }
                    }
                } else if let Some(rest) = cmd.strip_prefix("maxrect:") {
                    let mut parts = rest.splitn(5, ':');
                    if let (Some(surf_s), Some(xs), Some(ys), Some(ws), Some(hs)) =
                        (parts.next(), parts.next(), parts.next(), parts.next(), parts.next())
                    {
                        if let (Some(surface), Ok(x), Ok(y), Ok(w), Ok(h)) = (
                            parse_surface_dbg(surf_s),
                            xs.parse::<f64>(),
                            ys.parse::<f64>(),
                            ws.parse::<f64>(),
                            hs.parse::<f64>(),
                        ) {
                            if let Some(sw) = windows_map.get(&surface) {
                                update_maximize_button_rect(sw.window.hwnd(), x, y, w, h);
                            }
                        }
                    }
                } else if let Some(rest) = cmd.strip_prefix("maxhover:") {
                    let mut parts = rest.splitn(2, ':');
                    if let (Some(surf_s), Some(hs)) = (parts.next(), parts.next()) {
                        if let Some(surface) = parse_surface_dbg(surf_s) {
                            if let Some(sw) = windows_map.get(&surface) {
                                let hovered = hs == "1";
                                let _ = sw.webview.evaluate_script(&format!(
                                    "document.documentElement && document.documentElement.toggleAttribute('data-win-max-hover', {hovered});"
                                ));
                            }
                        }
                    }
                }
            }

            Event::UserEvent(GuiEvent::Host(host_ev)) => match host_ev {
                HostEvent::Push {
                    target,
                    generation,
                    name,
                    payload,
                } => {
                    if let Some(generation_val) = generation {
                        if generation_val != state.current_generation() {
                            return;
                        }
                    }
                    match target {
                        SurfaceTarget::All => {
                            for sw in windows_map.values() {
                                eval_push(&sw.webview, &name, &payload);
                            }
                        }
                        SurfaceTarget::One(s) => {
                            if let Some(sw) = windows_map.get(&s) {
                                eval_push(&sw.webview, &name, &payload);
                            }
                        }
                    }
                }
                HostEvent::SyncGeneration(new_gen) => {
                    for sw in windows_map.values_mut() {
                        sw.generation = new_gen;
                        let _ = sw.webview.evaluate_script(&format!(
                            "window.__resonantSyncGeneration && window.__resonantSyncGeneration({new_gen});"
                        ));
                    }
                }
                HostEvent::TrayState(st) => {
                    if let Some(ref tr) = tray {
                        tr.set_state(st);
                    }
                }
                HostEvent::RefreshTrayMenu => {
                    if let Some(ref mut tr) = tray {
                        cached_mics = refresh_available_mics();
                        last_mic_scan = Instant::now();
                        last_tray_sync = Instant::now();
                        tr.sync_context(build_tray_context(&state, &cached_mics));
                    }
                }
                HostEvent::RefreshIndicator => {
                    state.refresh_active_indicator();
                    let pinned_display_id = state.settings.snapshot().pinned_display_id;
                    if let Some(sw) = windows_map.get(&Surface::Companion) {
                        if sw.window.is_visible() {
                            let (mode, dock_fraction, dock_is_right) = state
                                .companion
                                .lock()
                                .map(|c| (c.mode, c.dock_fraction, c.dock_is_right))
                                .unwrap_or((CompanionMode::Dock, 0.62, true));
                            if mode != CompanionMode::Closed {
                                position_companion_window_at(
                                    &sw.window,
                                    &sw.webview,
                                    mode,
                                    dock_fraction,
                                    dock_is_right,
                                    pinned_display_id,
                                );
                            }
                        }
                    }
                }
                HostEvent::SetSkipTaskbar(skip) => {
                    if let Some(sw) = windows_map.get(&Surface::Main) {
                        let _ = sw.window.set_skip_taskbar(skip);
                    }
                }
                HostEvent::SystemThemeChanged(dark) => {
                    for (&surf, sw) in &windows_map {
                        if surf == Surface::Companion {
                            let mode = state
                                .companion
                                .lock()
                                .map(|c| c.mode)
                                .unwrap_or(CompanionMode::Dock);
                            sync_companion_chrome(&sw.window, &sw.webview, mode, dark);
                        } else {
                            let backdrop = if supports_system_backdrop() {
                                WindowBackdropStyle::Mica
                            } else {
                                WindowBackdropStyle::None
                            };
                            apply_window_chrome(sw.window.hwnd(), dark, WindowCornerStyle::Round, backdrop);
                        }
                    }
                }
                HostEvent::IndicatorModels(models) => {
                    if let Some(ref ind) = indicator {
                        let list = serde_json::to_string(&models).unwrap_or_else(|_| "[]".to_string());
                        let _ = ind.webview.evaluate_script(&format!(
                            "window.__resonantIndicatorModels && window.__resonantIndicatorModels({list});"
                        ));
                    }
                }
                HostEvent::CloseIndicatorMenu => {
                    if let Some(ref ind) = indicator {
                        let _ = ind.webview.evaluate_script(
                            "window.__resonantIndicatorCloseMenu && window.__resonantIndicatorCloseMenu();",
                        );
                    }
                }
                HostEvent::IndicatorUpdate(mut vis) => {
                    if let Some(ref mut ind) = indicator {
                        let snap = state.settings.snapshot();
                        let notch_hidden = snap.notch_hidden;
                        let overlay_ready = state.is_overlay_ready();
                        let should_show =
                            crate::app_state::indicator_policy::should_show_indicator_with_options(
                                &vis.kind,
                                &vis.state,
                                &vis.style,
                                notch_hidden,
                                vis.notch_idle_visible.unwrap_or(false),
                                overlay_ready,
                                vis.model_transfer.is_some(),
                                snap.glass_circle_enabled,
                                snap.glass_circle_hide_when_idle,
                            );
                        if should_show {
                            let pinned_display_id = state.settings.snapshot().pinned_display_id;
                            position_indicator_window(
                                &ind.window,
                                &ind.webview,
                                &mut vis,
                                pinned_display_id,
                            );
                            if !ind.visible {
                                ind.window.set_visible(true);
                                set_topmost_noactivate(ind.window.hwnd());
                                ind.visible = true;
                            }
                        } else if ind.visible {
                            ind.window.set_visible(false);
                            ind.visible = false;
                            ind.interactive_regions.clear();
                        }
                        update_indicator_hit_test(ind);
                        ind.last_style = vis.style.clone();
                        let val_js = if should_show {
                            serde_json::to_string(&vis).unwrap_or_else(|_| "{}".to_string())
                        } else {
                            r#"{"kind":"hidden"}"#.to_string()
                        };
                        let _ = ind.webview.evaluate_script(&format!(
                            "window.__resonantIndicatorUpdate && window.__resonantIndicatorUpdate({val_js});"
                        ));
                    }
                }
                HostEvent::ShowMain { route } => {
                    if let Some(sw) = windows_map.get(&Surface::Main) {
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                        if let Some(r) = route {
                            eval_push(&sw.webview, "nav.open", &r);
                        }
                    } else {
                        if let Some(r) = route {
                            if let Ok(mut g) = state.pending_main_route.lock() {
                                *g = Some(r);
                            }
                        }
                        if let Ok(sw) = create_webview_for_surface(
                            elwt,
                            &mut web_ctx,
                            Arc::clone(&state),
                            proxy.clone(),
                            Surface::Main,
                            "/",
                            false,
                        ) {
                            restore_or_focus_hwnd(sw.window.hwnd());
                            id_to_surface.insert(sw.window.id(), Surface::Main);
                            windows_map.insert(Surface::Main, sw);
                        }
                    }
                }
                HostEvent::ShowMainBackground { route } => {
                    if let Some(sw) = windows_map.get(&Surface::Main) {
                        if !sw.window.is_visible() {
                            show_hwnd_noactivate(sw.window.hwnd());
                        }
                        if let Some(r) = route {
                            eval_push(&sw.webview, "nav.open", &r);
                        }
                    } else {
                        if let Some(r) = route {
                            if let Ok(mut g) = state.pending_main_route.lock() {
                                *g = Some(r);
                            }
                        }
                        if let Ok(sw) = create_webview_for_surface(
                            elwt,
                            &mut web_ctx,
                            Arc::clone(&state),
                            proxy.clone(),
                            Surface::Main,
                            "/",
                            false,
                        ) {
                            show_hwnd_noactivate(sw.window.hwnd());
                            id_to_surface.insert(sw.window.id(), Surface::Main);
                            windows_map.insert(Surface::Main, sw);
                        }
                    }
                }
                HostEvent::OpenSettingsAudio => {
                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                        route: Some(json!({ "screen": "settings", "section": "dictation" })),
                    }));
                }
                HostEvent::ShowAuth => {
                    if let Some(sw) = windows_map.get(&Surface::Auth) {
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                    } else if let Ok(sw) = create_webview_for_surface(
                        elwt,
                        &mut web_ctx,
                        Arc::clone(&state),
                        proxy.clone(),
                        Surface::Auth,
                        "/?view=auth",
                        false,
                    ) {
                        restore_or_focus_hwnd(sw.window.hwnd());
                        id_to_surface.insert(sw.window.id(), Surface::Auth);
                        windows_map.insert(Surface::Auth, sw);
                    }
                }
                HostEvent::ShowOnboarding => {
                    if let Some(sw) = windows_map.get(&Surface::Onboarding) {
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                    } else if let Ok(sw) = create_webview_for_surface(
                        elwt,
                        &mut web_ctx,
                        Arc::clone(&state),
                        proxy.clone(),
                        Surface::Onboarding,
                        "/?view=onboarding",
                        false,
                    ) {
                        restore_or_focus_hwnd(sw.window.hwnd());
                        id_to_surface.insert(sw.window.id(), Surface::Onboarding);
                        windows_map.insert(Surface::Onboarding, sw);
                    }
                }
                HostEvent::CloseWindow(surf) => {
                    close_surface_and_invalidate(
                        &state,
                        &mut windows_map,
                        &mut id_to_surface,
                        surf,
                    );
                }
                HostEvent::CloseWindowIfGeneration { surface, generation } => {
                    let should_close = windows_map
                        .get(&surface)
                        .is_some_and(|sw| sw.generation == generation);
                    if should_close {
                        close_surface_and_invalidate(
                            &state,
                            &mut windows_map,
                            &mut id_to_surface,
                            surface,
                        );
                    }
                }
                HostEvent::DragWindow(surf) => {
                    if let Some(sw) = windows_map.get(&surf) {
                        let _ = sw.window.drag_window();
                    }
                }
                HostEvent::ZoomWindow(surf) => {
                    if surf == Surface::Main {
                        if let Some(sw) = windows_map.get(&surf) {
                            sw.window.set_maximized(!sw.window.is_maximized());
                        }
                    }
                }
                HostEvent::SetCompanionMode(mode_str) => {
                    let mode = CompanionMode::from_wire(&mode_str).unwrap_or(CompanionMode::Closed);
                    if mode == CompanionMode::Closed {
                        if let Some(sw) = windows_map.get(&Surface::Companion) {
                            sw.window.set_visible(false);
                        }
                    } else {
                        if !windows_map.contains_key(&Surface::Companion) {
                            if let Ok(sw) = create_webview_for_surface(
                                elwt,
                                &mut web_ctx,
                                Arc::clone(&state),
                                proxy.clone(),
                                Surface::Companion,
                                "/?view=companion",
                                true,
                            ) {
                                id_to_surface.insert(sw.window.id(), Surface::Companion);
                                windows_map.insert(Surface::Companion, sw);
                            }
                        }
                        let (dock_fraction, dock_is_right) = state
                            .companion
                            .lock()
                            .map(|c| (c.dock_fraction, c.dock_is_right))
                            .unwrap_or((0.62, true));
                        let pinned_display_id = state.settings.snapshot().pinned_display_id;
                        if let Some(sw) = windows_map.get(&Surface::Companion) {
                            position_companion_window_at(
                                &sw.window,
                                &sw.webview,
                                mode,
                                dock_fraction,
                                dock_is_right,
                                pinned_display_id,
                            );
                            sw.window.set_visible(true);
                            set_topmost_noactivate(sw.window.hwnd());
                        }
                    }
                }
                HostEvent::Quit => {
                    state.prepare_for_shutdown();
                    *control_flow = ControlFlow::Exit;
                }
            },

            _ => {}
        }
    });
}

fn update_indicator_hit_test(ind: &mut IndicatorWindow) {
    let desired_ct = if !ind.visible || ind.interactive_regions.is_empty() {
        true
    } else {
        let mut pt = windows::Win32::Foundation::POINT { x: 0, y: 0 };
        let got =
            unsafe { windows::Win32::UI::WindowsAndMessaging::GetCursorPos(&mut pt) }.is_ok();
        if !got {
            true
        } else {
            let hwnd =
                windows::Win32::Foundation::HWND(ind.window.hwnd() as *mut std::ffi::c_void);
            if !unsafe { windows::Win32::Graphics::Gdi::ScreenToClient(hwnd, &mut pt) }.as_bool() {
                true
            } else {
                let scale = ind.window.scale_factor().max(1.0);
                let lx = pt.x as f64 / scale;
                let ly = pt.y as f64 / scale;
                !point_in_regions(&ind.interactive_regions, lx, ly)
            }
        }
    };
    if desired_ct != ind.click_through {
        apply_indicator_click_through(&ind.window, desired_ct);
        ind.click_through = desired_ct;
    }
}

fn close_surface_and_invalidate(
    state: &AppState,
    windows_map: &mut HashMap<Surface, SurfaceWindow>,
    id_to_surface: &mut HashMap<WindowId, Surface>,
    surface: Surface,
) {
    if let Some(removed) = windows_map.remove(&surface) {
        id_to_surface.remove(&removed.window.id());
    }
    if surface == Surface::Auth {
        state.cancel_pending_auth();
    }
    let next_gen = state.bump_generation();
    for sw in windows_map.values_mut() {
        sw.generation = next_gen;
        let _ = sw.webview.evaluate_script(&format!(
            "window.__resonantSyncGeneration && window.__resonantSyncGeneration({next_gen});"
        ));
    }
}

fn parse_surface_dbg(s: &str) -> Option<Surface> {
    match s {
        "Main" => Some(Surface::Main),
        "Companion" => Some(Surface::Companion),
        "Auth" => Some(Surface::Auth),
        "Onboarding" => Some(Surface::Onboarding),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hit_testing_matches_only_interactive_rectangles() {
        let regions = vec![
            HitRect {
                x: 20.0,
                y: 80.0,
                width: 48.0,
                height: 28.0,
            },
            HitRect {
                x: 380.0,
                y: 80.0,
                width: 48.0,
                height: 28.0,
            },
        ];
        assert!(!point_in_regions(&[], 30.0, 90.0));
        assert!(point_in_regions(&regions, 30.0, 90.0));
        assert!(point_in_regions(&regions, 400.0, 95.0));
        // Transparent margin between controls must pass clicks through.
        assert!(!point_in_regions(&regions, 200.0, 90.0));
        assert!(!point_in_regions(&regions, 10.0, 10.0));
    }

    #[test]
    fn indicator_geometry_positions_all_styles_within_monitor() {
        let mut vis = IndicatorVisualState::default();
        vis.kind = "dictation".into();
        for style in [
            "bottomPill",
            "notch",
            "bezelSlit",
            "menuBarGlyph",
            "leftMarginSliver",
            "cornerChamfer",
            "caretDot",
            "windowCornerPip",
            "glassOrb",
        ] {
            vis.style = style.into();
            let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
            assert!(w > 0.0 && h > 0.0, "style={style}");
            assert!(x >= 0.0 && x + w <= 1920.0 + 0.01, "x out of bounds for {style}");
            assert!(y >= 0.0 && y + h <= 1080.0 + 0.01, "y out of bounds for {style}");
        }

        vis.kind = "meeting".into();
        vis.style = "screenEdge".into();
        let (w, h, x, y) = compute_indicator_geometry(&vis, 100.0, 50.0, 1920.0, 1080.0);
        assert_eq!((w, h, x), (120.0, 260.0, 1900.0));
        assert!(y >= 50.0 && y + h <= 1130.0);

        vis.kind = "wordLearn".into();
        let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
        assert!(w >= 320.0 && h == 220.0 && x > 0.0 && y + h < 1080.0);

        vis.kind = "dictation".into();
        vis.state = "idle".into();
        vis.model_transfer = Some(crate::app_state::IndicatorModelTransferState {
            model_name: "Parakeet Ultra".into(),
            status_text: "Downloading Parakeet Ultra…".into(),
            detail_text: Some("Connecting…".into()),
            progress: Some(0.35),
            is_loading: false,
        });
        for style in ["bottomPill", "notch", "glassOrb", "bezelSlit", "menuBarGlyph", "leftMarginSliver", "cornerChamfer"] {
            vis.style = style.into();
            let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
            assert!(w >= 320.0 && h >= 136.0, "insufficient transfer geometry for {style}: {w}x{h}");
            assert!(x >= 0.0 && x + w <= 1920.0 + 0.01, "x out of bounds for {style}");
            assert!(y >= 0.0 && y + h <= 1080.0 + 0.01, "y out of bounds for {style}");
        }

        vis.kind = "notice".into();
        let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
        assert!(w >= 360.0 && h == 220.0 && x > 0.0 && y + h < 1080.0);

        vis.kind = "dictation".into();
        vis.state = "recording".into();
        vis.model_transfer = None;
        vis.runaway_warning_hint = Some("No voice detected — cancelling in 12s".into());
        for style in ["bottomPill", "notch", "glassOrb", "bezelSlit", "menuBarGlyph", "leftMarginSliver", "cornerChamfer"] {
            vis.style = style.into();
            let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
            assert!(w >= 360.0 && h >= 136.0, "insufficient runaway warning geometry for {style}: {w}x{h}");
            assert!(x >= 0.0 && x + w <= 1920.0 + 0.01, "x out of bounds for {style}");
            assert!(y >= 0.0 && y + h <= 1080.0 + 0.01, "y out of bounds for {style}");
        }
    }

    #[test]
    fn indicator_coords_normalize_for_dpi_and_multi_monitor() {
        let mut vis = IndicatorVisualState {
            caret: Some(crate::win32::context::IndicatorPoint { x: 2520, y: 450 }),
            window_rect: Some(crate::win32::context::IndicatorRect {
                x: 2070,
                y: 150,
                width: 900,
                height: 600,
            }),
            ..Default::default()
        };
        normalize_indicator_coords_for_monitor(&mut vis, 1920, 0, 1.5);
        assert_eq!(
            vis.caret,
            Some(crate::win32::context::IndicatorPoint { x: 400, y: 300 })
        );
        assert_eq!(
            vis.window_rect,
            Some(crate::win32::context::IndicatorRect {
                x: 100,
                y: 100,
                width: 600,
                height: 400,
            })
        );
    }

    #[test]
    fn indicator_geometry_handles_draggable_pill_and_glass_circle_bounds() {
        let mut pill = IndicatorVisualState::default();
        pill.kind = "dictation".into();
        pill.style = "bottomPill".into();
        pill.bottom_pill_position_x = Some(0.0);
        pill.bottom_pill_position_y = Some(0.0);
        let (pw, ph, px, py) = compute_indicator_geometry(&pill, 0.0, 0.0, 1920.0, 1080.0);
        assert!(px >= 0.0 && px + pw <= 1920.0 + 0.01);
        assert!(py >= 0.0 && py + ph <= 1080.0 + 0.01);
        assert!(py < 100.0);

        let mut circle = IndicatorVisualState::default();
        circle.kind = "dictation".into();
        circle.style = "bottomPill".into();
        circle.glass_circle_enabled = Some(true);
        let (cw, ch, cx, cy) = compute_indicator_geometry(&circle, 0.0, 0.0, 1920.0, 1080.0);
        assert_eq!((cw, ch), (340.0, 240.0));
        assert!((cx - (1920.0 - 340.0) * 0.5).abs() < 0.01);
        assert!((cy - 8.0).abs() < 0.01);

        circle.glass_circle_position_x = Some(0.95);
        circle.glass_circle_position_y = Some(0.95);
        let (cw2, ch2, cx2, cy2) = compute_indicator_geometry(&circle, 100.0, 50.0, 1920.0, 1080.0);
        assert!(cx2 >= 100.0 && cx2 + cw2 <= 2020.0 + 0.01);
        assert!(cy2 >= 50.0 && cy2 + ch2 <= 1130.0 + 0.01);
    }
}
