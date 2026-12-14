pub mod context;
pub mod hotkeys;
pub mod icons;
pub mod paste;
pub mod selection_safety;
pub mod session_power;
pub mod shell;
pub mod single_instance;
pub mod window_chrome;

pub use context::{
    collect_ambient_snapshot, capture_active_window_context, ActiveWindowContext,
    AmbientCollectorHandle, CaretAnchor, RunningAppInfo, list_running_apps,
};
pub use hotkeys::{
    CaptureTriggerAction, CaptureTriggerConfig, CaptureTriggerStateMachine, HotkeyListenerHandle,
    HotkeyMode, HotkeyTrigger,
};
pub use icons::{extract_exe_icon_data_url, icon_data_url_for_app};
pub use paste::{
    deliver_text, normalize_line_endings_for_paste, PasteDeliveryMode, PasteOutcome,
};
pub use shell::{
    open_url, open_windows_calendar_settings, open_windows_microphone_privacy, pick_folder,
    pick_open_files, pick_save_file, reveal_in_explorer, FileDialogFilter,
};
pub use single_instance::{notify_existing_instance, SingleInstanceGuard};
pub use window_chrome::{
    apply_rounded_corners_and_theme, capture_hwnd_png, restore_or_focus_hwnd,
    set_exclude_from_capture,
};
