use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tao::dpi::{LogicalSize, PhysicalPosition, PhysicalSize};
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoop, EventLoopBuilder, EventLoopProxy};
use tao::platform::windows::{WindowBuilderExtWindows, WindowExtWindows};
use tao::window::{Icon, Window, WindowBuilder, WindowId};
use tracing::{info, warn};
use wry::http::Response;
use wry::{WebContext, WebView, WebViewBuilder, WebViewBuilderExtWindows};

use crate::app_state::{AppState, HostEvent, IndicatorVisualState, Surface, SurfaceTarget};
use crate::audio::enumerate_capture_devices;
use crate::meetings::CompanionMode;
use crate::ui::bridge::{extract_params, is_allowed_origin};
use crate::ui::tray::{TrayAction, TrayController, TrayMenuContext};
use crate::win32::shell::{open_url, send_windows_toast};
use crate::win32::window_chrome::{
    active_display_id, apply_window_chrome, clamped_drag_origin_phys, current_foreground_hwnd,
    cursor_position_phys, display_id_for_hwnd, enumerate_displays, enumerate_monitor_drag_bounds,
    install_frameless_window_chrome, install_session_power_listener,
    is_exclusive_fullscreen_game_active, is_windows_11, is_windows_dark_mode,
    monitor_work_area_for_display_or_active_context, monitor_work_area_for_hwnd,
    repin_decision_on_drag_drop, resolve_drop_monitor_phys, restore_or_focus_hwnd,
    set_exclude_from_capture, set_session_end_handler, set_topmost_noactivate,
    set_window_click_through, should_reassert_overlay_topmost, show_hwnd_noactivate,
    show_window_system_menu, subclass_webview_children_for_nchittest, supports_system_backdrop,
    theme_background_rgba, update_maximize_button_rect, ForegroundWinEventGuard,
    MonitorDragBounds, TopmostReassertTracker, WindowBackdropStyle, WindowCornerStyle,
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
    ForegroundWindowChanged(isize),
    IndicatorRegions(Vec<HitRect>),
    IndicatorDragStart { target: String },
    IndicatorDragMove,
    IndicatorDragEnd,
    IndicatorDragCancel,
    #[allow(dead_code)]
    Custom(String),
}

#[derive(Debug, Clone)]
pub struct IndicatorDragSession {
    pub target: String,
    pub start_cursor_x: i32,
    pub start_cursor_y: i32,
    pub start_origin_x: i32,
    pub start_origin_y: i32,
    pub width_phys: i32,
    pub height_phys: i32,
    /// Scale of the monitor the drag started on. `width_phys`/`height_phys` and the grab
    /// offset are in that monitor's pixels; on a monitor with another DPI Windows resizes the
    /// window (per-monitor v2), so sizes are rescaled before clamping there.
    pub start_scale: f64,
    pub screens: Vec<MonitorDragBounds>,
    /// Horizontal CSS DIP offset of the Glass Circle orb relative to window midpoint (`w * 0.5`).
    pub circle_orb_offset_x_dip: f64,
}

impl IndicatorDragSession {
    fn ratio_on(&self, screen: &MonitorDragBounds) -> f64 {
        if self.start_scale > 0.0 && screen.scale > 0.0 {
            screen.scale / self.start_scale
        } else {
            1.0
        }
    }

    /// The window's physical size once it sits on `screen`.
    fn size_on(&self, screen: &MonitorDragBounds) -> (i32, i32) {
        let r = self.ratio_on(screen);
        (
            ((self.width_phys as f64) * r).round().max(1.0) as i32,
            ((self.height_phys as f64) * r).round().max(1.0) as i32,
        )
    }
}

pub struct SurfaceWindow {
    pub surface: Surface,
    pub instance_id: u64,
    pub generation: u64,
    pub window: Window,
    pub webview: WebView,
    pub is_hidden: bool,
    pub webview_visibility_synced: bool,
    pub last_webview_retry_at: Option<Instant>,
    pub last_maximized: Option<bool>,
}

/// Returns `true` only when the window's maximized state changed or has not been synced yet.
pub fn should_sync_maximized_class(prev: Option<bool>, current: bool) -> bool {
    prev != Some(current)
}

/// Synchronizes `cache` with `max_now` via `eval` only when forced or when the cached state changed,
/// records `cache` only when evaluation succeeds, and clears `cache` on forced failure so subsequent
/// resizes retry even if the previous document cached the same state.
fn sync_maximized_class_with(
    cache: &mut Option<bool>,
    max_now: bool,
    force: bool,
    eval: impl FnOnce(bool) -> bool,
) -> bool {
    if !force && !should_sync_maximized_class(*cache, max_now) {
        return false;
    }
    if eval(max_now) {
        *cache = Some(max_now);
        true
    } else {
        if force {
            *cache = None;
        }
        false
    }
}

fn sync_main_maximized_class(sw: &mut SurfaceWindow, force: bool) {
    let max_now = sw.window.is_maximized();
    let webview = &sw.webview;
    sync_maximized_class_with(&mut sw.last_maximized, max_now, force, |maximized| {
        webview
            .evaluate_script(&format!(
                "document.documentElement && document.documentElement.classList.toggle('win-maximized', {maximized});"
            ))
            .is_ok()
    });
}

/// Pure hidden-state decision for WebUI surface windows (`!visible || minimized`).
pub fn surface_should_be_hidden(window_visible: bool, window_minimized: bool) -> bool {
    !window_visible || window_minimized
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SurfaceVisibilityAction {
    NoOp,
    RetryNativeOnly,
    Transition { hidden: bool },
}

/// Decides whether a target hidden state needs a full transition, a retry of a previously
/// failed native `WebView::set_visible` call, or no work at all.
pub fn surface_visibility_action(
    was_hidden: bool,
    webview_synced: bool,
    next_hidden: bool,
) -> SurfaceVisibilityAction {
    if was_hidden != next_hidden {
        SurfaceVisibilityAction::Transition { hidden: next_hidden }
    } else if !webview_synced {
        SurfaceVisibilityAction::RetryNativeOnly
    } else {
        SurfaceVisibilityAction::NoOp
    }
}

/// Throttles tick-driven retries of persistent WebView2 `set_visible` failures to avoid
/// log/retry storms, while actual visibility transitions still retry immediately.
pub fn should_retry_webview_on_tick(
    webview_synced: bool,
    elapsed_since_retry: Option<Duration>,
) -> bool {
    !webview_synced && elapsed_since_retry.is_none_or(|d| d >= Duration::from_secs(2))
}

/// Returns `true` only for high-frequency audio level pushes while a surface is hidden.
/// All state-sync pushes continue arriving so hidden surfaces stay up to date.
pub fn should_skip_push_when_hidden(surface_hidden: bool, push_name: &str) -> bool {
    surface_hidden && matches!(push_name, "mic.level" | "meeting.level")
}

/// JavaScript snippet matching macOS `WebUIBridge.deliverSurfaceVisibility`.
pub fn surface_visibility_script(visible: bool) -> &'static str {
    if visible {
        "if(document.documentElement){document.documentElement.removeAttribute('data-surface-hidden');}window.dispatchEvent(new CustomEvent('resonant:visibility',{detail:{visible:true}}));"
    } else {
        "if(document.documentElement){document.documentElement.setAttribute('data-surface-hidden','');}window.dispatchEvent(new CustomEvent('resonant:visibility',{detail:{visible:false}}));"
    }
}

fn deliver_surface_visibility(sw: &SurfaceWindow) {
    let _ = sw
        .webview
        .evaluate_script(surface_visibility_script(!sw.is_hidden));
}

