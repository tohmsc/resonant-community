//! Privacy-respecting PostHog product analytics for Resonant on Windows.
//!
//! Strictly isolated from `crate::db`, `crate::archive`, and `crate::memory`:
//! this module never reads stored dictations, memos, or meeting transcripts,
//! enforces HIPAA and opt-out gates before queuing, redacts sensitive keys,
//! and applies closed metric-only allowlists to quality/onboarding/model/lifecycle events.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{mpsc as std_mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::{NaiveDate, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use tokio::sync::mpsc;
use tracing::{debug, warn};
use uuid::Uuid;

use crate::paths::atomic_write;

pub const DEFAULT_POSTHOG_HOST: &str = "https://eu.i.posthog.com";
pub const ANALYTICS_SOURCE_WINDOWS: &str = "resonant_windows";
pub const PLATFORM_WINDOWS: &str = "Windows";
pub const SDK_NAME: &str = "resonant-windows-rust";
pub const REDACTED_PLACEHOLDER: &str = "[Redacted]";

/// Resolves the runtime telemetry environment (`development`, `staging`, or `production`)
/// so dev/local traffic is isolated from release metrics (`#222`).
pub fn current_app_environment() -> &'static str {
    if let Ok(raw) = std::env::var("RESONANT_APP_ENVIRONMENT") {
        match raw.trim().to_ascii_lowercase().as_str() {
            "development" | "dev" | "local" => return "development",
            "staging" | "stage" | "preview" => return "staging",
            "production" | "prod" | "release" => return "production",
            _ => {}
        }
    }
    if cfg!(debug_assertions) {
        "development"
    } else {
        "production"
    }
}

const MAX_PROPERTIES: usize = 80;
const MAX_DICTATION_QUALITY_PROPERTIES: usize = 128;
const MAX_ARRAY_ITEMS: usize = 80;
const MAX_DEPTH: usize = 5;
const DEFAULT_STRING_LIMIT: usize = 512;
const BATCH_MAX_EVENTS: usize = 10;
const BATCH_FLUSH_INTERVAL: Duration = Duration::from_secs(30);
const INSIGHTS_VIEW_DEBOUNCE: Duration = Duration::from_secs(60);

const SENSITIVE_KEYS: &[&str] = &[
    "action_item",
    "action_items",
    "answer",
    "attendee_email",
    "attendee_name",
    "audio_path",
    "body",
    "bookmark_label",
    "browser_url",
    "calendar_title",
    "cleaned_text",
    "clipboard_text",
    "command_text",
    "conferencing_url",
    "content",
    "description",
    "device_name",
    "dictated_text",
    "dictation_text",
    "edited_text",
    "enhanced_notes",
    "error_description",
    "error_message",
    "event_title",
    "file_path",
    "final_text",
    "heard_text",
    "input_value",
    "live_notes",
    "meeting_notes",
    "meeting_summary",
    "meeting_title",
    "meeting_transcript",
    "memo_body",
    "memo_text",
    "memo_title",
    "memo_transcript",
    "message",
    "mic_name",
    "note_body",
    "note_text",
    "note_title",
    "notes",
    "organizer",
    "page_title",
    "pasted_text",
    "post_meeting_notes",
    "prompt",
    "question",
    "raw_transcript",
    "reply_text",
    "search_query",
    "selected_text",
    "selectedtext",
    "snippet",
    "speaker_name",
    "spoken",
    "spoken_text",
    "summary",
    "surrounding_text",
    "text",
    "title",
    "transcript",
    "transcript_excerpt",
    "transcription",
    "typed_text",
    "url",
    "user_email",
    "user_notes",
    "utterance",
    "utterance_text",
    "vault_content",
    "window_title",
    "written",
];

const SENSITIVE_KEY_FRAGMENTS: &[&str] = &[
    "raw_transcript",
    "selected_text",
    "typed_text",
    "dictated_text",
    "dictation_text",
    "memo_text",
    "memo_title",
    "memo_transcript",
    "meeting_title",
    "meeting_notes",
    "meeting_summary",
    "meeting_transcript",
    "enhanced_notes",
    "user_notes",
    "post_meeting_notes",
    "utterance_text",
    "surrounding_text",
    "window_title",
    "error_message",
    "audio_path",
    "vault_content",
    "clipboard_text",
    "search_query",
];

const AGGREGATE_BASE_KEYS: &[&str] = &[
    "analytics_source",
    "app_environment",
    "platform",
    "platform_family",
    "$lib",
    "$lib_version",
    "auth_state",
    "is_logged_in",
    "first_seen_app_version",
    "app_version",
    "build_number",
    "launch_number",
    "days_since_install",
    "total_words",
    "total_dictations",
    "os_family",
    "arch",
];

const ORDINARY_BASE_KEYS: &[&str] = &[
    "analytics_source",
    "app_environment",
    "platform",
    "platform_family",
    "$lib",
    "$lib_version",
    "install_id",
    "auth_state",
    "is_logged_in",
    "first_seen_app_version",
    "app_version",
    "build_number",
    "launch_number",
    "days_since_install",
    "total_words",
    "total_dictations",
    "os_family",
    "arch",
];

const DICTATION_QUALITY_EXTRA_KEYS: &[&str] = &[
    "schema_version",
    "pipeline_name",
    "measurement_point",
    "delivery_status",
    "mode",
    "model_family",
    "target_profile",
    "surface_kind",
    "paste_delivery_mode",
    "auto_paste_enabled",
    "auto_send_enabled",
    "copy_to_clipboard_enabled",
    "cloud_processing_enabled",
    "low_latency_mode",
    "selection_transform_used",
    "cleanup_status",
    "cleanup_attempted",
    "transform_status",
    "transform_attempted",
    "readback_status",
    "quality_evaluable",
    "readback_evaluable",
    "accepted_readback",
    "corrected_readback",
    "zero_edit_proxy",
    "pasted_length_bucket",
    "total_ms",
    "transcription_ms",
    "post_process_ms",
    "cloud_cleanup_ms",
    "paste_ms",
];

const MODEL_PREPARE_EXTRA_KEYS: &[&str] = &[
    "schema_version",
    "model_family",
    "source",
    "phase",
    "download_required",
    "download_performed",
    "duration_ms",
    "download_retry_count",
    "recovery_used",
    "error_kind",
];

const ONBOARDING_EXTRA_KEYS: &[&str] = &[
    "schema_version",
    "session_type",
    "initial_step",
    "step",
    "step_id",
    "last_step_id",
    "duration_ms",
    "total_duration_ms",
    "outcome",
    "skip_reason",
    "failed_attempts",
    "total_dictations",
    "trigger_key",
    "mcp_auto_enabled",
    "mcp_opted_out",
    "mcp_detected_clients",
];

const DICTATION_STARTED_EXTRA_KEYS: &[&str] =
    &["mode", "model_family", "hotkey_mode", "mic_fallback"];

const DICTATION_COMPLETED_EXTRA_KEYS: &[&str] = &[
    "mode",
    "model_family",
    "auto_paste_enabled",
    "auto_send_enabled",
    "auto_pasted",
    "auto_sent",
    "copy_to_clipboard_enabled",
    "copied_to_clipboard",
    "paste_delivery_mode",
    "paste_method_used",
    "selection_transform_used",
    "ai_cleanup_used",
    "ai_engine",
    "duration_ms",
    "duration_seconds",
    "word_count",
    "pasted_length_bucket",
    "total_ms",
    "transcription_ms",
    "post_process_ms",
    "cleanup_ms",
    "paste_ms",
    "is_first_dictation",
    "total_dictations_lifetime",
    "self_targeted",
];

const DICTATION_ERROR_EXTRA_KEYS: &[&str] = &["stage", "error_kind", "model_family", "mode"];
const DICTATION_AUDIO_UNRECOGNIZED_EXTRA_KEYS: &[&str] = &["duration_ms", "model_family", "mode"];
const DICTATION_DELIVERY_EXTRA_KEYS: &[&str] = &[
    "paste_delivery_mode",
    "paste_method_used",
    "auto_send_enabled",
    "copy_to_clipboard_enabled",
    "copied_fallback",
    "word_count",
    "mode",
    "model_family",
];

const MEMO_SAVED_EXTRA_KEYS: &[&str] = &[
    "duration_ms",
    "duration_seconds",
    "word_count",
    "save_audio_enabled",
    "transcription_ms",
    "model_family",
];
const MEMO_ERROR_EXTRA_KEYS: &[&str] = &["stage", "error_kind", "model_family"];

const MEETING_STARTED_EXTRA_KEYS: &[&str] = &[
    "app_name",
    "app_category",
    "capture_mode",
    "backend",
    "is_calendar_backed",
    "room_mode",
];
const MEETING_COMPLETED_EXTRA_KEYS: &[&str] = &[
    "app_name",
    "duration_seconds",
    "word_count",
    "has_notes",
    "summarization_enabled",
    "backend",
    "speaker_count",
    "utterance_count",
    "used_diarizer",
    "transcription_ms",
    "summary_ms",
    "has_audio",
    "room_mode",
];
const MEETING_ERROR_EXTRA_KEYS: &[&str] = &["phase", "error_kind", "backend"];
const MEETING_SUMMARY_EXTRA_KEYS: &[&str] = &[
    "duration_seconds",
    "word_count",
    "summary_length",
    "engine",
    "latency_ms",
    "action_item_count",
];
const MEETING_AUDIO_HEALTH_EXTRA_KEYS: &[&str] = &["health_kind"];
const UI_FEATURE_USED_EXTRA_KEYS: &[&str] = &["feature", "action", "surface"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PostHogConfig {
    pub api_key: String,
    pub host: String,
}

impl PostHogConfig {
    /// Resolves PostHog configuration from runtime env or compile-time env.
    ///
    /// Returns `None` in unit tests (`cfg!(test)`), when `RESONANT_DISABLE_ANALYTICS`
    /// is set, or when no API key is configured.
    pub fn from_env() -> Option<Self> {
        if cfg!(test) {
            return None;
        }
        Self::from_lookup(|key| std::env::var(key).ok())
    }

    pub fn from_lookup<F>(mut get_env: F) -> Option<Self>
    where
        F: FnMut(&str) -> Option<String>,
    {
        if let Some(disabled) = get_env("RESONANT_DISABLE_ANALYTICS") {
            let norm = disabled.trim().to_ascii_lowercase();
            if matches!(norm.as_str(), "1" | "true" | "yes") {
                return None;
            }
        }

        let runtime_key = get_env("RESONANT_POSTHOG_API_KEY")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let compile_key = option_env!("RESONANT_POSTHOG_API_KEY")
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let api_key = runtime_key.or(compile_key)?;

        let runtime_host = get_env("RESONANT_POSTHOG_HOST")
            .map(|s| s.trim().trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty());
        let compile_host = option_env!("RESONANT_POSTHOG_HOST")
            .map(str::trim)
            .map(|s| s.trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty());
        let host = runtime_host
            .or(compile_host)
            .unwrap_or_else(|| DEFAULT_POSTHOG_HOST.to_string());

        Some(Self { api_key, host })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedAnalyticsState {
    install_id: String,
    anonymous_id: String,
    identified_user_id: Option<String>,
    install_date: String,
    first_seen_app_version: String,
    last_launched_version: Option<String>,
    last_active_date: Option<String>,
    launch_count: u64,
    total_dictations: u64,
    total_words: u64,
    #[serde(default = "default_true")]
    last_session_clean_exit: bool,
}

fn default_true() -> bool {
    true
}

impl PersistedAnalyticsState {
    fn new(today: &str, app_version: &str) -> Self {
        Self {
            install_id: Uuid::new_v4().to_string().to_lowercase(),
            anonymous_id: Uuid::new_v4().to_string().to_lowercase(),
            identified_user_id: None,
            install_date: today.to_string(),
            first_seen_app_version: app_version.to_string(),
            last_launched_version: None,
            last_active_date: None,
            launch_count: 0,
            total_dictations: 0,
            total_words: 0,
            last_session_clean_exit: true,
        }
    }

    fn load_or_init(path: &Path, today: &str, app_version: &str) -> Self {
        if let Ok(bytes) = std::fs::read(path) {
            if let Ok(mut parsed) = serde_json::from_slice::<Self>(&bytes) {
                if parsed.install_id.trim().is_empty() {
                    parsed.install_id = Uuid::new_v4().to_string().to_lowercase();
                }
                if parsed.anonymous_id.trim().is_empty() {
                    parsed.anonymous_id = Uuid::new_v4().to_string().to_lowercase();
                }
                if parsed.install_date.trim().is_empty() {
                    parsed.install_date = today.to_string();
                }
                if parsed.first_seen_app_version.trim().is_empty() {
                    parsed.first_seen_app_version = app_version.to_string();
                }
                return parsed;
            }
        }
        let fresh = Self::new(today, app_version);
        fresh.save(path);
        fresh
    }

    fn save(&self, path: &Path) {
        if let Ok(bytes) = serde_json::to_vec_pretty(self) {
            if let Err(err) = atomic_write(path, &bytes) {
                warn!(error = %err, "Failed persisting Windows analytics state");
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchSessionContext {
    pub is_first_launch: bool,
    pub is_new_day: bool,
    pub days_since_install: Option<i64>,
    pub launch_number: u64,
    pub updated_from_version: Option<String>,
    pub previous_session_unclean_exit: bool,
}

struct RuntimeState {
    analytics_enabled: bool,
    extended_telemetry_enabled: bool,
    hipaa_mode: bool,
    beta_tester: bool,
    session_started_at: Option<Instant>,
    session_dictation_count: u64,
    last_insights_tracked_at: Option<Instant>,
    worker_tx: Option<mpsc::Sender<WorkerCmd>>,
}

enum WorkerCmd {
    Enqueue(Value),
    Flush(std_mpsc::Sender<()>),
    Shutdown(std_mpsc::Sender<()>),
}

pub struct AnalyticsManager {
    config: Option<PostHogConfig>,
    state_path: PathBuf,
    app_version: String,
    build_number: String,
    persisted: Mutex<PersistedAnalyticsState>,
    runtime: Mutex<RuntimeState>,
    tokio_rt: tokio::runtime::Handle,
}

impl AnalyticsManager {
    pub fn new(data_root: &Path, tokio_rt: tokio::runtime::Handle) -> Arc<Self> {
        Self::with_config(data_root, PostHogConfig::from_env(), tokio_rt)
    }

    pub fn new_for_testing(
        data_root: &Path,
        config: Option<PostHogConfig>,
        tokio_rt: tokio::runtime::Handle,
    ) -> Arc<Self> {
        Self::with_config(data_root, config, tokio_rt)
    }

    fn with_config(
        data_root: &Path,
        config: Option<PostHogConfig>,
        tokio_rt: tokio::runtime::Handle,
    ) -> Arc<Self> {
        let state_path = data_root.join("analytics_state.json");
        let app_version = env!("CARGO_PKG_VERSION").to_string();
        let build_number = option_env!("RESONANT_BUILD_NUMBER")
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("1")
            .to_string();
        let today = Utc::now().format("%Y-%m-%d").to_string();
        let persisted = PersistedAnalyticsState::load_or_init(&state_path, &today, &app_version);

        Arc::new(Self {
            config,
            state_path,
            app_version,
            build_number,
            persisted: Mutex::new(persisted),
            runtime: Mutex::new(RuntimeState {
                analytics_enabled: true,
                extended_telemetry_enabled: false,
                hipaa_mode: false,
                beta_tester: false,
                session_started_at: None,
                session_dictation_count: 0,
                last_insights_tracked_at: None,
                worker_tx: None,
            }),
            tokio_rt,
        })
    }

    pub fn is_configured(&self) -> bool {
        self.config.is_some()
    }

    pub fn is_telemetry_allowed(&self) -> bool {
        if self.config.is_none() {
            return false;
        }
        self.runtime
            .lock()
            .map(|r| r.analytics_enabled && !r.hipaa_mode)
            .unwrap_or(false)
    }

    pub fn is_extended_telemetry_allowed(&self) -> bool {
        if self.config.is_none() {
            return false;
        }
        self.runtime
            .lock()
            .map(|r| r.analytics_enabled && r.extended_telemetry_enabled && !r.hipaa_mode)
            .unwrap_or(false)
    }

    pub fn sync_extended_telemetry_state(&self, enabled: bool) {
        if let Ok(mut r) = self.runtime.lock() {
            r.extended_telemetry_enabled = enabled && r.analytics_enabled && !r.hipaa_mode;
        }
    }

    pub fn distinct_id(&self) -> Option<String> {
        if !self.is_telemetry_allowed() {
            return None;
        }
        let p = self.persisted.lock().ok()?;
        let active = p
            .identified_user_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| p.anonymous_id.clone());
        if active.is_empty() {
            None
        } else {
            Some(active)
        }
    }

    pub fn start_gui_session(
        self: &Arc<Self>,
        analytics_enabled: bool,
        hipaa_mode: bool,
        beta_tester: bool,
        user_id: Option<&str>,
        user_email: Option<&str>,
    ) -> LaunchSessionContext {
        let today = Utc::now().format("%Y-%m-%d").to_string();
        let ctx = {
            let mut p = self.persisted.lock().expect("analytics persisted lock poisoned");
            p.launch_count = p.launch_count.saturating_add(1);
            let prev_clean = p.last_session_clean_exit;
            p.last_session_clean_exit = false;
            let previous_session_unclean_exit = p.launch_count > 1 && !prev_clean;

            let is_new_day = p.last_active_date.as_deref() != Some(today.as_str());
            if is_new_day {
                p.last_active_date = Some(today.clone());
            }

            let updated_from_version = p
                .last_launched_version
                .as_ref()
                .filter(|prev| *prev != &self.app_version)
                .cloned();
            p.last_launched_version = Some(self.app_version.clone());

            let days_since_install = compute_days_since(&p.install_date, &today);
            let launch_number = p.launch_count;
            p.save(&self.state_path);

            LaunchSessionContext {
                is_first_launch: launch_number == 1,
                is_new_day,
                days_since_install,
                launch_number,
                updated_from_version,
                previous_session_unclean_exit,
            }
        };

        {
            let mut r = self.runtime.lock().expect("analytics runtime lock poisoned");
            r.analytics_enabled = analytics_enabled;
            r.hipaa_mode = hipaa_mode;
            r.beta_tester = beta_tester;
            r.session_started_at = Some(Instant::now());
            r.session_dictation_count = 0;
        }

        if let Some(cfg) = self.config.clone() {
            self.ensure_worker_started(cfg);
            if analytics_enabled && !hipaa_mode {
                if let Some(uid) = user_id.map(str::trim).filter(|s| !s.is_empty()) {
                    self.identify(uid, user_email);
                } else {
                    self.sync_beta_tester_person_property();
                }
            }
        } else {
            debug!("PostHog Windows analytics disabled (no RESONANT_POSTHOG_API_KEY configured)");
        }

        ctx
    }

    pub fn finish_gui_session(&self, was_recording: bool) {
        if let Ok(mut p) = self.persisted.lock() {
            p.last_session_clean_exit = true;
            p.save(&self.state_path);
        }

        let (session_duration_ms, dictation_count) = self
            .runtime
            .lock()
            .map(|r| {
                (
                    r.session_started_at
                        .map(|t| t.elapsed().as_millis() as u64),
                    r.session_dictation_count,
                )
            })
            .unwrap_or((None, 0));

        let mut props = Map::new();
        props.insert("was_recording".to_string(), json!(was_recording));
        props.insert("dictation_count".to_string(), json!(dictation_count));
        if let Some(ms) = session_duration_ms {
            props.insert("session_duration_ms".to_string(), json!(ms));
        }
        self.capture("app_quit", props);

        let tx_opt = self
            .runtime
            .lock()
            .ok()
            .and_then(|mut r| r.worker_tx.take());
        if let Some(tx) = tx_opt {
            let (done_tx, done_rx) = std_mpsc::channel();
            if tx.try_send(WorkerCmd::Shutdown(done_tx)).is_ok() {
                wait_for_worker_done(done_rx, Duration::from_secs(2));
            }
        }
    }

    pub fn flush_blocking(&self) {
        let tx_opt = self
            .runtime
            .lock()
            .ok()
            .and_then(|r| r.worker_tx.clone());
        if let Some(tx) = tx_opt {
            let (done_tx, done_rx) = std_mpsc::channel();
            if tx.try_send(WorkerCmd::Flush(done_tx)).is_ok() {
                wait_for_worker_done(done_rx, Duration::from_secs(3));
            }
        }
    }

    pub fn capture(&self, event: &str, properties: Map<String, Value>) {
        self.capture_internal(event, properties, false);
    }

    pub fn capture_allowing_disabled(&self, event: &str, properties: Map<String, Value>) {
        self.capture_internal(event, properties, true);
    }

    fn capture_internal(&self, event: &str, properties: Map<String, Value>, allow_when_disabled: bool) {
        if self.config.is_none() {
            return;
        }
        let (analytics_enabled, hipaa_mode) = match self.runtime.lock() {
            Ok(r) => (r.analytics_enabled, r.hipaa_mode),
            Err(_) => return,
        };
        if hipaa_mode {
            return;
        }
        if !analytics_enabled && !allow_when_disabled {
            return;
        }

        let (distinct_id, merged) = self.build_enriched_properties(properties);
        let sanitized = AnalyticsSanitizer::sanitize_properties(event, &merged);
        if AnalyticsSanitizer::should_drop_event(event, &sanitized) {
            return;
        }

        let envelope = json!({
            "event": event,
            "distinct_id": distinct_id,
            "properties": sanitized,
            "timestamp": Utc::now().to_rfc3339(),
        });
        self.enqueue_raw(envelope);
    }

    pub fn identify(&self, user_id: &str, email: Option<&str>) {
        let trimmed_uid = user_id.trim();
        if trimmed_uid.is_empty() || !self.is_telemetry_allowed() {
            return;
        }

        let (anon_id, beta_tester) = {
            let mut p = self.persisted.lock().expect("analytics persisted lock poisoned");
            p.identified_user_id = Some(trimmed_uid.to_string());
            p.save(&self.state_path);
            let beta = self
                .runtime
                .lock()
                .map(|r| r.beta_tester)
                .unwrap_or(false);
            (p.anonymous_id.clone(), beta)
        };

        let mut user_props = Map::new();
        user_props.insert("beta_tester".to_string(), json!(beta_tester));
        if let Some(em) = email.map(str::trim).filter(|s| !s.is_empty()) {
            user_props.insert("email".to_string(), json!(em));
        }

        let envelope = json!({
            "event": "$identify",
            "distinct_id": trimmed_uid,
            "properties": {
                "$anon_distinct_id": anon_id,
                "$set": user_props,
                "analytics_source": ANALYTICS_SOURCE_WINDOWS,
                "app_environment": current_app_environment(),
                "platform": PLATFORM_WINDOWS,
                "platform_family": PLATFORM_WINDOWS,
            },
            "timestamp": Utc::now().to_rfc3339(),
        });
        self.enqueue_raw(envelope);
    }

    pub fn reset_identity(&self) {
        if let Ok(mut p) = self.persisted.lock() {
            p.identified_user_id = None;
            p.anonymous_id = Uuid::new_v4().to_string().to_lowercase();
            p.save(&self.state_path);
        }
    }

    pub fn set_analytics_enabled(&self, enabled: bool) {
        let (previous, hipaa_mode) = {
            let mut r = self.runtime.lock().expect("analytics runtime lock poisoned");
            let prev = r.analytics_enabled;
            r.analytics_enabled = enabled;
            if !enabled {
                r.extended_telemetry_enabled = false;
            }
            (prev, r.hipaa_mode)
        };
        if self.config.is_none() || hipaa_mode || enabled == previous {
            return;
        }
        let mut props = Map::new();
        props.insert("enabled".to_string(), json!(enabled));
        self.capture_allowing_disabled("analytics_preference_changed", props);
        if !enabled {
            self.flush_blocking();
        }
    }

    pub fn set_extended_telemetry_enabled(&self, enabled: bool, source: &str) {
        let (previous, target, telemetry_allowed) = {
            let mut r = self.runtime.lock().expect("analytics runtime lock poisoned");
            let prev = r.extended_telemetry_enabled;
            let next = enabled && r.analytics_enabled && !r.hipaa_mode;
            r.extended_telemetry_enabled = next;
            (
                prev,
                next,
                self.config.is_some() && r.analytics_enabled && !r.hipaa_mode,
            )
        };
        if !telemetry_allowed || target == previous {
            return;
        }
        let mut props = Map::new();
        props.insert("enabled".to_string(), json!(target));
        props.insert("source".to_string(), json!(source));
        self.capture("extended_telemetry_preference_changed", props);
    }

    pub fn sync_hipaa_mode(&self, hipaa_mode: bool) {
        if let Ok(mut r) = self.runtime.lock() {
            r.hipaa_mode = hipaa_mode;
            if hipaa_mode {
                r.extended_telemetry_enabled = false;
            }
        }
    }

    pub fn set_beta_tester(&self, enabled: bool) {
        let changed = {
            let mut r = self.runtime.lock().expect("analytics runtime lock poisoned");
            let prev = r.beta_tester;
            r.beta_tester = enabled;
            prev != enabled
        };
        if !changed {
            return;
        }
        self.sync_beta_tester_person_property();
        let mut props = Map::new();
        props.insert("enabled".to_string(), json!(enabled));
        self.capture("beta_tester_toggled", props);
    }

    pub fn record_dictation_completed(&self, word_count: u64) -> (u64, bool) {
        if let Ok(mut r) = self.runtime.lock() {
            r.session_dictation_count = r.session_dictation_count.saturating_add(1);
        }
        if let Ok(mut p) = self.persisted.lock() {
            p.total_dictations = p.total_dictations.saturating_add(1);
            p.total_words = p.total_words.saturating_add(word_count);
            let total = p.total_dictations;
            p.save(&self.state_path);
            return (total, total == 1);
        }
        (0, false)
    }

    pub fn record_ui_feature_usage(&self, surface: &str, method: &str) {
        let Some((feature, action)) = AnalyticsSanitizer::feature_usage_descriptor(method) else {
            return;
        };
        if method == "insights.snapshot" {
            if let Ok(mut r) = self.runtime.lock() {
                let now = Instant::now();
                if r.last_insights_tracked_at
                    .is_some_and(|prev| now.duration_since(prev) < INSIGHTS_VIEW_DEBOUNCE)
                {
                    return;
                }
                r.last_insights_tracked_at = Some(now);
            }
        }
        let mut props = Map::new();
        props.insert("feature".to_string(), json!(feature));
        props.insert("action".to_string(), json!(action));
        props.insert("surface".to_string(), json!(surface));
        self.capture("ui_feature_used", props);
    }

    fn sync_beta_tester_person_property(&self) {
        if !self.is_telemetry_allowed() {
            return;
        }
        let beta_tester = self
            .runtime
            .lock()
            .map(|r| r.beta_tester)
            .unwrap_or(false);
        let distinct_id = match self.distinct_id() {
            Some(id) => id,
            None => return,
        };
        let envelope = json!({
            "event": "$set",
            "distinct_id": distinct_id,
            "properties": {
                "$set": { "beta_tester": beta_tester },
                "analytics_source": ANALYTICS_SOURCE_WINDOWS,
                "app_environment": current_app_environment(),
                "platform": PLATFORM_WINDOWS,
                "platform_family": PLATFORM_WINDOWS,
            },
            "timestamp": Utc::now().to_rfc3339(),
        });
        self.enqueue_raw(envelope);
    }

    fn build_enriched_properties(&self, overrides: Map<String, Value>) -> (String, Map<String, Value>) {
        let today = Utc::now().format("%Y-%m-%d").to_string();
        let extended_telemetry = self
            .runtime
            .lock()
            .map(|r| r.extended_telemetry_enabled && r.analytics_enabled && !r.hipaa_mode)
            .unwrap_or(false);
        let (distinct_id, mut base) = {
            let p = self.persisted.lock().expect("analytics persisted lock poisoned");
            let active_id = p
                .identified_user_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| p.anonymous_id.clone());
            let auth_state = if p
                .identified_user_id
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
            {
                "identified"
            } else {
                "anonymous"
            };
            let mut m = Map::new();
            m.insert("analytics_source".to_string(), json!(ANALYTICS_SOURCE_WINDOWS));
            m.insert("platform".to_string(), json!(PLATFORM_WINDOWS));
            m.insert("platform_family".to_string(), json!(PLATFORM_WINDOWS));
            m.insert("$lib".to_string(), json!(SDK_NAME));
            m.insert("$lib_version".to_string(), json!(self.app_version));
            m.insert("app_version".to_string(), json!(self.app_version));
            m.insert("build_number".to_string(), json!(self.build_number));
            m.insert(
                "first_seen_app_version".to_string(),
                json!(p.first_seen_app_version),
            );
            m.insert("install_id".to_string(), json!(p.install_id));
            m.insert("auth_state".to_string(), json!(auth_state));
            m.insert("is_logged_in".to_string(), json!(auth_state == "identified"));
            m.insert("total_words".to_string(), json!(p.total_words));
            m.insert("total_dictations".to_string(), json!(p.total_dictations));
            m.insert("launch_number".to_string(), json!(p.launch_count));
            m.insert(
                "extended_telemetry_enabled".to_string(),
                json!(extended_telemetry),
            );
            m.insert("os_family".to_string(), json!(PLATFORM_WINDOWS));
            m.insert("arch".to_string(), json!(std::env::consts::ARCH));
            m.insert(
                "app_environment".to_string(),
                json!(current_app_environment()),
            );
            if let Some(days) = compute_days_since(&p.install_date, &today) {
                m.insert("days_since_install".to_string(), json!(days));
            }
            (active_id, m)
        };

        for (k, v) in overrides {
            base.insert(k, v);
        }
        (distinct_id, base)
    }

    fn ensure_worker_started(&self, cfg: PostHogConfig) {
        let mut r = self.runtime.lock().expect("analytics runtime lock poisoned");
        if r.worker_tx.is_some() {
            return;
        }
        let (tx, rx) = mpsc::channel::<WorkerCmd>(256);
        r.worker_tx = Some(tx);
        self.tokio_rt.spawn(run_batch_worker(cfg, rx));
    }

    fn enqueue_raw(&self, envelope: Value) {
        let tx = self
            .runtime
            .lock()
            .ok()
            .and_then(|r| r.worker_tx.clone());
        if let Some(tx) = tx {
            if let Err(err) = tx.try_send(WorkerCmd::Enqueue(envelope)) {
                debug!(error = %err, "Dropping PostHog analytics event because queue is full or closed");
            }
        }
    }
}

async fn run_batch_worker(cfg: PostHogConfig, mut rx: mpsc::Receiver<WorkerCmd>) {
    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()
    {
        Ok(c) => c,
        Err(err) => {
            warn!(error = %err, "Failed building PostHog HTTP client");
            return;
        }
    };
    let endpoint = format!("{}/batch/", cfg.host.trim_end_matches('/'));
    let mut buffer: Vec<Value> = Vec::with_capacity(BATCH_MAX_EVENTS);
    let mut tick = tokio::time::interval(BATCH_FLUSH_INTERVAL);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            maybe_cmd = rx.recv() => {
                match maybe_cmd {
                    Some(WorkerCmd::Enqueue(ev)) => {
                        buffer.push(ev);
                        if buffer.len() >= BATCH_MAX_EVENTS {
                            send_batch(&client, &endpoint, &cfg.api_key, &mut buffer).await;
                        }
                    }
                    Some(WorkerCmd::Flush(ack)) => {
                        if !buffer.is_empty() {
                            send_batch(&client, &endpoint, &cfg.api_key, &mut buffer).await;
                        }
                        let _ = ack.send(());
                    }
                    Some(WorkerCmd::Shutdown(ack)) => {
                        while let Ok(cmd) = rx.try_recv() {
                            if let WorkerCmd::Enqueue(ev) = cmd {
                                buffer.push(ev);
                            }
                        }
                        if !buffer.is_empty() {
                            send_batch(&client, &endpoint, &cfg.api_key, &mut buffer).await;
                        }
                        let _ = ack.send(());
                        break;
                    }
                    None => {
                        if !buffer.is_empty() {
                            send_batch(&client, &endpoint, &cfg.api_key, &mut buffer).await;
                        }
                        break;
                    }
                }
            }
            _ = tick.tick() => {
                if !buffer.is_empty() {
                    send_batch(&client, &endpoint, &cfg.api_key, &mut buffer).await;
                }
            }
        }
    }
}

async fn send_batch(
    client: &reqwest::Client,
    endpoint: &str,
    api_key: &str,
    buffer: &mut Vec<Value>,
) {
    if buffer.is_empty() {
        return;
    }
    let batch = std::mem::take(buffer);
    let body = json!({
        "api_key": api_key,
        "batch": batch,
    });
    match client.post(endpoint).json(&body).send().await {
        Ok(resp) if !resp.status().is_success() => {
            debug!(status = %resp.status(), "PostHog batch upload returned non-2xx status");
        }
        Err(err) => {
            debug!(error = %err, "PostHog batch upload failed");
        }
        Ok(_) => {}
    }
}

fn wait_for_worker_done(done_rx: std_mpsc::Receiver<()>, timeout: Duration) {
    if tokio::runtime::Handle::try_current().is_ok() {
        let _ = tokio::task::block_in_place(|| done_rx.recv_timeout(timeout));
    } else {
        let _ = done_rx.recv_timeout(timeout);
    }
}

fn compute_days_since(install_date: &str, today: &str) -> Option<i64> {
    let start = NaiveDate::parse_from_str(install_date, "%Y-%m-%d").ok()?;
    let end = NaiveDate::parse_from_str(today, "%Y-%m-%d").ok()?;
    Some((end - start).num_days().max(0))
}

pub struct AnalyticsSanitizer;

impl AnalyticsSanitizer {
    pub fn allowed_property_keys(event_name: &str) -> Option<HashSet<&'static str>> {
        let keys: HashSet<&'static str> = match event_name {
            "dictation_quality_v1" => AGGREGATE_BASE_KEYS
                .iter()
                .chain(DICTATION_QUALITY_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "model_prepare_started" | "model_prepare_succeeded" | "model_prepare_failed" => {
                AGGREGATE_BASE_KEYS
                    .iter()
                    .chain(MODEL_PREPARE_EXTRA_KEYS.iter())
                    .copied()
                    .collect()
            }
            "onboarding_started"
            | "onboarding_step_viewed"
            | "onboarding_step_completed"
            | "onboarding_abandoned"
            | "onboarding_practice_resolved"
            | "onboarding_completed" => AGGREGATE_BASE_KEYS
                .iter()
                .chain(ONBOARDING_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "dictation_started" => ORDINARY_BASE_KEYS
                .iter()
                .chain(DICTATION_STARTED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "dictation_completed" | "first_dictation_completed" => ORDINARY_BASE_KEYS
                .iter()
                .chain(DICTATION_COMPLETED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "dictation_error" => ORDINARY_BASE_KEYS
                .iter()
                .chain(DICTATION_ERROR_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "dictation_audio_unrecognized" => ORDINARY_BASE_KEYS
                .iter()
                .chain(DICTATION_AUDIO_UNRECOGNIZED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "dictation_delivery_failed" | "dictation_delivery_recovered" => ORDINARY_BASE_KEYS
                .iter()
                .chain(DICTATION_DELIVERY_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "memo_saved" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEMO_SAVED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "memo_error" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEMO_ERROR_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "meeting_recording_started" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEETING_STARTED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "meeting_recording_completed" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEETING_COMPLETED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "meeting_recording_error" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEETING_ERROR_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "meeting_summary_generated" => ORDINARY_BASE_KEYS
                .iter()
                .chain(MEETING_SUMMARY_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            "meeting_system_audio_silent" | "meeting_system_audio_recovered" => {
                ORDINARY_BASE_KEYS
                    .iter()
                    .chain(MEETING_AUDIO_HEALTH_EXTRA_KEYS.iter())
                    .copied()
                    .collect()
            }
            "ui_feature_used" => ORDINARY_BASE_KEYS
                .iter()
                .chain(UI_FEATURE_USED_EXTRA_KEYS.iter())
                .copied()
                .collect(),
            _ => return None,
        };
        Some(keys)
    }

    pub fn property_limit(event_name: &str) -> usize {
        if event_name == "dictation_quality_v1" {
            MAX_DICTATION_QUALITY_PROPERTIES
        } else {
            MAX_PROPERTIES
        }
    }

    pub fn should_drop_event(event_name: &str, properties: &Map<String, Value>) -> bool {
        event_name == "cloud_processing_failed"
            && properties.get("error_kind").and_then(Value::as_str) == Some("cancelled")
    }

    pub fn sanitize_properties(
        event_name: &str,
        properties: &Map<String, Value>,
    ) -> Map<String, Value> {
        let filtered: Map<String, Value> = match Self::allowed_property_keys(event_name) {
            Some(allowed) => properties
                .iter()
                .filter(|(k, _)| allowed.contains(k.as_str()))
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
            None => properties.clone(),
        };
        Self::sanitize_map(&filtered, 0, Self::property_limit(event_name))
    }

    fn sanitize_map(
        map: &Map<String, Value>,
        depth: usize,
        limit: usize,
    ) -> Map<String, Value> {
        if depth > MAX_DEPTH {
            return Map::new();
        }
        let mut keys: Vec<&String> = map.keys().collect();
        keys.sort();
        let mut out = Map::new();
        for key in keys.into_iter().take(limit) {
            if let Some(val) = map.get(key) {
                out.insert(
                    key.clone(),
                    Self::sanitize_value(val, key, depth + 1),
                );
            }
        }
        out
    }

    fn sanitize_value(value: &Value, key: &str, depth: usize) -> Value {
        if Self::is_sensitive_key(key) {
            return Value::String(REDACTED_PLACEHOLDER.to_string());
        }
        match value {
            Value::Null | Value::Bool(_) | Value::Number(_) => value.clone(),
            Value::String(s) => Value::String(Self::capped(s.trim(), DEFAULT_STRING_LIMIT)),
            Value::Array(items) => {
                if depth > MAX_DEPTH {
                    return Value::Array(Vec::new());
                }
                Value::Array(
                    items
                        .iter()
                        .take(MAX_ARRAY_ITEMS)
                        .map(|item| Self::sanitize_value(item, key, depth + 1))
                        .collect(),
                )
            }
            Value::Object(obj) => {
                Value::Object(Self::sanitize_map(obj, depth + 1, MAX_PROPERTIES))
            }
        }
    }

    pub fn is_sensitive_key(key: &str) -> bool {
        let normalized = key.replace('-', "_").to_ascii_lowercase();
        if SENSITIVE_KEYS.contains(&normalized.as_str()) {
            return true;
        }
        SENSITIVE_KEY_FRAGMENTS
            .iter()
            .any(|frag| normalized.contains(frag))
    }

    fn capped(text: &str, limit: usize) -> String {
        let count = text.chars().count();
        if count <= limit {
            return text.to_string();
        }
        let prefix: String = text.chars().take(limit.saturating_sub(12)).collect();
        format!("{prefix} [truncated]")
    }

    pub fn classify_model_family(model_id: &str) -> &'static str {
        let normalized = model_id.to_ascii_lowercase();
        if normalized.contains("parakeet") || normalized.contains("fluid") {
            "parakeet"
        } else if normalized.contains("qwen") {
            "qwen3"
        } else if normalized.contains("cohere") {
            "cohere"
        } else {
            "other"
        }
    }

    pub fn length_bucket(char_len: usize) -> &'static str {
        match char_len {
            0 => "0",
            1..=40 => "1-40",
            41..=120 => "41-120",
            121..=400 => "121-400",
            401..=1000 => "401-1000",
            _ => "1000+",
        }
    }

    pub fn classify_dictation_error_kind(message: &str) -> &'static str {
        let lower = message.trim().to_ascii_lowercase();
        if lower.contains("cancel") {
            "cancelled"
        } else if lower.contains("not downloaded") || lower.contains("model") && lower.contains("missing") {
            "model_not_downloaded"
        } else if lower.contains("timeout") || lower.contains("timed out") {
            "timeout"
        } else if lower.contains("microphone") || lower.contains("wasapi") || lower.contains("audio device") || lower.contains("capture") {
            "audio_capture_error"
        } else if lower.contains("transcrib") || lower.contains("onnx") || lower.contains("stt") {
            "transcription_failed"
        } else if lower.contains("sqlite") || lower.contains("save") || lower.contains("disk") {
            "storage_failed"
        } else {
            "unknown"
        }
    }

    pub fn classify_meeting_error_kind(message: &str) -> &'static str {
        let lower = message.trim().to_ascii_lowercase();
        if lower.contains("cancel") {
            "cancelled"
        } else if lower.contains("permission") || lower.contains("denied") || lower.contains("unauthorized") {
            "permission_denied"
        } else if lower.contains("loopback") || lower.contains("system audio") {
            "system_audio_failed"
        } else if lower.contains("microphone") || lower.contains("wasapi") || lower.contains("audio device") {
            "audio_device_error"
        } else if lower.contains("not downloaded") || (lower.contains("model") && lower.contains("download")) {
            "model_unavailable"
        } else if lower.contains("transcrib") || lower.contains("diariz") {
            "transcription_failed"
        } else if lower.contains("save") || lower.contains("sqlite") || lower.contains("disk") || lower.contains("write") {
            "storage_failed"
        } else {
            "unknown"
        }
    }

    pub fn classify_model_error_kind(message: &str) -> &'static str {
        let lower = message.trim().to_ascii_lowercase();
        if lower.contains("cancel") {
            "cancelled"
        } else if lower.contains("timeout") || lower.contains("timed out") {
            "network_timed_out"
        } else if lower.contains("offline") || lower.contains("dns") || lower.contains("connection") {
            "network_error"
        } else if lower.contains("disk") || lower.contains("space") || lower.contains("no space") {
            "insufficient_disk"
        } else if lower.contains("sha") || lower.contains("checksum") || lower.contains("corrupt") || lower.contains("incomplete") {
            "incomplete_download"
        } else if lower.contains("http") || lower.contains("status") || lower.contains("download") {
            "download_failed"
        } else if lower.contains("load") || lower.contains("onnx") || lower.contains("directml") {
            "load_failed"
        } else {
            "unknown"
        }
    }

    pub fn normalize_meeting_app_name(raw: Option<&str>, room_mode: bool) -> &'static str {
        if room_mode {
            return "Room";
        }
        let Some(name) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return "Manual";
        };
        let lower = name.to_ascii_lowercase();
        if lower.contains("zoom") {
            "Zoom"
        } else if lower.contains("teams") {
            "Microsoft Teams"
        } else if lower.contains("meet") {
            "Google Meet"
        } else if lower.contains("webex") {
            "Webex"
        } else if lower.contains("discord") {
            "Discord"
        } else if lower.contains("slack") {
            "Slack"
        } else if lower.contains("chrome") || lower.contains("edge") || lower.contains("firefox") || lower.contains("brave") || lower.contains("arc") {
            "Browser"
        } else {
            "Other"
        }
    }

    pub fn feature_usage_descriptor(method: &str) -> Option<(&'static str, &'static str)> {
        let pair = match method {
            "vault.reveal" => ("vault", "reveal"),
            "vault.revealArchive" => ("vault", "reveal_archive"),
            "workspace.clear" => ("vault", "clear_workspace"),
            "insights.snapshot" => ("insights", "view"),
            "item.copy" => ("feed", "copy_item"),
            "item.delete" => ("feed", "delete_item"),
            "memo.record" => ("memo", "record"),
            "memo.stop" => ("memo", "stop"),
            "meetings.detail" => ("meetings", "open_detail"),
            "meetings.toggleActionItem" => ("meetings", "toggle_action_item"),
            "meetings.regenerateNotes" => ("meetings", "regenerate_notes"),
            "meetings.ask" => ("meetings", "ask"),
            "meetings.importAudio" => ("meetings", "import_audio"),
            "meetings.revealFile" => ("meetings", "reveal_file"),
            "meetings.bookmark" => ("meetings", "bookmark"),
            "meetings.startRoom" => ("meetings", "start_room"),
            "meetings.joinAndRecord" => ("meetings", "join_and_record"),
            "meetings.record" => ("meetings", "record"),
            "meetings.setEventHidden" => ("meetings", "hide_calendar_event"),
            "org.createFolder" => ("organization", "create_folder"),
            "org.addToFolder" => ("organization", "add_to_folder"),
            "org.setTags" => ("organization", "set_tags"),
            "org.autoTag" => ("organization", "auto_tag"),
            "org.addRule" => ("organization", "add_rule"),
            "org.mergeCompanies" => ("organization", "merge_companies"),
            "org.mergePeople" => ("organization", "merge_people"),
            "org.undoMergePeople" => ("organization", "undo_merge_people"),
            "org.unmergePersonAlias" => ("organization", "unmerge_person_alias"),
            "org.dismissPersonMerge" => ("organization", "dismiss_person_merge"),
            "mcp.setEnabled" => ("mcp", "toggle"),
            "mcp.register" => ("mcp", "register_client"),
            "appleNotes.configure" => ("apple_notes", "configure"),
            "appleNotes.syncAll" => ("apple_notes", "sync_all"),
            "localSync.setEnabled" => ("local_sync", "toggle"),
            "localSync.startPairing" => ("local_sync", "start_pairing"),
            "models.selectDictation" => ("models", "select_dictation"),
            "models.downloadDictation" => ("models", "download_dictation"),
            "models.selectMeeting" => ("models", "select_meeting"),
            "models.downloadMeeting" => ("models", "download_meeting"),
            "ai.update" => ("ai_processing", "update_config"),
            "dictionary.add" => ("vocabulary", "add_term"),
            "smartLinks.add" => ("smart_links", "add"),
            "settings.update" => ("settings", "update"),
            "backup.exportLocal" => ("backup", "export"),
            "backup.importLocal" => ("backup", "import"),
            "import.run" => ("import", "run"),
            "support.submit" => ("support", "submit"),
            _ => return None,
        };
        Some(pair)
    }
}

pub fn build_props<I, K>(pairs: I) -> Map<String, Value>
where
    I: IntoIterator<Item = (K, Value)>,
    K: Into<String>,
{
    pairs.into_iter().map(|(k, v)| (k.into(), v)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn sanitizer_redacts_dictation_meeting_and_memo_content() {
        let input = build_props([
            ("dictation_text", json!("SECRET_DICTATION")),
            ("final_text", json!("SECRET_FINAL")),
            ("cleaned_text", json!("SECRET_CLEANED")),
            ("raw_transcript", json!("SECRET_RAW")),
            ("meeting_title", json!("SECRET_MEETING_TITLE")),
            ("meeting_transcript", json!("SECRET_TRANSCRIPT")),
            ("enhanced_notes", json!("SECRET_NOTES")),
            ("user_notes", json!("SECRET_USER_NOTES")),
            ("memo_title", json!("SECRET_MEMO_TITLE")),
            ("memo_body", json!("SECRET_MEMO_BODY")),
            ("error_message", json!("SECRET_ERR_MSG")),
            ("window_title", json!("SECRET_WINDOW_TITLE")),
            ("conferencing_url", json!("https://zoom.us/j/secret")),
            ("audio_path", json!("C:\\Users\\Alice\\audio.wav")),
            ("device_name", json!("Alice AirPods")),
            ("mic_name", json!("Alice Mic")),
            ("has_conferencing_url", json!(true)),
            ("word_count", json!(42)),
            ("duration_seconds", json!(14.2)),
            ("has_notes", json!(true)),
            ("error_kind", json!("transcription_failed")),
        ]);

        let sanitized = AnalyticsSanitizer::sanitize_properties("custom_event", &input);
        for key in [
            "dictation_text",
            "final_text",
            "cleaned_text",
            "raw_transcript",
            "meeting_title",
            "meeting_transcript",
            "enhanced_notes",
            "user_notes",
            "memo_title",
            "memo_body",
            "error_message",
            "window_title",
            "conferencing_url",
            "audio_path",
            "device_name",
            "mic_name",
        ] {
            assert_eq!(
                sanitized.get(key).and_then(Value::as_str),
                Some(REDACTED_PLACEHOLDER),
                "expected {key} to be redacted"
            );
        }
        assert_eq!(sanitized.get("word_count").and_then(Value::as_i64), Some(42));
        assert_eq!(
            sanitized.get("duration_seconds").and_then(Value::as_f64),
            Some(14.2)
        );
        assert_eq!(sanitized.get("has_notes").and_then(Value::as_bool), Some(true));
        assert_eq!(
            sanitized.get("has_conferencing_url").and_then(Value::as_bool),
            Some(true)
        );
        assert_eq!(
            sanitized.get("error_kind").and_then(Value::as_str),
            Some("transcription_failed")
        );
        let serialized = serde_json::to_string(&sanitized).unwrap();
        assert!(!serialized.contains("SECRET_"));
    }

    #[test]
    fn closed_allowlists_drop_install_id_and_unknown_text_fields() {
        for event in [
            "dictation_quality_v1",
            "model_prepare_started",
            "model_prepare_succeeded",
            "model_prepare_failed",
            "onboarding_started",
            "onboarding_step_viewed",
            "onboarding_completed",
        ] {
            let input = build_props([
                ("analytics_source", json!(ANALYTICS_SOURCE_WINDOWS)),
                ("platform", json!(PLATFORM_WINDOWS)),
                ("platform_family", json!(PLATFORM_WINDOWS)),
                ("schema_version", json!(1)),
                ("install_id", json!("SENTINEL_INSTALL_ID")),
                ("dictation_text", json!("SENTINEL_DICTATION_TEXT")),
                ("meeting_transcript", json!("SENTINEL_MEETING_TRANSCRIPT")),
                ("memo_body", json!("SENTINEL_MEMO_BODY")),
                ("unexpected_extra", json!("SENTINEL_EXTRA")),
            ]);
            let sanitized = AnalyticsSanitizer::sanitize_properties(event, &input);
            assert!(
                !sanitized.contains_key("install_id"),
                "{event} must strip install_id"
            );
            assert!(!sanitized.contains_key("dictation_text"));
            assert!(!sanitized.contains_key("meeting_transcript"));
            assert!(!sanitized.contains_key("memo_body"));
            assert!(!sanitized.contains_key("unexpected_extra"));
            assert_eq!(
                sanitized.get("analytics_source").and_then(Value::as_str),
                Some(ANALYTICS_SOURCE_WINDOWS)
            );
        }
    }

    #[test]
    fn ordinary_closed_schemas_drop_raw_content_while_preserving_metrics() {
        let dict = AnalyticsSanitizer::sanitize_properties(
            "dictation_completed",
            &build_props([
                ("analytics_source", json!(ANALYTICS_SOURCE_WINDOWS)),
                ("app_environment", json!(current_app_environment())),
                ("install_id", json!("inst-1")),
                ("word_count", json!(18)),
                ("total_ms", json!(450)),
                ("text", json!("SECRET_TEXT")),
                ("meeting_title", json!("SECRET_TITLE")),
                ("memo_text", json!("SECRET_MEMO")),
            ]),
        );
        assert_eq!(dict.get("install_id").and_then(Value::as_str), Some("inst-1"));
        assert_eq!(
            dict.get("app_environment").and_then(Value::as_str),
            Some(current_app_environment())
        );

        let qual = AnalyticsSanitizer::sanitize_properties(
            "dictation_quality_v1",
            &build_props([
                ("analytics_source", json!(ANALYTICS_SOURCE_WINDOWS)),
                ("app_environment", json!(current_app_environment())),
                ("schema_version", json!(4)),
            ]),
        );
        assert_eq!(
            qual.get("app_environment").and_then(Value::as_str),
            Some(current_app_environment())
        );
        assert_eq!(dict.get("word_count").and_then(Value::as_i64), Some(18));
        assert!(!dict.contains_key("text"));
        assert!(!dict.contains_key("meeting_title"));
        assert!(!dict.contains_key("memo_text"));

        let meeting = AnalyticsSanitizer::sanitize_properties(
            "meeting_recording_completed",
            &build_props([
                ("duration_seconds", json!(300.0)),
                ("word_count", json!(500)),
                ("has_notes", json!(true)),
                ("transcript", json!("SECRET_MEETING_TRANSCRIPT")),
                ("title", json!("SECRET_MEETING_TITLE")),
            ]),
        );
        assert_eq!(meeting.get("word_count").and_then(Value::as_i64), Some(500));
        assert!(!meeting.contains_key("transcript"));
        assert!(!meeting.contains_key("title"));
    }

    #[test]
    fn config_lookup_respects_disable_flag_and_strips_trailing_slash() {
        let env_disabled: HashMap<&str, &str> = HashMap::from([
            ("RESONANT_POSTHOG_API_KEY", "phc_test_key"),
            ("RESONANT_DISABLE_ANALYTICS", "true"),
        ]);
        assert!(PostHogConfig::from_lookup(|k| env_disabled.get(k).map(|s| s.to_string())).is_none());

        let env_enabled: HashMap<&str, &str> = HashMap::from([
            ("RESONANT_POSTHOG_API_KEY", "phc_test_key"),
            ("RESONANT_POSTHOG_HOST", "https://eu.i.posthog.com/"),
        ]);
        let cfg = PostHogConfig::from_lookup(|k| env_enabled.get(k).map(|s| s.to_string())).unwrap();
        assert_eq!(cfg.api_key, "phc_test_key");
        assert_eq!(cfg.host, "https://eu.i.posthog.com");
    }

    async fn spawn_mock_posthog(captured: Arc<Mutex<Vec<Value>>>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let captured = Arc::clone(&captured);
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 4096];
                    loop {
                        match sock.read(&mut tmp).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                buf.extend_from_slice(&tmp[..n]);
                                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                                    let head = String::from_utf8_lossy(&buf[..pos]);
                                    let content_len = head
                                        .lines()
                                        .find_map(|line| {
                                            let lower = line.to_ascii_lowercase();
                                            lower
                                                .strip_prefix("content-length:")
                                                .and_then(|v| v.trim().parse::<usize>().ok())
                                        })
                                        .unwrap_or(0);
                                    if buf.len() >= pos + 4 + content_len {
                                        let body = &buf[pos + 4..pos + 4 + content_len];
                                        if let Ok(val) = serde_json::from_slice::<Value>(body) {
                                            captured.lock().unwrap().push(val);
                                        }
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"status\":\"ok\"}";
                    let _ = sock.write_all(resp.as_bytes()).await;
                });
            }
        });
        format!("http://{addr}")
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn batches_and_enforces_hipaa_and_analytics_opt_out_and_unclean_exit() {
        let tmp = tempfile::tempdir().unwrap();
        let captured = Arc::new(Mutex::new(Vec::new()));
        let host = spawn_mock_posthog(Arc::clone(&captured)).await;
        let cfg = Some(PostHogConfig {
            api_key: "phc_test_key".to_string(),
            host,
        });

        let mgr = AnalyticsManager::new_for_testing(
            tmp.path(),
            cfg.clone(),
            tokio::runtime::Handle::current(),
        );
        let ctx1 = mgr.start_gui_session(true, false, false, None, None);
        assert!(ctx1.is_first_launch);
        assert!(!ctx1.previous_session_unclean_exit);

        mgr.capture(
            "dictation_completed",
            build_props([
                ("word_count", json!(12)),
                ("dictation_text", json!("NEVER_SEND_THIS_TEXT")),
            ]),
        );

        // Toggle HIPAA mode on: events must be dropped completely.
        mgr.sync_hipaa_mode(true);
        mgr.capture("memo_saved", build_props([("word_count", json!(99))]));
        mgr.capture_allowing_disabled("analytics_preference_changed", build_props([("enabled", json!(true))]));

        // Toggle HIPAA off, then opt out of analytics: normal captures dropped.
        mgr.sync_hipaa_mode(false);
        mgr.set_analytics_enabled(false);
        mgr.capture("memo_saved", build_props([("word_count", json!(88))]));
        mgr.set_analytics_enabled(true);
        mgr.identify("user_42", Some("user@example.com"));
        mgr.finish_gui_session(false);

        let batches = captured.lock().unwrap().clone();
        let events: Vec<&Value> = batches
            .iter()
            .filter_map(|b| b.get("batch").and_then(Value::as_array))
            .flatten()
            .collect();

        assert!(events.iter().any(|e| e["event"] == "dictation_completed"));
        assert!(events.iter().any(|e| e["event"] == "$identify" && e["distinct_id"] == "user_42"));
        assert!(events.iter().any(|e| e["event"] == "app_quit"));
        assert!(
            !events.iter().any(|e| e["event"] == "memo_saved"),
            "events captured under HIPAA or opt-out must not be sent"
        );
        let full_dump = serde_json::to_string(&events).unwrap();
        assert!(!full_dump.contains("NEVER_SEND_THIS_TEXT"));

        // Simulate an unclean second session (starts GUI, never calls finish_gui_session).
        let mgr2 = AnalyticsManager::new_for_testing(
            tmp.path(),
            cfg.clone(),
            tokio::runtime::Handle::current(),
        );
        let ctx2 = mgr2.start_gui_session(true, false, false, None, None);
        assert!(!ctx2.is_first_launch);
        assert!(!ctx2.previous_session_unclean_exit);
        drop(mgr2);

        // Next launch must detect previous_session_unclean_exit == true.
        let mgr3 = AnalyticsManager::new_for_testing(
            tmp.path(),
            cfg,
            tokio::runtime::Handle::current(),
        );
        let ctx3 = mgr3.start_gui_session(true, false, false, None, None);
        assert!(ctx3.previous_session_unclean_exit);
        mgr3.finish_gui_session(false);
    }
}