/// Updates a surface's hidden state on transitions (and retries any failed WebView2 `set_visible`
/// update): toggles WebView2 visibility (`SetIsVisible`), delivers `data-surface-hidden` +
/// `resonant:visibility`, and syncs Main mic-test teardown on hide.
fn set_surface_hidden(state: &Arc<AppState>, sw: &mut SurfaceWindow, hidden: bool) -> bool {
    match surface_visibility_action(sw.is_hidden, sw.webview_visibility_synced, hidden) {
        SurfaceVisibilityAction::NoOp => false,
        SurfaceVisibilityAction::RetryNativeOnly => match sw.webview.set_visible(!hidden) {
            Ok(()) => {
                sw.webview_visibility_synced = true;
                sw.last_webview_retry_at = None;
                deliver_surface_visibility(sw);
                true
            }
            Err(err) => {
                sw.last_webview_retry_at = Some(Instant::now());
                warn!(
                    surface = ?sw.surface,
                    hidden,
                    error = %err,
                    "Failed retrying WebView visibility update"
                );
                false
            }
        },
        SurfaceVisibilityAction::Transition { hidden } => {
            sw.is_hidden = hidden;
            if hidden {
                // Deliver visibility change before WebView2 hides/throttles the controller so
                // active checks like Settings -> Check my setup cancel immediately on minimize.
                deliver_surface_visibility(sw);
            }
            match sw.webview.set_visible(!hidden) {
                Ok(()) => {
                    sw.webview_visibility_synced = true;
                    sw.last_webview_retry_at = None;
                }
                Err(err) => {
                    sw.webview_visibility_synced = false;
                    sw.last_webview_retry_at = Some(Instant::now());
                    warn!(
                        surface = ?sw.surface,
                        hidden,
                        error = %err,
                        "Failed updating WebView visibility"
                    );
                }
            }
            if sw.surface == Surface::Main {
                state.set_main_surface_hidden(hidden);
            }
            if !hidden {
                deliver_surface_visibility(sw);
            }
            true
        }
    }
}

fn reconcile_surface_hidden(state: &Arc<AppState>, sw: &mut SurfaceWindow) -> bool {
    let next = surface_should_be_hidden(sw.window.is_visible(), sw.window.is_minimized());
    set_surface_hidden(state, sw, next)
}

fn hide_surface_window(state: &Arc<AppState>, sw: &mut SurfaceWindow) {
    sw.window.set_visible(false);
    // `show_hwnd_noactivate` and external `ShowWindow` bypass tao's cached `VISIBLE` flag, so
    // `window.set_visible(false)` can be a no-op. Verify live Win32 visibility and fall back
    // to `SW_HIDE` before hiding WebView2 so a still-visible window is never left blank.
    if sw.window.is_visible() {
        let hwnd = windows::Win32::Foundation::HWND(sw.window.hwnd() as *mut std::ffi::c_void);
        unsafe {
            let _ = windows::Win32::UI::WindowsAndMessaging::ShowWindow(
                hwnd,
                windows::Win32::UI::WindowsAndMessaging::SW_HIDE,
            );
        }
    }
    reconcile_surface_hidden(state, sw);
}

pub struct IndicatorWindow {
    pub window: Window,
    pub webview: WebView,
    pub visible: bool,
    pub last_style: String,
    pub interactive_regions: Vec<HitRect>,
    pub click_through: bool,
    pub drag_session: Option<IndicatorDragSession>,
    pub last_circle_orb_offset_x: f64,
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
    let load_proxy = proxy.clone();
    let load_dev = ipc_dev.clone();

    let mut builder = WebViewBuilder::new_with_web_context(web_ctx)
        .with_https_scheme(true)
        .with_custom_protocol("resonant".into(), |_id, req| serve_custom_protocol(req.uri().path()))
        .with_initialization_script(&init_js)
        .with_on_page_load_handler(move |event, url| {
            if matches!(event, wry::PageLoadEvent::Finished)
                && accept_webui_ipc_origin(&url, load_dev.as_deref())
            {
                let _ = load_proxy.send_event(GuiEvent::Custom(format!(
                    "pageload:{surface:?}:{instance_id}"
                )));
            }
        })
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
    // Wry creates its WebView2 controller visible by default; reconcile from that baseline so an
    // initially minimized or hidden surface still receives `set_visible(false)`.
    let mut sw = SurfaceWindow {
        surface,
        instance_id,
        generation,
        window,
        webview,
        is_hidden: false,
        webview_visibility_synced: true,
        last_webview_retry_at: None,
        last_maximized: None,
    };
    reconcile_surface_hidden(&state, &mut sw);
    if surface == Surface::Main {
        state.set_main_surface_hidden(sw.is_hidden);
    }
    Ok(sw)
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
        drag_session: None,
        last_circle_orb_offset_x: 0.0,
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
            let _ = proxy.send_event(GuiEvent::Custom(format!(
                "chrome:{surface:?}:{instance_id}:{action}"
            )));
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

    if method == "app.ready" {
        let _ = proxy.send_event(GuiEvent::Custom(format!(
            "pageload:{surface:?}:{instance_id}"
        )));
    }

    let mic_test_epoch = if method == "mic.testStart" || method == "mic.testStop" {
        Some(state.next_mic_test_request_epoch())
    } else {
        None
    };

    let state_bg = Arc::clone(state);
    let proxy_bg = proxy.clone();
    state.tokio_rt.spawn(async move {
        let res = crate::ui::bridge::dispatch_bridge_rpc_with_mic_epoch(
            state_bg,
            surface,
            &method,
            &params,
            generation,
            mic_test_epoch,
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
    if let Some(drag_kind) = msg.get("indicatorDrag").and_then(Value::as_str) {
        match drag_kind {
            "start" => {
                let target = msg
                    .get("dragTarget")
                    .and_then(Value::as_str)
                    .unwrap_or("pill")
                    .to_string();
                let _ = proxy.send_event(GuiEvent::IndicatorDragStart { target });
            }
            "move" => {
                let _ = proxy.send_event(GuiEvent::IndicatorDragMove);
            }
            "end" => {
                let _ = proxy.send_event(GuiEvent::IndicatorDragEnd);
            }
            "cancel" => {
                let _ = proxy.send_event(GuiEvent::IndicatorDragCancel);
            }
            _ => {}
        }
        return;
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
                let route = st
                    .active_recording_meeting_id()
                    .map(|id| json!({ "screen": "meetings", "itemId": id }))
                    .unwrap_or_else(|| json!({ "screen": "meetings" }));
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                    route: Some(route),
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
                let learn_epoch = msg.get("epoch").map(|v| v.as_u64().unwrap_or(0));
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
                    st.save_word_learn_for_epoch(spoken, written, learn_epoch);
                } else {
                    st.dismiss_learning_indicator_for_epoch(learn_epoch);
                }
            }
            "wordLearn.suppress" => {
                let learn_epoch = msg.get("epoch").map(|v| v.as_u64().unwrap_or(0));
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
                    st.suppress_word_learn_for_epoch(spoken, written, learn_epoch);
                } else {
                    st.dismiss_learning_indicator_for_epoch(learn_epoch);
                }
            }
            "wordLearn.undo" => {
                let learn_epoch = msg.get("epoch").map(|v| v.as_u64().unwrap_or(0));
                if let Some(word_id) = msg
                    .get("eventId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                {
                    st.undo_word_learn_for_epoch(word_id, learn_epoch);
                } else {
                    st.dismiss_learning_indicator_for_epoch(learn_epoch);
                }
            }
            "wordLearn.undoEdit" => {
                let learn_epoch = msg.get("epoch").map(|v| v.as_u64().unwrap_or(0));
                if let Some(event_id) = msg
                    .get("eventId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                {
                    st.undo_edit_learn_for_epoch(event_id, learn_epoch);
                } else {
                    st.dismiss_learning_indicator_for_epoch(learn_epoch);
                }
            }
            "wordLearn.dismiss" => {
                let learn_epoch = msg.get("epoch").map(|v| v.as_u64().unwrap_or(0));
                st.dismiss_learning_indicator_for_epoch(learn_epoch);
            }
            "pasteHint.dismiss" | "notice.dismiss" => {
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
                    if let Err(err) = st.clone().retry_last_dictation() {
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
                        let _ = st.select_dictation_model(&id);
                        st.refresh_active_indicator();
                    });
                }
            }
            "error.openAudioSettings" => {
                let _ = proxy.send_event(GuiEvent::Host(HostEvent::ShowMain {
                    route: Some(json!({ "screen": "settings", "section": "dictation" })),
                }));
            }
            "error.openMicPrivacy" => {
                let _ = crate::win32::shell::open_windows_microphone_privacy();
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
                let rev = st
                    .companion
                    .lock()
                    .ok()
                    .map(|mut c| {
                        c.set_mode("panel");
                        c.revision
                    })
                    .unwrap_or(0);
                st.emit_companion_mode("panel", rev);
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

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IndicatorLayout {
    pub width: f64,
    pub height: f64,
    pub x: f64,
    pub y: f64,
    pub glass_circle_orb_offset_x: Option<f64>,
}

/// Computes the indicator window logical `(width, height, x, y)` and Circle orb offset within
/// work area `(mx, my, sw, sh)`.
pub fn compute_indicator_layout(
    vis: &IndicatorVisualState,
    mx: f64,
    my: f64,
    sw: f64,
    sh: f64,
) -> IndicatorLayout {
    let mut orb_offset_x = None;
    let (w, h, x, y) = match vis.kind.as_str() {
        "commandReply" => {
            let w = (sw - 32.0).clamp(400.0, 560.0);
            let h = 260.0;
            (w, h, mx + (sw - w) * 0.5, my + sh - h - 16.0)
        }
        "wordLearn" => {
            if vis.style == "bottomPill"
                && vis.bottom_pill_layout == "glass"
                && vis.glass_circle_enabled != Some(true)
            {
                bottom_pill_geometry(vis, mx, my, sw, sh)
            } else {
                let w = (sw - 32.0).clamp(360.0, 520.0);
                let h = 220.0;
                (w, h, mx + (sw - w) * 0.5, my + sh - h - 16.0)
            }
        }
        "pasteHint" | "notice" => {
            let w = (sw - 32.0).clamp(360.0, 520.0);
            let h = 220.0;
            (w, h, mx + (sw - w) * 0.5, my + sh - h - 16.0)
        }
        "meeting" => match vis.style.as_str() {
            "screenEdge" => {
                let has_warn = vis
                    .audio_health_warning
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty());
                let w = if has_warn { 360.0 } else { 120.0 };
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
                bottom_pill_geometry(vis, mx, my, sw, sh)
            } else {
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
                    let has_model_status = vis.model_status.is_some();
                    let base_w = 340.0_f64.min(sw);
                    let w = if has_model_status {
                        (sw - 32.0).clamp(360.0, 620.0).min(sw)
                    } else if needs_callout {
                        360.0_f64.min(sw)
                    } else {
                        base_w
                    };
                    let h = 240.0_f64.min(sh);
                    // Anchor on the base Circle center so widening for status/callouts keeps a
                    // pinned orb stationary even when the wider window clamps to a screen edge.
                    let center_x = if let Some(nx) = vis.glass_circle_position_x {
                        mx + (sw - base_w) * nx.clamp(0.02, 0.98) + base_w * 0.5
                    } else {
                        mx + sw * 0.5
                    };
                    let px = (center_x - w * 0.5).clamp(mx, (mx + sw - w).max(mx));
                    let max_offset = (w * 0.5 - 48.0).max(0.0);
                    orb_offset_x = Some((center_x - (px + w * 0.5)).clamp(-max_offset, max_offset));
                    let py = if let Some(ny) = vis.glass_circle_position_y {
                        my + (sh - h) * ny.clamp(0.02, 0.98)
                    } else {
                        my + 8.0
                    };
                    (w, h, px, py)
                } else {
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
    };
    IndicatorLayout {
        width: w,
        height: h,
        x,
        y,
        glass_circle_orb_offset_x: orb_offset_x,
    }
}

/// Computes the indicator window logical `(width, height, x, y)` within work area `(mx, my, sw, sh)`.
pub fn compute_indicator_geometry(
    vis: &IndicatorVisualState,
    mx: f64,
    my: f64,
    sw: f64,
    sh: f64,
) -> (f64, f64, f64, f64) {
    let layout = compute_indicator_layout(vis, mx, my, sw, sh);
    (layout.width, layout.height, layout.x, layout.y)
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
                wa.work_x_phys,
                wa.work_y_phys,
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

    let layout = compute_indicator_layout(vis, mx, my, sw, sh);
    let (w, h, x, y) = (layout.width, layout.height, layout.x, layout.y);
    vis.glass_circle_orb_offset_x = layout.glass_circle_orb_offset_x;
    vis.pill_menu_below = Some((y - my) < sh * 0.35);

    let phys_w = (w * scale).round().max(1.0) as u32;
    let phys_h = (h * scale).round().max(1.0) as u32;
    let phys_x = work_x_phys + ((x - mx) * scale).round() as i32;
    let phys_y = work_y_phys + ((y - my) * scale).round() as i32;
    window.set_inner_size(PhysicalSize::new(phys_w, phys_h));
    let phys = window.inner_size();
    let _ = webview.set_bounds(wry::Rect {
        position: wry::dpi::PhysicalPosition::new(0, 0).into(),
        size: wry::dpi::PhysicalSize::new(phys.width, phys.height).into(),
    });
    window.set_outer_position(PhysicalPosition::new(phys_x, phys_y));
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
            work_x_phys: m_pos.x,
            work_y_phys: m_pos.y,
            work_w_phys: m_size.width as i32,
            work_h_phys: m_size.height as i32,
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
        let phys_w = (w * wa.scale).round().max(1.0) as u32;
        let phys_h = (h * wa.scale).round().max(1.0) as u32;
        window.set_inner_size(PhysicalSize::new(phys_w, phys_h));
        let phys = window.inner_size();
        let _ = webview.set_bounds(wry::Rect {
            position: wry::dpi::PhysicalPosition::new(0, 0).into(),
            size: wry::dpi::PhysicalSize::new(phys.width, phys.height).into(),
        });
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
        let phys_x = wa.work_x_phys + ((x - mx) * wa.scale).round() as i32;
        let phys_y = wa.work_y_phys + ((y - my) * wa.scale).round() as i32;
        window.set_outer_position(PhysicalPosition::new(phys_x, phys_y));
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

fn refresh_available_displays() -> Vec<crate::settings::DisplayOption> {
    enumerate_displays()
}

fn current_tray_active_display_id(
    ind_hwnd: isize,
    displays: &[crate::settings::DisplayOption],
    pinned_display_id: Option<i64>,
) -> Option<i64> {
    if displays.len() <= 1 && pinned_display_id.is_none() {
        return displays.first().map(|d| d.id);
    }
    display_id_for_hwnd(ind_hwnd).or_else(|| active_display_id(ind_hwnd))
}

fn build_tray_context(
    state: &AppState,
    mics: &[(String, String)],
    displays: &[crate::settings::DisplayOption],
    active_display: Option<i64>,
) -> TrayMenuContext {
    let is_dictating = state
        .dictation
        .try_lock()
        .map(|d| d.is_recording)
        .unwrap_or(false);
    let (is_meeting_recording, meeting_paused, meeting_title) = state
        .meeting
        .try_lock()
        .map(|m| (m.is_capturing_or_starting(), m.paused, m.title.clone()))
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
        mic_selection: s.microphone_selection.clone(),
        mics: mics.to_vec(),
        indicator_style: s
            .labs_all_indicators_enabled
            .then(|| s.dictation_indicator_style.clone()),
        glass_circle_active: s.is_glass_circle_active(),
        glass_circle_requires_telemetry_disclosure: s
            .glass_circle_activation_requires_telemetry_disclosure(),
        glass_circle_position_pinned: s.glass_circle_position_pinned,
        has_custom_indicator_position,
        displays: displays.to_vec(),
        pinned_display_id: s.pinned_display_id,
        active_display_id: active_display,
        transcription_language: s.transcription_language,
        primed_languages: s.primed_languages,
    }
}

fn reassert_overlays_for_foreground(
    fg_hwnd: isize,
    tracker: &mut TopmostReassertTracker,
    last_fs_recheck: &mut Instant,
    force_check: bool,
    indicator: Option<&IndicatorWindow>,
    windows_map: &HashMap<Surface, SurfaceWindow>,
) {
    if fg_hwnd == 0 {
        return;
    }
    if !force_check
        && !tracker.needs_immediate_check(fg_hwnd)
        && last_fs_recheck.elapsed() < Duration::from_secs(1)
    {
        return;
    }
    let ind_hwnd = indicator.map(|i| i.window.hwnd()).unwrap_or(0);
    let ind_visible = indicator.is_some_and(|i| i.visible && i.drag_session.is_none());
    let comp_hwnd = windows_map
        .get(&Surface::Companion)
        .map(|sw| sw.window.hwnd())
        .unwrap_or(0);
    let comp_visible = windows_map
        .get(&Surface::Companion)
        .is_some_and(|sw| sw.window.is_visible());
    if !ind_visible && !comp_visible {
        return;
    }
    let own_overlays = [ind_hwnd, comp_hwnd];
    if own_overlays.contains(&fg_hwnd) {
        return;
    }
    *last_fs_recheck = Instant::now();
    let exclusive_fs = is_exclusive_fullscreen_game_active();
    if !tracker.evaluate(
        fg_hwnd,
        ind_visible || comp_visible,
        &own_overlays,
        exclusive_fs,
    ) {
        return;
    }
    if should_reassert_overlay_topmost(ind_hwnd, ind_visible, fg_hwnd, None, &own_overlays, false) {
        set_topmost_noactivate(ind_hwnd);
    }
    if should_reassert_overlay_topmost(
        comp_hwnd,
        comp_visible,
        fg_hwnd,
        None,
        &own_overlays,
        false,
    ) {
        set_topmost_noactivate(comp_hwnd);
    }
}

fn drag_origin_for_cursor(sess: &IndicatorDragSession, cx: i32, cy: i32) -> (i32, i32) {
    let raw_x = sess.start_origin_x + (cx - sess.start_cursor_x);
    let raw_y = sess.start_origin_y + (cy - sess.start_cursor_y);
    let screen = sess
        .screens
        .iter()
        .find(|s| {
            cx >= s.full_x && cx < s.full_x + s.full_w && cy >= s.full_y && cy < s.full_y + s.full_h
        })
        .or_else(|| resolve_drop_monitor_phys(raw_x, raw_y, sess.width_phys, sess.height_phys, &sess.screens));
    let Some(screen) = screen else {
        return (raw_x, raw_y);
    };
    // Mixed DPI: keep the grabbed point under the cursor at the destination monitor's scale.
    let r = sess.ratio_on(screen);
    let grab_dx = ((sess.start_cursor_x - sess.start_origin_x) as f64 * r).round() as i32;
    let grab_dy = ((sess.start_cursor_y - sess.start_origin_y) as f64 * r).round() as i32;
    let (raw_x, raw_y) = (cx - grab_dx, cy - grab_dy);
    let (width, height) = sess.size_on(screen);
    let edge_inset = if sess.target == "orb" {
        (10.0 * screen.scale).round() as i32
    } else {
        (12.0 * screen.scale).round() as i32
    };
    clamped_drag_origin_phys(raw_x, raw_y, width, height, edge_inset, screen, &sess.screens)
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
    let mut cached_displays = refresh_available_displays();
    let mut last_tray_active_display_id = {
        let s_init = state.settings.snapshot();
        current_tray_active_display_id(0, &cached_displays, s_init.pinned_display_id)
    };
    let mut tray = match TrayController::new() {
        Ok(mut t) => {
            t.sync_context(build_tray_context(
                &state,
                &cached_mics,
                &cached_displays,
                last_tray_active_display_id,
            ));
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
    if s.sounds_enabled && s.sounds_volume > 0.001 {
        state.audio_cues.prewarm();
    }

    let fg_proxy = proxy.clone();
    let mut fg_hook_guard = ForegroundWinEventGuard::install(move |hwnd| {
        let _ = fg_proxy.send_event(GuiEvent::ForegroundWindowChanged(hwnd));
    });
    let mut topmost_tracker = TopmostReassertTracker::new();
    let mut last_fs_recheck = Instant::now() - Duration::from_secs(10);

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
            drop(fg_hook_guard.take());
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
                                if let Some(sw) = windows_map.get_mut(&Surface::Main) {
                                    hide_surface_window(&state, sw);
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
                        WindowEvent::Focused(true) => {
                            if let Some(sw) = windows_map.get_mut(&surface) {
                                reconcile_surface_hidden(&state, sw);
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
                            if let Some(sw) = windows_map.get_mut(&surface) {
                                if surface != Surface::Companion {
                                    subclass_webview_children_for_nchittest(sw.window.hwnd());
                                }
                                if surface == Surface::Main {
                                    sync_main_maximized_class(sw, false);
                                }
                                reconcile_surface_hidden(&state, sw);
                            }
                        }
                        _ => {}
                    }
                }
            }

            Event::UserEvent(GuiEvent::ForegroundWindowChanged(fg_hwnd)) => {
                for sw in windows_map.values_mut() {
                    if sw.window.hwnd() == fg_hwnd {
                        reconcile_surface_hidden(&state, sw);
                    }
                }
                reassert_overlays_for_foreground(
                    fg_hwnd,
                    &mut topmost_tracker,
                    &mut last_fs_recheck,
                    true,
                    indicator.as_ref(),
                    &windows_map,
                );
            }

            Event::UserEvent(GuiEvent::Tick) => {
                for sw in windows_map.values_mut() {
                    let needs_visibility_sync = sw.is_hidden
                        != surface_should_be_hidden(sw.window.is_visible(), sw.window.is_minimized());
                    let retry_due = should_retry_webview_on_tick(
                        sw.webview_visibility_synced,
                        sw.last_webview_retry_at.map(|t| t.elapsed()),
                    );
                    if needs_visibility_sync || retry_due {
                        reconcile_surface_hidden(&state, sw);
                    }
                }
                reassert_overlays_for_foreground(
                    current_foreground_hwnd(),
                    &mut topmost_tracker,
                    &mut last_fs_recheck,
                    false,
                    indicator.as_ref(),
                    &windows_map,
                );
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
                        let mut force_resync_tray = false;
                        for act in tr.poll_actions() {
                            force_resync_tray |= act.toggles_check_item();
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
                                    let rev = state
                                        .companion
                                        .lock()
                                        .ok()
                                        .map(|mut c| {
                                            c.set_mode("panel");
                                            c.revision
                                        })
                                        .unwrap_or(0);
                                    state.emit_companion_mode("panel", rev);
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
                                TrayAction::SelectGlassPill => {
                                    crate::ui::bridge_settings::select_glass_pill_from_tray(&state);
                                }
                                TrayAction::SelectGlassCircle => {
                                    crate::ui::bridge_settings::select_glass_circle_from_tray(
                                        &state,
                                    );
                                }
                                TrayAction::SelectIndicatorStyle(style) => {
                                    crate::ui::bridge_settings::select_indicator_style_from_tray(
                                        &state, &style,
                                    );
                                }
                                TrayAction::OpenLabsSettings => {
                                    state.emit_host(HostEvent::ShowMain {
                                        route: Some(json!({
                                            "screen": "settings",
                                            "section": "labs",
                                        })),
                                    });
                                }
                                TrayAction::TogglePinCirclePosition => {
                                    crate::ui::bridge_settings::toggle_glass_circle_position_pinned_from_tray(&state);
                                }
                                TrayAction::ResetIndicatorPosition => {
                                    let _ = state.reset_indicator_position();
                                }
                                TrayAction::TogglePinIndicatorToThisScreen => {
                                    cached_displays = refresh_available_displays();
                                    let ind_hwnd = indicator.as_ref().map(|i| i.window.hwnd()).unwrap_or(0);
                                    let cur_pin = state.settings.snapshot().pinned_display_id;
                                    let active_disp = last_tray_active_display_id.or_else(|| {
                                        current_tray_active_display_id(
                                            ind_hwnd,
                                            &cached_displays,
                                            cur_pin,
                                        )
                                    });
                                    let next_pin = if cur_pin.is_some() && cur_pin == active_disp {
                                        None
                                    } else {
                                        active_disp.or(cur_pin)
                                    };
                                    let _ = state.settings.update(|s| {
                                        s.pinned_display_id = next_pin;
                                    });
                                    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                        state.push("settings.changed", dto);
                                    }
                                    state.refresh_active_indicator();
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshIndicator));
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshTrayMenu));
                                }
                                TrayAction::FollowActiveScreen => {
                                    let _ = state.settings.update(|s| {
                                        s.pinned_display_id = None;
                                    });
                                    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                        state.push("settings.changed", dto);
                                    }
                                    state.refresh_active_indicator();
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshIndicator));
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshTrayMenu));
                                }
                                TrayAction::PinIndicatorToDisplay(display_id) => {
                                    let _ = state.settings.update(|s| {
                                        s.pinned_display_id = Some(display_id);
                                    });
                                    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                        state.push("settings.changed", dto);
                                    }
                                    state.refresh_active_indicator();
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshIndicator));
                                    let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshTrayMenu));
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
                        if force_resync_tray {
                            last_tray_sync = Instant::now();
                            let ind_hwnd = indicator.as_ref().map(|i| i.window.hwnd()).unwrap_or(0);
                            let pin = state.settings.snapshot().pinned_display_id;
                            let active_disp = current_tray_active_display_id(
                                ind_hwnd,
                                &cached_displays,
                                pin,
                            );
                            last_tray_active_display_id = active_disp;
                            tr.force_sync_context(build_tray_context(
                                &state,
                                &cached_mics,
                                &cached_displays,
                                active_disp,
                            ));
                        }
                    }
                    if last_mic_scan.elapsed() >= Duration::from_secs(15) {
                        last_mic_scan = Instant::now();
                        cached_mics = refresh_available_mics();
                        cached_displays = refresh_available_displays();
                    }
                    if last_tray_sync.elapsed() >= Duration::from_secs(1) {
                        last_tray_sync = Instant::now();
                        let ind_hwnd = indicator.as_ref().map(|i| i.window.hwnd()).unwrap_or(0);
                        let pin = state.settings.snapshot().pinned_display_id;
                        let active_disp = current_tray_active_display_id(ind_hwnd, &cached_displays, pin);
                        last_tray_active_display_id = active_disp;
                        tr.sync_context(build_tray_context(
                            &state,
                            &cached_mics,
                            &cached_displays,
                            active_disp,
                        ));
                    }
                }
            }

            Event::UserEvent(GuiEvent::IndicatorRegions(regions)) => {
                if let Some(ref mut ind) = indicator {
                    ind.interactive_regions = regions;
                    update_indicator_hit_test(ind);
                }
            }

            Event::UserEvent(GuiEvent::IndicatorDragStart { target }) => {
                if target == "circle" && state.settings.snapshot().glass_circle_position_pinned {
                    return;
                }
                if let Some(ref mut ind) = indicator {
                    if let (Some((cx, cy)), Ok(pos)) =
                        (cursor_position_phys(), ind.window.outer_position())
                    {
                        let size = ind.window.inner_size();
                        let start_scale = ind.window.scale_factor();
                        let screens = enumerate_monitor_drag_bounds();
                        ind.drag_session = Some(IndicatorDragSession {
                            target,
                            start_cursor_x: cx,
                            start_cursor_y: cy,
                            start_origin_x: pos.x,
                            start_origin_y: pos.y,
                            width_phys: (size.width as i32).max(1),
                            height_phys: (size.height as i32).max(1),
                            start_scale,
                            screens,
                            circle_orb_offset_x_dip: ind.last_circle_orb_offset_x,
                        });
                    }
                }
            }

            Event::UserEvent(GuiEvent::IndicatorDragMove) => {
                if let Some(ref mut ind) = indicator {
                    if let (Some(sess), Some((cx, cy))) =
                        (ind.drag_session.as_ref(), cursor_position_phys())
                    {
                        let (nx, ny) = drag_origin_for_cursor(sess, cx, cy);
                        ind.window.set_outer_position(PhysicalPosition::new(nx, ny));
                    }
                }
            }

            Event::UserEvent(GuiEvent::IndicatorDragEnd) => {
                if let Some(ref mut ind) = indicator {
                    if let Some(sess) = ind.drag_session.take() {
                        let (raw_x, raw_y) = if let Some((cx, cy)) = cursor_position_phys() {
                            drag_origin_for_cursor(&sess, cx, cy)
                        } else if let Ok(pos) = ind.window.outer_position() {
                            (pos.x, pos.y)
                        } else {
                            (sess.start_origin_x, sess.start_origin_y)
                        };
                        let screens = if sess.screens.is_empty() {
                            enumerate_monitor_drag_bounds()
                        } else {
                            sess.screens.clone()
                        };
                        if let Some(drop_screen) = resolve_drop_monitor_phys(
                            raw_x,
                            raw_y,
                            sess.width_phys,
                            sess.height_phys,
                            &screens,
                        )
                        .copied()
                        {
                            let (drop_w, drop_h) = sess.size_on(&drop_screen);
                            let edge_inset = if sess.target == "orb" {
                                (10.0 * drop_screen.scale).round() as i32
                            } else {
                                (12.0 * drop_screen.scale).round() as i32
                            };
                            let (final_x, final_y) = clamped_drag_origin_phys(
                                raw_x,
                                raw_y,
                                drop_w,
                                drop_h,
                                edge_inset,
                                &drop_screen,
                                std::slice::from_ref(&drop_screen),
                            );
                            ind.window
                                .set_outer_position(PhysicalPosition::new(final_x, final_y));

                            let avail_w = (drop_screen.work_w - drop_w).max(1) as f64;
                            let avail_h = (drop_screen.work_h - drop_h).max(1) as f64;
                            let nx = ((final_x - drop_screen.work_x) as f64 / avail_w).clamp(0.02, 0.98);
                            let ny_top = ((final_y - drop_screen.work_y) as f64 / avail_h).clamp(0.02, 0.98);
                            let circle_nx = {
                                let base_w_phys =
                                    (340.0 * drop_screen.scale).min(drop_screen.work_w as f64);
                                let avail_base_w =
                                    (drop_screen.work_w as f64 - base_w_phys).max(1.0);
                                let orb_offset_phys = if sess.target == "circle" {
                                    sess.circle_orb_offset_x_dip * drop_screen.scale
                                } else {
                                    0.0
                                };
                                let center_x_rel = (final_x - drop_screen.work_x) as f64
                                    + (drop_w as f64) * 0.5
                                    + orb_offset_phys;
                                ((center_x_rel - base_w_phys * 0.5) / avail_base_w).clamp(0.02, 0.98)
                            };
                            let connected_ids: Vec<i64> =
                                screens.iter().map(|s| s.display_id).collect();
                            let prev_pin = state.settings.snapshot().pinned_display_id;
                            let repinned = repin_decision_on_drag_drop(
                                prev_pin,
                                drop_screen.display_id,
                                &connected_ids,
                            );

                            let _ = state.settings.update(|s| {
                                match sess.target.as_str() {
                                    "circle" => {
                                        s.glass_circle_position_x = Some(circle_nx);
                                        s.glass_circle_position_y = Some(ny_top);
                                    }
                                    "orb" => {
                                        s.glass_orb_position_x = nx;
                                        s.glass_orb_position_y = (1.0 - ny_top).clamp(0.05, 0.95);
                                    }
                                    _ => {
                                        s.bottom_pill_position_x = Some(nx);
                                        s.bottom_pill_position_y = Some(ny_top);
                                    }
                                }
                                if let Some(new_pin) = repinned {
                                    s.pinned_display_id = Some(new_pin);
                                }
                            });
                            if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
                                state.push("settings.changed", dto);
                            }
                            state.refresh_active_indicator();
                            let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshIndicator));
                            let _ = proxy.send_event(GuiEvent::Host(HostEvent::RefreshTrayMenu));
                        }
                    }
                }
            }

            Event::UserEvent(GuiEvent::IndicatorDragCancel) => {
                if let Some(ref mut ind) = indicator {
                    if let Some(sess) = ind.drag_session.take() {
                        ind.window.set_outer_position(PhysicalPosition::new(
                            sess.start_origin_x,
                            sess.start_origin_y,
                        ));
                    }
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
                    let mut parts = rest.splitn(3, ':');
                    if let (Some(surf_s), Some(inst_s), Some(action)) =
                        (parts.next(), parts.next(), parts.next())
                    {
                        if let (Some(surface), Ok(inst_id)) =
                            (parse_surface_dbg(surf_s), inst_s.parse::<u64>())
                        {
                            let matches_live_instance = windows_map
                                .get(&surface)
                                .is_some_and(|sw| sw.instance_id == inst_id);
                            if matches_live_instance {
                                if action == "close" && !(surface == Surface::Main && tray.is_some())
                                {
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
                                } else if let Some(sw) = windows_map.get_mut(&surface) {
                                    match action {
                                        "minimize" => {
                                            sw.window.set_minimized(true);
                                            reconcile_surface_hidden(&state, sw);
                                        }
                                        "maximize" => {
                                            if surface == Surface::Main {
                                                sw.window.set_maximized(!sw.window.is_maximized());
                                            }
                                        }
                                        "close" => {
                                            hide_surface_window(&state, sw);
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
                    }
                } else if let Some(rest) = cmd.strip_prefix("pageload:") {
                    let mut parts = rest.splitn(2, ':');
                    if let (Some(surf_s), Some(inst_s)) = (parts.next(), parts.next()) {
                        if let (Some(surface), Ok(inst_id)) =
                            (parse_surface_dbg(surf_s), inst_s.parse::<u64>())
                        {
                            if let Some(sw) = windows_map.get_mut(&surface) {
                                if sw.instance_id == inst_id {
                                    if surface == Surface::Main {
                                        sync_main_maximized_class(sw, true);
                                    }
                                    if !sw.webview_visibility_synced {
                                        reconcile_surface_hidden(&state, sw);
                                    } else {
                                        deliver_surface_visibility(sw);
                                    }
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
                                if !should_skip_push_when_hidden(sw.is_hidden, &name) {
                                    eval_push(&sw.webview, &name, &payload);
                                }
                            }
                        }
                        SurfaceTarget::One(s) => {
                            if let Some(sw) = windows_map.get(&s) {
                                if !should_skip_push_when_hidden(sw.is_hidden, &name) {
                                    eval_push(&sw.webview, &name, &payload);
                                }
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
                        cached_displays = refresh_available_displays();
                        last_mic_scan = Instant::now();
                        last_tray_sync = Instant::now();
                        let ind_hwnd = indicator.as_ref().map(|i| i.window.hwnd()).unwrap_or(0);
                        let pin = state.settings.snapshot().pinned_display_id;
                        let active_disp = current_tray_active_display_id(ind_hwnd, &cached_displays, pin);
                        last_tray_active_display_id = active_disp;
                        tr.force_sync_context(build_tray_context(
                            &state,
                            &cached_mics,
                            &cached_displays,
                            active_disp,
                        ));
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
                    if crate::app_state::AppState::clear_glass_env_enabled() && !state.is_dictation_idle() {
                        state.refresh_active_indicator();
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
                                snap.is_glass_circle_active(),
                                snap.glass_circle_hide_when_idle,
                            );
                        if should_show {
                            if ind.drag_session.is_none() {
                                let pinned_display_id = state.settings.snapshot().pinned_display_id;
                                position_indicator_window(
                                    &ind.window,
                                    &ind.webview,
                                    &mut vis,
                                    pinned_display_id,
                                );
                                ind.last_circle_orb_offset_x =
                                    vis.glass_circle_orb_offset_x.unwrap_or(0.0);
                            } else if let Some(ref sess) = ind.drag_session {
                                if sess.target == "circle" {
                                    vis.glass_circle_orb_offset_x =
                                        Some(sess.circle_orb_offset_x_dip);
                                }
                            }
                            if !ind.visible {
                                ind.window.set_visible(true);
                                set_topmost_noactivate(ind.window.hwnd());
                                topmost_tracker.reset();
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
                    let should_auto_open_live = route.is_none()
                        && !windows_map
                            .get(&Surface::Main)
                            .is_some_and(|sw| sw.window.is_visible())
                        && state.settings.snapshot().meeting_auto_open_live_notes;
                    let effective_route = route.or_else(|| {
                        if should_auto_open_live {
                            state
                                .active_recording_meeting_id()
                                .map(|id| json!({ "screen": "meetings", "itemId": id, "reason": "auto_live_reopen" }))
                        } else {
                            None
                        }
                    });
                    if let Some(sw) = windows_map.get_mut(&Surface::Main) {
                        // Make the webview visible before showing/restoring the window to avoid a blank flash.
                        set_surface_hidden(&state, sw, false);
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                        if let Some(r) = effective_route {
                            eval_push(&sw.webview, "nav.open", &r);
                        }
                    } else {
                        if let Some(r) = effective_route {
                            if let Ok(mut g) = state.pending_main_route.lock() {
                                *g = Some(r);
                            }
                        }
                        if let Ok(mut sw) = create_webview_for_surface(
                            elwt,
                            &mut web_ctx,
                            Arc::clone(&state),
                            proxy.clone(),
                            Surface::Main,
                            "/",
                            false,
                        ) {
                            set_surface_hidden(&state, &mut sw, false);
                            restore_or_focus_hwnd(sw.window.hwnd());
                            id_to_surface.insert(sw.window.id(), Surface::Main);
                            windows_map.insert(Surface::Main, sw);
                        }
                    }
                }
                HostEvent::ShowMainBackground { route } => {
                    if let Some(sw) = windows_map.get_mut(&Surface::Main) {
                        if !sw.window.is_visible() {
                            if !sw.window.is_minimized() {
                                set_surface_hidden(&state, sw, false);
                            }
                            show_hwnd_noactivate(sw.window.hwnd());
                        }
                        reconcile_surface_hidden(&state, sw);
                        if let Some(r) = route {
                            eval_push(&sw.webview, "nav.open", &r);
                        }
                    } else {
                        if let Some(r) = route {
                            if let Ok(mut g) = state.pending_main_route.lock() {
                                *g = Some(r);
                            }
                        }
                        if let Ok(mut sw) = create_webview_for_surface(
                            elwt,
                            &mut web_ctx,
                            Arc::clone(&state),
                            proxy.clone(),
                            Surface::Main,
                            "/",
                            false,
                        ) {
                            if !sw.window.is_minimized() {
                                set_surface_hidden(&state, &mut sw, false);
                            }
                            show_hwnd_noactivate(sw.window.hwnd());
                            reconcile_surface_hidden(&state, &mut sw);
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
                    if let Some(sw) = windows_map.get_mut(&Surface::Auth) {
                        set_surface_hidden(&state, sw, false);
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                    } else if let Ok(mut sw) = create_webview_for_surface(
                        elwt,
                        &mut web_ctx,
                        Arc::clone(&state),
                        proxy.clone(),
                        Surface::Auth,
                        "/?view=auth",
                        false,
                    ) {
                        set_surface_hidden(&state, &mut sw, false);
                        restore_or_focus_hwnd(sw.window.hwnd());
                        id_to_surface.insert(sw.window.id(), Surface::Auth);
                        windows_map.insert(Surface::Auth, sw);
                    }
                }
                HostEvent::ShowOnboarding => {
                    if let Some(sw) = windows_map.get_mut(&Surface::Onboarding) {
                        set_surface_hidden(&state, sw, false);
                        sw.window.set_visible(true);
                        restore_or_focus_hwnd(sw.window.hwnd());
                    } else if let Ok(mut sw) = create_webview_for_surface(
                        elwt,
                        &mut web_ctx,
                        Arc::clone(&state),
                        proxy.clone(),
                        Surface::Onboarding,
                        "/?view=onboarding",
                        false,
                    ) {
                        set_surface_hidden(&state, &mut sw, false);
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
                HostEvent::SetCompanionMode { mode: mode_str, revision } => {
                    let mode = CompanionMode::from_wire(&mode_str).unwrap_or(CompanionMode::Closed);
                    if mode == CompanionMode::Closed {
                        if state.companion.lock().is_ok_and(|c| c.revision == revision) {
                            if let Some(sw) = windows_map.get_mut(&Surface::Companion) {
                                hide_surface_window(&state, sw);
                            }
                        }
                    } else if state.companion.lock().is_ok_and(|c| c.revision == revision) {
                        if !windows_map.contains_key(&Surface::Companion) {
                            match create_webview_for_surface(
                                elwt,
                                &mut web_ctx,
                                Arc::clone(&state),
                                proxy.clone(),
                                Surface::Companion,
                                "/?view=companion",
                                true,
                            ) {
                                Ok(sw) => {
                                    id_to_surface.insert(sw.window.id(), Surface::Companion);
                                    windows_map.insert(Surface::Companion, sw);
                                }
                                Err(err) => {
                                    warn!(
                                        mode = %mode_str,
                                        error = %err,
                                        "Failed to create Companion window"
                                    );
                                }
                            }
                        }
                        let (rev_matches, dock_fraction, dock_is_right) = state
                            .companion
                            .lock()
                            .map(|c| (c.revision == revision, c.dock_fraction, c.dock_is_right))
                            .unwrap_or((false, 0.62, true));
                        let pinned_display_id = state.settings.snapshot().pinned_display_id;
                        if let Some(sw) = windows_map.get_mut(&Surface::Companion) {
                            if rev_matches {
                                state.clear_companion_detect_fallback_if_revision(revision);
                                position_companion_window_at(
                                    &sw.window,
                                    &sw.webview,
                                    mode,
                                    dock_fraction,
                                    dock_is_right,
                                    pinned_display_id,
                                );
                                set_surface_hidden(&state, sw, false);
                                sw.window.set_visible(true);
                                set_topmost_noactivate(sw.window.hwnd());
                                topmost_tracker.reset();
                            }
                        } else {
                            let (closed, toast) =
                                state.on_companion_window_creation_failed(mode, revision);
                            if let Some((title, body)) = toast {
                                send_windows_toast(title, &body, None);
                            }
                            if closed {
                                state.push("meeting.changed", Value::Null);
                            }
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
    state: &Arc<AppState>,
    windows_map: &mut HashMap<Surface, SurfaceWindow>,
    id_to_surface: &mut HashMap<WindowId, Surface>,
    surface: Surface,
) {
    if let Some(removed) = windows_map.remove(&surface) {
        id_to_surface.remove(&removed.window.id());
    }
    if surface == Surface::Main {
        state.set_main_surface_hidden(true);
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

        vis.style = "bottomPill".into();
        vis.bottom_pill_layout = "glass".into();
        vis.glass_circle_enabled = Some(false);
        let (w, h, x, y) = compute_indicator_geometry(&vis, 0.0, 0.0, 1920.0, 1080.0);
        assert!(w >= 720.0 && h == 260.0 && x > 0.0 && y + h <= 1080.0);

        vis.bottom_pill_layout = "classic".into();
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

        circle.glass_circle_position_x = Some(0.70);
        circle.glass_circle_position_y = Some(0.40);
        let (cw_mid, _ch_mid, cx_mid, _cy_mid) =
            compute_indicator_geometry(&circle, 0.0, 0.0, 1920.0, 1080.0);
        let base_center_x = cx_mid + cw_mid * 0.5;

        circle.glass_circle_position_x = Some(0.95);
        circle.glass_circle_position_y = Some(0.95);
        let (cw2, ch2, cx2, cy2) = compute_indicator_geometry(&circle, 100.0, 50.0, 1920.0, 1080.0);
        assert!(cx2 >= 100.0 && cx2 + cw2 <= 2020.0 + 0.01);
        assert!(cy2 >= 50.0 && cy2 + ch2 <= 1130.0 + 0.01);

        // Model status chip ("Continuing with ...") widens the Glass Circle window symmetrically around
        // the Circle center so the Circle doesn't shift sideways when pinned/positioned.
        circle.glass_circle_position_x = Some(0.70);
        circle.model_status = Some(crate::app_state::IndicatorModelStatus {
            kind: "downloadingForNext".into(),
            model_name: "Cohere Transcribe".into(),
            fallback_model_name: None,
            progress: Some(0.42),
            is_loading: false,
            current_model_name: Some("Parakeet TDT 0.6B v3".into()),
            is_staged: false,
        });
        let (mw, _mh, mx_mid, _my_mid) =
            compute_indicator_geometry(&circle, 0.0, 0.0, 1920.0, 1080.0);
        assert!(mw >= 520.0, "expected widened window for model status chip, got {mw}");
        assert!(mx_mid >= 0.0 && mx_mid + mw <= 1920.0 + 0.01);
        let widened_center_x = mx_mid + mw * 0.5;
        assert!(
            (widened_center_x - base_center_x).abs() < 0.01,
            "Circle center shifted from {base_center_x} to {widened_center_x}"
        );

        // Even near the left/right edges (0.02, 0.05, 0.95, 0.98), widening clamps cleanly inside
        // screen bounds AND `glass_circle_orb_offset_x` keeps the orb's world X center exact.
        let model_status_fixture = circle.model_status.clone();
        for edge_nx in [0.02_f64, 0.05, 0.95, 0.98] {
            circle.glass_circle_position_x = Some(edge_nx);
            circle.model_status = None;
            let normal_layout = compute_indicator_layout(&circle, 0.0, 0.0, 1920.0, 1080.0);
            let normal_orb_center = normal_layout.x
                + normal_layout.width * 0.5
                + normal_layout.glass_circle_orb_offset_x.unwrap_or(0.0);
            assert_eq!(normal_layout.glass_circle_orb_offset_x, Some(0.0));

            circle.model_status = model_status_fixture.clone();
            let wide_layout = compute_indicator_layout(&circle, 0.0, 0.0, 1920.0, 1080.0);
            assert!(
                wide_layout.x >= 0.0 && wide_layout.x + wide_layout.width <= 1920.0 + 0.01,
                "widened edge window escaped screen bounds at nx={edge_nx}"
            );
            let wide_orb_center = wide_layout.x
                + wide_layout.width * 0.5
                + wide_layout.glass_circle_orb_offset_x.expect("circle orb offset");
            assert!(
                (wide_orb_center - normal_orb_center).abs() < 0.01,
                "Circle orb center shifted at edge nx={edge_nx}: normal={normal_orb_center}, widened={wide_orb_center}"
            );
        }
        // Check exact numbers cited for 1920px work area at nx=0.95 (normal center 1671, window clamped 1300..1920 -> offset +61).
        circle.glass_circle_position_x = Some(0.95);
        circle.model_status = model_status_fixture;
        let right_edge = compute_indicator_layout(&circle, 0.0, 0.0, 1920.0, 1080.0);
        assert!((right_edge.x - 1300.0).abs() < 0.01);
        assert!((right_edge.glass_circle_orb_offset_x.unwrap() - 61.0).abs() < 0.01);
    }

    #[test]
    fn screen_edge_meeting_geometry_widens_for_warning_and_stays_right_anchored() {
        let mut edge = IndicatorVisualState::default();
        edge.kind = "meeting".into();
        edge.style = "screenEdge".into();
        let (nw, nh, nx, _ny) = compute_indicator_geometry(&edge, 100.0, 40.0, 1920.0, 1040.0);
        assert_eq!((nw, nh), (120.0, 260.0));
        assert!((nx + nw - (100.0 + 1920.0)).abs() < 0.01);

        edge.audio_health_warning = Some("Recording you, not others".into());
        let (ww, wh, wx, _wy) = compute_indicator_geometry(&edge, 100.0, 40.0, 1920.0, 1040.0);
        assert_eq!((ww, wh), (360.0, 260.0));
        assert!((wx + ww - (100.0 + 1920.0)).abs() < 0.01);
    }

    #[test]
    fn surface_hidden_state_decision_and_transitions() {
        // Hidden whenever window is not visible OR minimized; visible only when visible && !minimized.
        assert!(!surface_should_be_hidden(true, false));
        assert!(surface_should_be_hidden(false, false));
        assert!(surface_should_be_hidden(true, true));
        assert!(surface_should_be_hidden(false, true));

        // Native WebView2 transition and retry decisions.
        assert_eq!(
            surface_visibility_action(false, true, false),
            SurfaceVisibilityAction::NoOp
        );
        assert_eq!(
            surface_visibility_action(true, true, true),
            SurfaceVisibilityAction::NoOp
        );
        assert_eq!(
            surface_visibility_action(false, true, true),
            SurfaceVisibilityAction::Transition { hidden: true }
        );
        assert_eq!(
            surface_visibility_action(true, true, false),
            SurfaceVisibilityAction::Transition { hidden: false }
        );
        assert_eq!(
            surface_visibility_action(false, false, false),
            SurfaceVisibilityAction::RetryNativeOnly
        );
        assert_eq!(
            surface_visibility_action(true, false, true),
            SurfaceVisibilityAction::RetryNativeOnly
        );
        assert_eq!(
            surface_visibility_action(false, false, true),
            SurfaceVisibilityAction::Transition { hidden: true }
        );

        // Tick retries of failed WebView2 updates back off every 2s.
        assert!(!should_retry_webview_on_tick(true, None));
        assert!(should_retry_webview_on_tick(false, None));
        assert!(!should_retry_webview_on_tick(
            false,
            Some(Duration::from_millis(500))
        ));
        assert!(should_retry_webview_on_tick(
            false,
            Some(Duration::from_secs(2))
        ));
    }

    #[test]
    fn hidden_surface_skips_only_high_frequency_level_pushes() {
        assert!(!should_skip_push_when_hidden(false, "mic.level"));
        assert!(!should_skip_push_when_hidden(false, "meeting.level"));
        assert!(!should_skip_push_when_hidden(false, "recording.changed"));

        assert!(should_skip_push_when_hidden(true, "mic.level"));
        assert!(should_skip_push_when_hidden(true, "meeting.level"));
        assert!(!should_skip_push_when_hidden(true, "recording.changed"));
        assert!(!should_skip_push_when_hidden(true, "meeting.changed"));
        assert!(!should_skip_push_when_hidden(true, "feed.changed"));
        assert!(!should_skip_push_when_hidden(true, "settings.changed"));
        assert!(!should_skip_push_when_hidden(true, "nav.open"));
    }

    #[test]
    fn surface_visibility_script_matches_webui_contract() {
        let hidden_js = surface_visibility_script(false);
        assert!(hidden_js.contains("setAttribute('data-surface-hidden','')"));
        assert!(hidden_js.contains("new CustomEvent('resonant:visibility',{detail:{visible:false}})"));

        let visible_js = surface_visibility_script(true);
        assert!(visible_js.contains("removeAttribute('data-surface-hidden')"));
        assert!(visible_js.contains("new CustomEvent('resonant:visibility',{detail:{visible:true}})"));
    }

    #[test]
    fn should_sync_maximized_class_only_on_change() {
        assert!(should_sync_maximized_class(None, false));
        assert!(should_sync_maximized_class(None, true));
        assert!(!should_sync_maximized_class(Some(false), false));
        assert!(!should_sync_maximized_class(Some(true), true));
        assert!(should_sync_maximized_class(Some(false), true));
        assert!(should_sync_maximized_class(Some(true), false));

        // Failed evaluation must not cache last_maximized, so the next resize retries.
        let mut cache = None;
        let mut calls = 0usize;
        assert!(!sync_maximized_class_with(&mut cache, true, false, |_| {
            calls += 1;
            false
        }));
        assert_eq!(cache, None);
        assert_eq!(calls, 1);

        assert!(sync_maximized_class_with(&mut cache, true, false, |v| {
            calls += 1;
            assert!(v);
            true
        }));
        assert_eq!(cache, Some(true));
        assert_eq!(calls, 2);

        // Same state skips evaluation unless forced on page load.
        assert!(!sync_maximized_class_with(&mut cache, true, false, |_| {
            calls += 1;
            true
        }));
        assert_eq!(calls, 2);

        assert!(sync_maximized_class_with(&mut cache, true, true, |v| {
            calls += 1;
            assert!(v);
            true
        }));
        assert_eq!(calls, 3);
        assert_eq!(cache, Some(true));

        // Failed forced page-load eval must clear stale Some(true) so subsequent resizes retry.
        assert!(!sync_maximized_class_with(&mut cache, true, true, |_| {
            calls += 1;
            false
        }));
        assert_eq!(calls, 4);
        assert_eq!(cache, None);

        assert!(sync_maximized_class_with(&mut cache, true, false, |v| {
            calls += 1;
            assert!(v);
            true
        }));
        assert_eq!(calls, 5);
        assert_eq!(cache, Some(true));
    }
}
