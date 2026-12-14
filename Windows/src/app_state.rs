use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tracing::{info, warn};
use uuid::Uuid;

use crate::ai::{
    AIBYOKProvider, AIEngineConfig, AIEngineService, AIProcessingMode, AITaskKind,
    AuthEnvironmentConfig, ConvexClient, LocalAIProviderPreset,
};
use crate::analytics::{build_props, AnalyticsManager, AnalyticsSanitizer};
use crate::api::http_server::{start_local_api_server, LocalApiConfig, LocalApiHandle};
use crate::api::mcp_manager::MCPManager;
use crate::api::mcp_tunnel::{
    RemoteMCPManager, RemoteMCPMode, RemoteMCPStatusDTO, RemoteMCPSyncConfig,
};
use crate::archive::ArchiveWriter;
use crate::audio::{
    enumerate_capture_devices, play_cue, resolve_microphone_routing, toggle_media_play_pause,
    AudioCaptureSession, AudioCueKind, AudioInputDevice, CaptureConfig, CaptureLevelSnapshot,
    LoopbackConfig, MeetingLevels, MeetingLoopbackSession, MicLevelMonitor, MicrophoneRoutingResult,
    MicrophoneSelection, SystemAudioDucker,
};
use crate::commands::pairing::{CommandCallbackCoordinator, CommandPairingPayload};
use crate::commands::stream::{normalize_step_note, CommandStreamEvent};
use crate::commands::{
    command_webhook_headers_secret_name, command_webhook_secret_name, is_valid_webhook_id,
    resolve_command_route, validate_webhook_url, CommandExecutionContext, CommandLaunchOutcome,
    CommandWebhookSender,
};
use crate::db::{
    ActionItem, AmbientSnapshotRecord, Bookmark, CorrectionEventRecord, DataStore, DictationRecord,
    MeetingRecord, MemoRecord, Person, WebhookDeliveryDTO,
};
use crate::importers::AudioFormat;
use crate::meetings::{
    assess_transcript_closure, call_identity_key, decide_windows_meeting_entry,
    detect_running_meeting,
    inspect_tracked_app_audio_and_endpoints, inspect_tracked_app_mic_activity,
    inspect_two_apps_mic_activity, match_calendar_event, merge_continued_transcript,
    merge_stereo_wav_segments, parse_transcript_markdown, parse_utc,
    should_handoff_windows_call, windows_meeting_poll_interval,
    AskCitation, AskResult, CalendarProvider, CompanionMode, CompanionState, ContinuableMeetingDTO,
    ContinuationCandidate, ContinuationTarget, ExtractedActionItem, InterruptedMeetingMarkerStore,
    LocalMeetingNoteSynthesizer, LocalMeetingQAEngine, MatchStrength, MeetingAskRecipe,
    MeetingAskTemplateStore, MeetingContinuationMatcher, MeetingContinuationSeed, MeetingPhase,
    MeetingQAContext, MeetingRecorderState, MeetingSummaryStyle, MeetingTemplate,
    MeetingTemplateStore, MeetingTranscriptLine, MicSummary, PendingMeetingRetry, SynthesizedNotes,
    WebhookDispatcher, WinEventWakeup, WindowsMeetingEntryAction,
    WindowsMeetingEntryInput, WindowsNetworkDropMonitor, INTERRUPTED_WINDOW_SECS, MEETING_POLL_FAST,
    MEETING_POLL_IDLE, NETWORK_DROP_HOLD_WINDOW, RECENT_CONTINUABLE_MAX_AGE_SECS,
};
use crate::memory::{MemoryIndexManager, MemoryStatusDTO};
use crate::models::{
    assign_speakers_to_tokens, dictation_model_catalog, dictation_model_spec, format_model_size,
    is_dictation_model_downloaded, is_meeting_backend_downloaded, is_speaker_model_downloaded,
    meeting_backend_catalog, meeting_backend_spec, speaker_model_catalog, speaker_model_spec,
    DictationModelDTO, DownloadCancelToken, DownloadPhase, ExecutionBackend, LocalDiarizer,
    LocalSttEngine, MeetingModelDTO, ModelDownloader, ModelsSnapshot, PreloadReservation,
    SpeakerModelDTO, VoiceEnrollmentManager, VoiceProfileStatusDTO, DEFAULT_MEETING_BACKEND_ID,
};
use crate::paths::AppPaths;
use crate::settings::{
    hotkey_trigger_display_name, hotkey_trigger_keycap_name, hotkey_trigger_options,
    FullSettings, FullSettingsRuntimeContext, MicOption, SettingsManager, TemplateOption,
    SECRET_MEETING_WEBHOOK,
};
use crate::text_processing::{
    ContextEntity, ContextEntityKind, ContextPacket, DictionaryCorrectionSnapshot,
    PostProcessingConfiguration, PostProcessor, SelectionTransformSupport, SmartLink,
    TranscriptTokenTiming,
};
use crate::ui::tray::TrayVisualState;
use crate::win32::context::{
    active_caret_point, active_window_rect, capture_active_window_context, capture_trigger_target,
    trigger_target_matches, ActiveWindowContext, TriggerTarget,
    AmbientCollectorHandle, IndicatorPoint, IndicatorRect,
};
use crate::win32::hotkeys::{
    CaptureTriggerAction, CaptureTriggerConfig, HotkeyListenerHandle, HotkeyMode, HotkeyTrigger,
};
use crate::win32::paste::{
    copy_to_clipboard, deliver_text, extract_post_paste_corrections, PasteDeliveryMode,
};
use crate::win32::shell::send_windows_toast;

pub const SECRET_BYOK_API_KEY: &str = "aiByokApiKey";
pub const SECRET_LOCAL_AI_API_KEY: &str = "localAiApiKey";
pub const SECRET_CONVEX_TOKEN: &str = "convexAuthToken";
pub const SECRET_REMOTE_MCP_CF_TOKEN: &str = "communityRemoteMcpCloudflareToken";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Surface {
    Main,
    Companion,
    Auth,
    Onboarding,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SurfaceTarget {
    All,
    One(Surface),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorMicOption {
    pub id: String,
    pub name: String,
    pub is_default: bool,
}

/// One row of the Glass Pill's model menu.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorModelOption {
    pub id: String,
    pub name: String,
    pub maker: String,
    pub is_active: bool,
    pub is_downloaded: bool,
    pub size_label: String,
    pub status_text: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorModelTransferState {
    pub model_name: String,
    pub status_text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
    pub is_loading: bool,
}

#[derive(Debug, Clone)]
pub struct PasteRecoveryState {
    pub text: String,
    pub reason: String,
    pub copied: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorPasteRecovery {
    pub reason: String,
    pub snippet: String,
    pub copied: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorModelStatus {
    pub kind: String,
    pub model_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback_model_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IndicatorVisualState {
    pub kind: String,
    pub style: String,
    pub state: String,
    pub level: f64,
    pub hue: f64,
    pub bottom_pill_layout: String,
    /// Who made the active speech model: the Glass Pill shows their mark.
    pub model_maker: String,
    pub glass_orb_size: String,
    pub glass_orb_tint: String,
    pub glass_orb_opacity: f64,
    pub glass_orb_position_x: f64,
    pub glass_orb_position_y: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub caret: Option<IndicatorPoint>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window_rect: Option<IndicatorRect>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub muted: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spoken: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub written: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub count: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub elapsed_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hotkey_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hotkey_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub processing_stage: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub done_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_action_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_action_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mic_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mic_fallback: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mic_unavailable_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mic_selection: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub available_mics: Option<Vec<IndicatorMicOption>>,
    /// A microphone was picked that this recording is not using; the next one will.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mic_pending: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub word_learn_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub word_learn_duration_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paste_hint_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notch_idle_visible: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bottom_pill_position_x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bottom_pill_position_y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pill_menu_below: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub glass_circle_enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub glass_circle_hide_when_idle: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub glass_circle_position_x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub glass_circle_position_y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_model_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_model_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub available_models: Option<Vec<IndicatorModelOption>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_transfer: Option<IndicatorModelTransferState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paste_recovery: Option<IndicatorPasteRecovery>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_status: Option<IndicatorModelStatus>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_agent_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_agent_preset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_step_note: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_step_count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_reply_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_reply_is_long: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_item_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_run_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runaway_warning_hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notice_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notice_detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notice_saved: Option<bool>,
}

impl Default for IndicatorVisualState {
    fn default() -> Self {
        Self {
            kind: "dictation".to_string(),
            style: "bottomPill".to_string(),
            state: "idle".to_string(),
            level: 0.0,
            hue: 0.60,
            bottom_pill_layout: "glass".to_string(),
            model_maker: String::new(),
            glass_orb_size: "medium".to_string(),
            glass_orb_tint: "clear".to_string(),
            glass_orb_opacity: 0.88,
            glass_orb_position_x: 0.5,
            glass_orb_position_y: 0.0,
            preview_text: None,
            error_message: None,
            caret: None,
            window_rect: None,
            phase: None,
            title: None,
            duration_seconds: None,
            muted: None,
            paused: None,
            spoken: None,
            written: None,
            count: None,
            text: None,
            mode: None,
            locked: None,
            elapsed_seconds: None,
            hotkey_label: None,
            hotkey_mode: None,
            processing_stage: None,
            done_text: None,
            error_title: None,
            error_action_label: None,
            error_action_kind: None,
            mic_name: None,
            mic_fallback: None,
            mic_unavailable_name: None,
            mic_selection: None,
            available_mics: None,
            mic_pending: None,
            word_learn_kind: None,
            word_learn_duration_ms: None,
            paste_hint_kind: None,
            notch_idle_visible: None,
            bottom_pill_position_x: None,
            bottom_pill_position_y: None,
            pill_menu_below: None,
            glass_circle_enabled: None,
            glass_circle_hide_when_idle: None,
            glass_circle_position_x: None,
            glass_circle_position_y: None,
            active_model_id: None,
            active_model_name: None,
            available_models: None,
            model_transfer: None,
            paste_recovery: None,
            model_status: None,
            command_agent_name: None,
            command_agent_preset: None,
            command_step_note: None,
            command_step_count: None,
            command_reply_text: None,
            command_reply_is_long: None,
            command_item_id: None,
            command_run_id: None,
            runaway_warning_hint: None,
            notice_title: None,
            notice_detail: None,
            notice_saved: None,
        }
    }
}

#[derive(Debug, Clone)]
pub enum HostEvent {
    Push {
        target: SurfaceTarget,
        generation: Option<u64>,
        name: String,
        payload: Value,
    },
    SyncGeneration(u64),
    IndicatorUpdate(IndicatorVisualState),
    IndicatorModels(Vec<IndicatorModelOption>),
    CloseIndicatorMenu,
    TrayState(TrayVisualState),
    RefreshTrayMenu,
    RefreshIndicator,
    SetSkipTaskbar(bool),
    SystemThemeChanged(bool),
    ShowMain {
        route: Option<Value>,
    },
    ShowMainBackground {
        route: Option<Value>,
    },
    ShowAuth,
    ShowOnboarding,
    CloseWindow(Surface),
    CloseWindowIfGeneration {
        surface: Surface,
        generation: u64,
    },
    DragWindow(Surface),
    ZoomWindow(Surface),
    SetCompanionMode(String),
    OpenSettingsAudio,
    Quit,
}

pub type HostSink = Arc<dyn Fn(HostEvent) + Send + Sync>;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadStatus {
    pub progress: f64,
    pub status_text: Option<String>,
    pub error: Option<String>,
    #[serde(skip)]
    pub phase: DownloadPhase,
}

#[derive(Default)]
pub struct DownloadTrackingState {
    pub dictation_active: HashMap<String, DownloadCancelToken>,
    pub dictation_status: HashMap<String, DownloadStatus>,
    pub dictation_loading: Option<(String, indicator_policy::ModelPreparationSource)>,
    pub dictation_loading_attempt: Option<u64>,
    pub dictation_source: HashMap<String, indicator_policy::ModelPreparationSource>,
    pub meeting_active: HashMap<String, DownloadCancelToken>,
    pub meeting_status: HashMap<String, DownloadStatus>,
    pub speaker_active: HashMap<String, DownloadCancelToken>,
    pub speaker_status: HashMap<String, DownloadStatus>,
    pub errors: HashMap<String, String>,
}

impl DownloadTrackingState {
    /// Clears in-flight loading metadata for any model other than `keep_model_id`
    /// and returns its attempt ID so callers can cancel it in `LocalSttEngine`.
    fn cancel_other_loading(&mut self, keep_model_id: &str) -> Option<u64> {
        let other_id = self
            .dictation_loading
            .as_ref()
            .filter(|(cur, _)| cur != keep_model_id)
            .map(|(cur, _)| cur.clone())?;
        self.dictation_loading = None;
        let attempt_id = self.dictation_loading_attempt.take();
        self.dictation_source.remove(&other_id);
        if let Some(st) = self.dictation_status.get_mut(&other_id) {
            if st.status_text.as_deref() == Some(onboarding_gate::LOADING_MODEL_STATUS) {
                st.status_text = None;
            }
        }
        attempt_id
    }

    /// Drops what a load nobody waits for any more left on `model_id`: its place as the loading
    /// model, and its error. Returns whether anything changed.
    fn forget_abandoned_load(&mut self, model_id: &str, is_active: impl Fn(u64) -> bool) -> bool {
        let is_loading = self
            .dictation_loading
            .as_ref()
            .is_some_and(|(cur, _)| cur == model_id);
        if self.dictation_active.contains_key(model_id)
            || (is_loading && self.dictation_loading_attempt.is_some_and(is_active))
        {
            return false;
        }
        let mut changed = is_loading;
        if is_loading {
            self.dictation_loading = None;
            self.dictation_loading_attempt = None;
            self.dictation_source.remove(model_id);
        }
        if let Some(st) = self.dictation_status.get_mut(model_id) {
            changed |= st.error.take().is_some();
            if st.status_text.as_deref() == Some(onboarding_gate::LOADING_MODEL_STATUS) {
                st.status_text = None;
                changed = true;
            }
        }
        changed
    }

    fn set_dictation_loading_state(
        &mut self,
        model_id: &str,
        source: indicator_policy::ModelPreparationSource,
        attempt_id: u64,
    ) {
        self.dictation_loading = Some((model_id.to_string(), source));
        self.dictation_loading_attempt = Some(attempt_id);
        self.dictation_source.insert(model_id.to_string(), source);
        self.dictation_status.insert(
            model_id.to_string(),
            DownloadStatus {
                progress: 1.0,
                status_text: Some(onboarding_gate::LOADING_MODEL_STATUS.to_string()),
                error: None,
                phase: DownloadPhase::Finalizing,
            },
        );
    }

    fn clear_dictation_ready_state(&mut self, model_id: &str) {
        if self
            .dictation_loading
            .as_ref()
            .is_some_and(|(cur, _)| cur == model_id)
        {
            self.dictation_loading = None;
            self.dictation_loading_attempt = None;
        }
        self.dictation_source.remove(model_id);
        self.dictation_status.insert(
            model_id.to_string(),
            DownloadStatus {
                progress: 1.0,
                status_text: None,
                error: None,
                phase: DownloadPhase::Finalizing,
            },
        );
    }

    fn record_dictation_load_error(&mut self, model_id: &str, msg: String) {
        if self
            .dictation_loading
            .as_ref()
            .is_some_and(|(cur, _)| cur == model_id)
        {
            self.dictation_loading = None;
            self.dictation_loading_attempt = None;
        }
        self.dictation_source.remove(model_id);
        self.dictation_status.insert(
            model_id.to_string(),
            DownloadStatus {
                progress: 1.0,
                status_text: None,
                error: Some(msg),
                phase: DownloadPhase::Finalizing,
            },
        );
    }
}

#[derive(Debug, PartialEq, Eq)]
enum DownloadPreloadPlan {
    Skip,
    AlreadyLoaded,
    Run {
        attempt_id: u64,
        prefer_gpu: Option<bool>,
    },
    Failed(String),
}

#[derive(Debug, PartialEq, Eq)]
enum SpawnPreloadPlan {
    StaleSelection,
    AlreadyActiveOrLoading,
    AlreadyLoaded,
    Run {
        attempt_id: u64,
        prefer_gpu: Option<bool>,
    },
    Failed(String),
}

#[derive(Debug, Clone, Default)]
pub struct StopDictationOptions {
    pub expected_session_id: Option<String>,
    pub suppress_auto_paste: bool,
    pub suppress_selection_transform: bool,
    pub suppress_done_indicator: bool,
}

#[derive(Debug, Clone)]
pub struct StopDictationOutcome {
    pub payload: Value,
    pub saved_to_history: bool,
}

pub struct DictationRuntimeState {
    pub phase: String, // "idle" | "starting" | "recording" | "transcribing" | "error"
    pub is_recording: bool,
    pub capture_generation: u64,
    pub session_id: Option<String>,
    pub mode: String, // "dictation" | "command" | "memo"
    pub locked: bool,
    pub started_at_iso: Option<String>,
    pub started_instant: Option<Instant>,
    pub active_mic_name: Option<String>,
    pub mic_fallback: bool,
    pub mic_unavailable_name: Option<String>,
    pub available_mics: Vec<IndicatorMicOption>,
    pub mic_pending: bool,
    /// The speech model this recording started with, kept as the fallback if another is
    /// picked before it ends.
    pub model_id: Option<String>,
    pub session: Option<AudioCaptureSession>,
    pub ducker: Option<SystemAudioDucker>,
    pub target_context: Option<ActiveWindowContext>,
    pub target_caret: Option<IndicatorPoint>,
    pub target_window_rect: Option<IndicatorRect>,
    /// Window and field focused at trigger press; auto-send only presses Enter there.
    pub trigger_target: Option<TriggerTarget>,
    /// [`RunawayGuardRuntime::lifecycle_epoch`] when this recording began.
    ///
    /// [`RunawayGuardRuntime::lifecycle_epoch`]: crate::runaway_guard::RunawayGuardRuntime::lifecycle_epoch
    pub lifecycle_epoch: u64,
    pub last_live_text: Option<String>,
}

/// Whether `picked` is a different microphone from `live`, each an `(id, name)`.
fn is_other_microphone(
    live: (Option<&str>, Option<&str>),
    picked: (Option<&str>, Option<&str>),
) -> bool {
    match (live.0.filter(|id| !id.is_empty()), picked.0) {
        (Some(live_id), Some(picked_id)) => live_id != picked_id,
        _ => live.1 != picked.1,
    }
}

impl DictationRuntimeState {
    /// A running capture keeps its device, so the pill goes on naming that one and says the
    /// pick is for the next recording.
    fn apply_microphone_pick(
        &mut self,
        routing: crate::audio::MicrophoneRoutingResult,
        available: Vec<IndicatorMicOption>,
    ) {
        self.available_mics = available;
        if self.is_recording {
            // Two endpoints can share a name, so go by id whenever both are known.
            let live_id = self.session.as_ref().map(|s| s.device_id());
            let picked_id = routing.resolved_device.as_ref().map(|d| d.id.as_str());
            self.mic_pending = is_other_microphone(
                (live_id.as_deref(), self.active_mic_name.as_deref()),
                (picked_id, routing.resolved_device_name.as_deref()),
            );
            return;
        }
        self.mic_fallback = routing.is_fallback;
        self.mic_unavailable_name = routing.unavailable_name;
        if routing.resolved_device_name.is_some() {
            self.active_mic_name = routing.resolved_device_name;
        }
    }

    pub(crate) fn detach_active_for_cancel(
        &mut self,
    ) -> (
        u64,
        Option<String>,
        Option<AudioCaptureSession>,
        Option<SystemAudioDucker>,
    ) {
        self.is_recording = false;
        self.locked = false;
        self.phase = "idle".to_string();
        let sid = self.session_id.take();
        self.started_at_iso = None;
        self.started_instant = None;
        self.target_context = None;
        self.target_caret = None;
        self.target_window_rect = None;
        self.trigger_target = None;
        let sess = self.session.take();
        if let Some(ref s) = sess {
            s.signal_stop();
        }
        (self.capture_generation, sid, sess, self.ducker.take())
    }
}

impl Default for DictationRuntimeState {
    fn default() -> Self {
        Self {
            phase: "idle".to_string(),
            is_recording: false,
            capture_generation: 0,
            session_id: None,
            mode: "dictation".to_string(),
            locked: false,
            started_at_iso: None,
            started_instant: None,
            active_mic_name: None,
            mic_fallback: false,
            mic_unavailable_name: None,
            available_mics: Vec::new(),
            mic_pending: false,
            model_id: None,
            session: None,
            ducker: None,
            target_context: None,
            target_caret: None,
            target_window_rect: None,
            trigger_target: None,
            lifecycle_epoch: 0,
            last_live_text: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct OnboardingRuntimeState {
    pub accessibility_prompt_fired: bool,
    pub input_monitoring_prompt_fired: bool,
    pub practice_outcome: Option<String>,
    pub practice_preview: Option<String>,
    pub delivered_app_name: Option<String>,
    pub failed_attempts: usize,
    pub last_failure_was_mic_start: bool,
    /// Why the practice was skipped, recorded when the user takes the escape hatch.
    pub skip_reason: Option<String>,
    pub is_finishing_capture: bool,
    /// `onboarding_gate::SKIP_DELAY` has passed since the practice step appeared.
    pub skip_delay_elapsed: bool,
    /// Bumped whenever the practice timer is armed or cancelled, so a stale
    /// timer never flips `skip_delay_elapsed` for a newer visit.
    pub practice_timer_generation: u64,
    /// The AI-tools switch's starting value. `None` on a first run (on, as on
    /// macOS); a reopened onboarding starts from what the user had.
    pub agent_access_default: Option<bool>,
}

impl Default for OnboardingRuntimeState {
    fn default() -> Self {
        Self {
            accessibility_prompt_fired: false,
            input_monitoring_prompt_fired: false,
            practice_outcome: None,
            practice_preview: None,
            delivered_app_name: None,
            failed_attempts: 0,
            last_failure_was_mic_start: false,
            skip_reason: None,
            is_finishing_capture: false,
            skip_delay_elapsed: false,
            practice_timer_generation: 0,
            agent_access_default: None,
        }
    }
}

/// The practice step's rules, mirroring `OnboardingPracticeGate` on macOS
/// (Sources/Resonant/Features/Onboarding/OnboardingPracticePolicy.swift).
/// Pure functions so the gate is unit-tested without a window or a mic.
pub mod onboarding_gate {
    use std::time::Duration;

    use super::ExecutionBackend;

    pub const FAILED_ATTEMPTS_BEFORE_SKIP: usize = 2;
    pub const SKIP_DELAY: Duration = Duration::from_secs(30);
    pub const LOADING_MODEL_STATUS: &str = "Loading model…";
    pub const MODEL_LOAD_TIMEOUT: Duration = Duration::from_secs(240);

    pub(crate) async fn preload_model_with_timeout<F>(
        timeout: Duration,
        display_name: &str,
        op: F,
    ) -> std::result::Result<ExecutionBackend, (&'static str, String)>
    where
        F: FnOnce() -> super::Result<ExecutionBackend> + Send + 'static,
    {
        let handle = tokio::task::spawn_blocking(op);
        match tokio::time::timeout(timeout, handle).await {
            Ok(Ok(Ok(backend))) => Ok(backend),
            Ok(Ok(Err(err))) => {
                let msg = err.to_string();
                let kind = super::AnalyticsSanitizer::classify_model_error_kind(&msg);
                Err((kind, msg))
            }
            Ok(Err(join_err)) => Err(("load_failed", join_err.to_string())),
            Err(_) => Err((
                "load_timed_out",
                format!("{display_name} is taking too long to load. Try again."),
            )),
        }
    }

    /// Continue unlocks once the practice resolved: a real transcript, an
    /// earlier dictation on this device, or an explicit skip.
    pub fn can_continue_practice(outcome: Option<&str>) -> bool {
        outcome.is_some()
    }

    /// The reason "Skip for now" is on offer, or `None` while it stays hidden.
    /// Precedence: model error, then repeated failed attempts, then the timer.
    pub fn skip_reason(
        outcome: Option<&str>,
        model_error: bool,
        failed_attempts: usize,
        skip_delay_elapsed: bool,
    ) -> Option<&'static str> {
        if outcome.is_some() {
            return None;
        }
        if model_error {
            return Some("model_error");
        }
        if failed_attempts >= FAILED_ATTEMPTS_BEFORE_SKIP {
            return Some("attempt_failed");
        }
        if skip_delay_elapsed {
            return Some("timeout");
        }
        None
    }

    /// The mic picker stays available while the practice is unresolved.
    pub fn shows_microphone_picker(outcome: Option<&str>) -> bool {
        outcome.is_none()
    }

    /// Ready only when the files are on disk and nothing is still downloading,
    /// loading or failed, so the first key press can never hit a cold model.
    pub fn model_ready(
        downloaded: bool,
        is_downloading: bool,
        status_text: Option<&str>,
        error: Option<&str>,
    ) -> bool {
        downloaded
            && !is_downloading
            && status_text != Some(LOADING_MODEL_STATUS)
            && error.is_none()
    }

    /// The microphone value the onboarding `<select>` expects: one of its
    /// option values ("automatic", "systemDefault" or a device UID).
    pub fn selected_mic(
        input_device_uid: Option<&str>,
        follow_system_microphone: bool,
        microphone_selection: &str,
    ) -> String {
        if let Some(uid) = input_device_uid.filter(|v| !v.is_empty()) {
            return uid.to_string();
        }
        if follow_system_microphone {
            return "systemDefault".to_string();
        }
        match microphone_selection.trim() {
            "" => "automatic".to_string(),
            other => other.to_string(),
        }
    }

    /// Where the "Allow AI coding tools" switch starts: on for a first run,
    /// the user's current choice when onboarding is reopened.
    pub fn agent_access_default(reopened_with: Option<bool>) -> bool {
        reopened_with.unwrap_or(true)
    }

    pub fn step_index(step: &str) -> usize {
        match step {
            "permissions" => 1,
            "practice" => 2,
            "done" => 3,
            _ => 0,
        }
    }
}

/// Pure presentation, launch-readiness, and model-transfer resolution rules
/// matching macOS `AppState.isOverlayReadyForPresentation` and
/// `IndicatorModelTransferResolver`.
pub mod indicator_policy {
    use std::time::{Duration, Instant};

    use super::IndicatorModelTransferState;
    use crate::models::DownloadPhase;

    pub const TRANSFER_REFRESH_INTERVAL: Duration = Duration::from_millis(200);

    /// Caret-anchored styles need the caret or active window rect, which is only
    /// known after the UIA context capture. Showing them before that would draw
    /// the dot at a fallback spot and then jump, so they skip the instant show.
    pub fn shows_instant_trigger_overlay(style: &str) -> bool {
        !matches!(style, "caretDot" | "windowCornerPip")
    }

    #[derive(Debug, Clone, Copy, PartialEq)]
    pub enum ModelPreparationState {
        Idle,
        Downloading(f64),
        Loading,
        Ready,
        Failed,
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum ModelPreparationSource {
        AppLaunch,
        OnboardingPrefetch,
        OnboardingDownload,
        Settings,
        Dictation,
    }

    impl ModelPreparationSource {
        pub fn as_analytics_str(self) -> &'static str {
            match self {
                Self::AppLaunch => "app_launch",
                Self::OnboardingPrefetch => "onboarding_prefetch",
                Self::OnboardingDownload => "onboarding_download",
                Self::Settings => "settings",
                Self::Dictation => "dictation_start",
            }
        }
    }

    /// Mirrors macOS `AppState.isOverlayReadyForPresentation`.
    pub fn is_overlay_ready(
        has_loaded_local_model: bool,
        active_model_loaded: bool,
        has_user_triggered_overlay: bool,
    ) -> bool {
        has_loaded_local_model || active_model_loaded || has_user_triggered_overlay
    }

    /// Determines whether the indicator overlay window should be shown on Windows,
    /// including optional Glass Circle beta mode overrides.
    #[allow(clippy::too_many_arguments)]
    pub fn should_show_indicator_with_options(
        kind: &str,
        state: &str,
        style: &str,
        notch_hidden: bool,
        notch_idle_visible: bool,
        overlay_ready: bool,
        has_model_transfer: bool,
        glass_circle_enabled: bool,
        glass_circle_hide_when_idle: bool,
    ) -> bool {
        match kind {
            "hidden" => false,
            "meeting" | "wordLearn" | "pasteHint" | "commandReply" | "notice" => true,
            _ => {
                if state != "idle" {
                    return true;
                }
                if has_model_transfer {
                    return glass_circle_enabled || !(style == "notch" && notch_hidden);
                }
                if !overlay_ready || notch_hidden {
                    return false;
                }
                if glass_circle_enabled {
                    return !glass_circle_hide_when_idle;
                }
                style == "glassOrb" || (style == "bottomPill" && notch_idle_visible)
            }
        }
    }

    /// Determines whether the indicator overlay window should be shown on Windows.
    /// Active states and transient cards always show; idle overlays wait until
    /// `overlay_ready` unless an active model transfer is in progress.
    pub fn should_show_indicator(
        kind: &str,
        state: &str,
        style: &str,
        notch_hidden: bool,
        notch_idle_visible: bool,
        overlay_ready: bool,
        has_model_transfer: bool,
    ) -> bool {
        should_show_indicator_with_options(
            kind,
            state,
            style,
            notch_hidden,
            notch_idle_visible,
            overlay_ready,
            has_model_transfer,
            false,
            false,
        )
    }

    /// Which models to try on a recording that just ended, best first. A model picked while it
    /// ran is used if it is ready by now. Otherwise the recording keeps the one it started with.
    pub fn models_for_finished_recording(
        selected: &str,
        started_with: Option<&str>,
        selected_is_loaded: bool,
        is_downloaded: impl Fn(&str) -> bool,
    ) -> Vec<String> {
        let original = started_with.unwrap_or(selected);
        let order = if selected_is_loaded { [selected, original] } else { [original, selected] };
        let mut out: Vec<String> = Vec::new();
        for id in order {
            if is_downloaded(id) && !out.iter().any(|seen| seen == id) {
                out.push(id.to_string());
            }
        }
        out
    }

    /// Guards delayed transient auto-dismiss timers against dismissing newer
    /// overlays (such as an immediate recording pill replacing an error).
    pub fn should_auto_dismiss_transient(
        current_epoch: u64,
        scheduled_epoch: u64,
        dictation_phase: &str,
    ) -> bool {
        current_epoch == scheduled_epoch && dictation_phase == "idle"
    }

    /// Strips a trailing `(Beta)` suffix and trims whitespace, matching
    /// Swift `DictationModelDownloadGuidance.cleanModelName`.
    pub fn clean_model_name(display_name: Option<&str>) -> Option<String> {
        let raw = display_name?.trim();
        if raw.is_empty() {
            return None;
        }
        let lower = raw.to_ascii_lowercase();
        let stripped = if lower.ends_with("(beta)") {
            raw[..raw.len() - "(beta)".len()].trim()
        } else {
            raw
        };
        if stripped.is_empty() {
            None
        } else {
            Some(stripped.to_string())
        }
    }

    fn clamp01(v: f64) -> f64 {
        if v.is_finite() {
            v.clamp(0.0, 1.0)
        } else {
            0.0
        }
    }

    /// Resolves the idle indicator's active model download or loading state,
    /// mirroring macOS `IndicatorModelTransferResolver.resolve`.
    #[allow(clippy::too_many_arguments)]
    pub fn resolve_model_transfer(
        onboarding_completed: bool,
        active_model_display_name: Option<&str>,
        preparation_state: ModelPreparationState,
        is_downloading: bool,
        download_progress: f64,
        download_phase: DownloadPhase,
        active_preparation_source: Option<ModelPreparationSource>,
        meeting_download_display_name: Option<&str>,
        meeting_download_progress: f64,
    ) -> Option<IndicatorModelTransferState> {
        if onboarding_completed {
            let clean_name = clean_model_name(active_model_display_name)
                .unwrap_or_else(|| "Speech model".to_string());
            match preparation_state {
                ModelPreparationState::Downloading(state_progress) => {
                    let resolved_progress = clamp01(state_progress).max(clamp01(download_progress));
                    let detail_text = match download_phase {
                        DownloadPhase::Preparing => Some("Connecting…".to_string()),
                        DownloadPhase::Downloading => None,
                        DownloadPhase::Finalizing => Some("Preparing files…".to_string()),
                    };
                    return Some(IndicatorModelTransferState {
                        model_name: clean_name.clone(),
                        status_text: format!("Downloading {clean_name}…"),
                        detail_text,
                        progress: Some(resolved_progress),
                        is_loading: false,
                    });
                }
                ModelPreparationState::Loading => {
                    let should_show_loading = !matches!(
                        active_preparation_source,
                        Some(
                            ModelPreparationSource::AppLaunch
                                | ModelPreparationSource::OnboardingPrefetch
                        )
                    );
                    if should_show_loading {
                        return Some(IndicatorModelTransferState {
                            model_name: clean_name.clone(),
                            status_text: format!("Loading {clean_name}…"),
                            detail_text: None,
                            progress: None,
                            is_loading: true,
                        });
                    }
                }
                ModelPreparationState::Idle
                | ModelPreparationState::Ready
                | ModelPreparationState::Failed => {
                    if is_downloading {
                        let resolved_progress = clamp01(download_progress);
                        return Some(IndicatorModelTransferState {
                            model_name: clean_name.clone(),
                            status_text: format!("Downloading {clean_name}…"),
                            detail_text: (download_phase == DownloadPhase::Preparing)
                                .then(|| "Connecting…".to_string()),
                            progress: Some(resolved_progress),
                            is_loading: false,
                        });
                    }
                }
            }
        }

        if let Some(meeting_name) = meeting_download_display_name {
            let clean_name = clean_model_name(Some(meeting_name))
                .unwrap_or_else(|| meeting_name.to_string());
            let resolved_progress = clamp01(meeting_download_progress);
            return Some(IndicatorModelTransferState {
                model_name: clean_name.clone(),
                status_text: format!("Downloading {clean_name}…"),
                detail_text: None,
                progress: Some(resolved_progress),
                is_loading: false,
            });
        }

        None
    }

    /// Throttles model download indicator refreshes to at most a few per second,
    /// while always emitting phase transitions and completion.
    pub fn should_emit_transfer_refresh(
        last_emit: Option<Instant>,
        last_phase: Option<DownloadPhase>,
        now: Instant,
        phase: DownloadPhase,
        fraction: f64,
        min_interval: Duration,
    ) -> bool {
        if last_emit.is_none() || last_phase != Some(phase) || fraction >= 1.0 {
            return true;
        }
        last_emit.is_some_and(|t| now.saturating_duration_since(t) >= min_interval)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OnboardingSnapshotDTO {
    pub step: String,
    pub step_index: usize,
    pub total_steps: usize,
    pub trigger_key: String,
    pub trigger_key_label: String,
    pub trigger_short_name: String,
    pub hotkey_mode: String,
    pub trigger_options: Vec<crate::settings::TriggerOption>,
    pub fn_fallback_reason: Option<String>,
    pub selected_mic: String,
    pub available_mics: Vec<MicOption>,
    pub permissions: OnboardingPermissionsDTO,
    pub model: OnboardingModelDTO,
    pub is_recording: bool,
    pub is_finishing_capture: bool,
    pub practice_outcome: Option<String>,
    pub practice_preview: Option<String>,
    pub delivered_app_name: Option<String>,
    pub failed_attempts: usize,
    pub last_failure_was_microphone_start: bool,
    pub skip_reason: Option<String>,
    pub can_continue_practice: bool,
    pub shows_microphone_picker: bool,
    pub detected_agent_clients: Vec<String>,
    pub agent_access_enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OnboardingPermissionsDTO {
    pub microphone: bool,
    pub microphone_not_determined: bool,
    pub accessibility: bool,
    pub accessibility_prompt_fired: bool,
    pub input_monitoring: bool,
    pub input_monitoring_prompt_fired: bool,
    pub all_granted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OnboardingModelDTO {
    pub id: String,
    pub display_name: String,
    pub ready: bool,
    pub is_downloading: bool,
    pub progress: f64,
    pub status_text: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CliTranscriptionReport {
    pub raw_text: String,
    pub processed_text: String,
    pub model_id: String,
    pub backend: String,
    pub duration_seconds: f64,
    pub word_count: usize,
    pub saved_id: Option<String>,
}

#[derive(Debug, Clone)]
enum ScreenWorkerGate {
    Active(crate::settings::PersistedSettings),
    Paused,
    Stop,
}

#[derive(Clone, Copy)]
enum ScreenCaptureGuard<'a> {
    Auto {
        session_id: &'a str,
        stop_flag: &'a AtomicBool,
    },
    Manual {
        session_id: &'a str,
    },
}

fn mode_allows_screen_capture(
    mode_wire: &str,
    cue: &crate::meetings::screen_context::ScreenShareCue,
) -> bool {
    use crate::meetings::screen_context::ScreenContextMode;
    match ScreenContextMode::from_wire(mode_wire) {
        ScreenContextMode::Manual => false,
        ScreenContextMode::RemoteOnly => cue.is_sharing && !cue.is_local_share,
        ScreenContextMode::AutoShare => cue.is_sharing,
        ScreenContextMode::CallWindow => true,
    }
}

pub struct AppState {
    pub paths: AppPaths,
    pub settings: SettingsManager,
    pub store: DataStore,
    pub archive: ArchiveWriter,
    pub memory: MemoryIndexManager,
    pub template_store: RwLock<MeetingTemplateStore>,
    pub ask_template_store: RwLock<MeetingAskTemplateStore>,
    pub enhancing_meeting_ids: Mutex<HashSet<String>>,
    pub calendar: CalendarProvider,
    pub webhooks: WebhookDispatcher,
    pub command_webhooks: CommandWebhookSender,
    pub command_pairing: Arc<CommandCallbackCoordinator>,
    pub active_command_run: Mutex<Option<ActiveCommandRunState>>,
    pub last_command_reply: Mutex<Option<(String, String)>>,
    pub mcp_manager: MCPManager,
    pub remote_mcp: Arc<RemoteMCPManager>,
    pub convex: ConvexClient,
    pub local_api: Mutex<Option<LocalApiHandle>>,

    pub downloader: ModelDownloader,
    pub stt: LocalSttEngine,
    pub diarizer: LocalDiarizer,
    pub voice_enrollment: VoiceEnrollmentManager,
    pub mic_monitor: Mutex<MicLevelMonitor>,
    pub hotkey_handle: Mutex<Option<HotkeyListenerHandle>>,
    /// The pointer or focus is on a problem the Glass Pill is showing.
    pub indicator_in_use: AtomicBool,
    pub ambient_handle: Mutex<Option<AmbientCollectorHandle>>,
    pub stt_lock: Mutex<()>,

    pub host_sink: RwLock<Option<HostSink>>,
    pub generation: AtomicU64,
    pub dictation: Mutex<DictationRuntimeState>,
    pub meeting: Mutex<MeetingRecorderState>,
    pub meeting_loopback: Mutex<Option<MeetingLoopbackSession>>,
    pub meeting_screen_stop: Mutex<Option<(String, Arc<AtomicBool>, Arc<tokio::sync::Notify>)>>,
    pub auto_stop_shadow: Mutex<WindowsAutoStopShadowTracker>,
    pub companion: Mutex<CompanionState>,
    pub onboarding: Mutex<OnboardingRuntimeState>,
    pub downloads: Mutex<DownloadTrackingState>,
    pub auth_lifecycle: Mutex<AuthLifecycleState>,
    pub auth_pending_email: Mutex<Option<String>>,
    pub dismissed_meeting_keys: Mutex<Vec<String>>,
    pub last_auto_stopped_meeting_id: Mutex<Option<String>>,
    pub app_terminating: AtomicBool,
    pub last_note_autosave_at: Mutex<Option<Instant>>,
    pub voice_enroll_push_running: AtomicBool,
    pub has_loaded_local_model: AtomicBool,
    pub has_user_triggered_overlay: AtomicBool,
    pub dictation_waiting_stt: AtomicBool,
    pub pending_main_route: Mutex<Option<Value>>,
    pub indicator_epoch: AtomicU64,
    pub indicator_showing_transient: AtomicBool,
    pub paste_recovery: Mutex<Option<PasteRecoveryState>>,
    pub has_any_dictation: AtomicBool,
    pub runaway_guard: crate::runaway_guard::RunawayGuardRuntime,
    pub person_merges: crate::person_merges::PersonMergeCoordinator,

    pub analytics: Arc<AnalyticsManager>,
    pub tokio_rt: tokio::runtime::Handle,
}

struct PreparedScreenCandidate {
    analysis: crate::meetings::screen_context::ScreenFrameAnalysis,
    visual_summary: Option<String>,
    thumb_bytes: Option<Vec<u8>>,
}

fn vision_prompt_for_scene(
    window_title: &str,
    presenter: Option<&str>,
    kind: crate::meetings::screen_context::ScreenSceneKind,
    ocr_text: &str,
) -> (String, String) {
    let sys = "You analyze shared meeting screens. Respond ONLY with a compact JSON object having keys: visualSummary (string, 1-2 sentences explaining charts/diagrams/UI/code shown without repeating chrome buttons), kind (one of: slide, code, document, spreadsheet, diagram, dashboard, browser, terminal, screen), and keyPoints (array of up to 4 concise concrete bullet strings). No markdown fences."
        .to_string();
    let ocr_excerpt: String = ocr_text.chars().take(1200).collect();
    let prompt = format!(
        "Window: {window_title}\nPresenter: {}\nInitial classification: {}\nExtracted OCR text:\n{}",
        presenter.unwrap_or("Unknown"),
        kind.display_label(),
        ocr_excerpt
    );
    (sys, prompt)
}

struct FinalizableMeetingJob {
    id: String,
    screen_scenes: Vec<crate::meetings::screen_context::MeetingScreenScene>,
    title: String,
    app_name: Option<String>,
    started_at: String,
    ended_at: String,
    fallback_secs: f64,
    user_notes: String,
    bookmarks_vec: Vec<crate::meetings::MeetingBookmark>,
    event_id: Option<String>,
    detect_url: Option<String>,
    scheduled_start: Option<String>,
    scheduled_end: Option<String>,
    organizer: Option<String>,
    calendar_name: Option<String>,
    location: Option<String>,
    people: Vec<Person>,
    continuation_seed: Option<MeetingContinuationSeed>,
    auto_stopped: bool,
    retry_mixed: Option<Vec<f32>>,
    retry_wav: Option<std::path::PathBuf>,
    loopback: Option<MeetingLoopbackSession>,
    room_mode: bool,
}

pub const WINDOWS_EXTENDED_SILENCE_SECS: f64 = 900.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowsAutoStopSource {
    WindowGone,
    WindowGoneFarewell,
    TrackedAppAudioEnded,
    TrackedAppAudioEndedFarewell,
    ExtendedSilence,
}

impl WindowsAutoStopSource {
    pub fn reason_str(self) -> &'static str {
        match self {
            Self::WindowGone => "window_gone",
            Self::WindowGoneFarewell => "window_gone_farewell",
            Self::TrackedAppAudioEnded => "tracked_app_audio_ended",
            Self::TrackedAppAudioEndedFarewell => "tracked_app_audio_ended_farewell",
            Self::ExtendedSilence => "extended_silence",
        }
    }

    pub fn countdown_secs(self) -> i64 {
        match self {
            Self::WindowGone => 15,
            Self::WindowGoneFarewell => 2,
            Self::TrackedAppAudioEnded => 30,
            Self::TrackedAppAudioEndedFarewell => 5,
            Self::ExtendedSilence => 60,
        }
    }

    pub fn downgrade_for_reconnecting_hold(self) -> Self {
        match self {
            Self::WindowGoneFarewell => Self::WindowGone,
            Self::TrackedAppAudioEndedFarewell => Self::TrackedAppAudioEnded,
            other => other,
        }
    }

    pub fn effective_countdown_secs(
        self,
        smart_auto_stop_enabled: bool,
        has_glitch_veto: bool,
        recent_network_drop: bool,
    ) -> i64 {
        let base = self.countdown_secs();
        if smart_auto_stop_enabled && (has_glitch_veto || recent_network_drop) {
            base.max(60)
        } else {
            base
        }
    }
}

/// Upgrades an already-armed auto-stop to a 60s reconnecting hold when a glitch veto
/// or recent network drop arrives mid-countdown, downgrading accelerated farewell reasons.
pub fn reconnecting_hold_upgrade(
    pending_source: WindowsAutoStopSource,
    pending_started_utc: chrono::DateTime<Utc>,
    existing_deadline: chrono::DateTime<Utc>,
    smart_auto_stop_enabled: bool,
    has_glitch_veto: bool,
    recent_network_drop: bool,
    already_applied: bool,
) -> Option<(WindowsAutoStopSource, chrono::DateTime<Utc>)> {
    if smart_auto_stop_enabled && (has_glitch_veto || recent_network_drop) && !already_applied {
        let downgraded = pending_source.downgrade_for_reconnecting_hold();
        let held_deadline =
            (pending_started_utc + chrono::Duration::seconds(60)).max(existing_deadline);
        Some((downgraded, held_deadline))
    } else {
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowsAutoStopDecision {
    NoChange,
    ClearPending,
    ArmWindowGone,
    ArmWindowGoneFarewell,
    ArmTrackedAppAudioEnded,
    ArmTrackedAppAudioEndedFarewell,
    ArmExtendedSilence,
    TriggerStop,
}

#[derive(Debug, Clone, Copy)]
pub struct WindowsAutoStopInput {
    pub auto_stop_enabled: bool,
    pub is_paused: bool,
    pub suppress_auto_stop: bool,
    pub room_mode: bool,
    pub smart_auto_stop_enabled: bool,
    pub has_tracked_app: bool,
    pub app_detected: bool,
    pub tracked_app_mic_active: Option<bool>,
    pub tracked_app_output_active: Option<bool>,
    pub pending_deadline_reached: bool,
    pub pending_source: Option<WindowsAutoStopSource>,
    pub system_silent_secs: f64,
    pub mic_silent_secs: f64,
    pub any_audio_silent_secs: f64,
    pub elapsed_secs: f64,
    pub recent_audio_device_switch: bool,
    pub recent_network_drop: bool,
    pub has_mutual_farewell: bool,
    pub has_glitch_veto: bool,
}

pub fn evaluate_windows_auto_stop_v2(input: WindowsAutoStopInput) -> WindowsAutoStopDecision {
    if !input.auto_stop_enabled || input.is_paused || input.suppress_auto_stop {
        return if input.pending_source.is_some() {
            WindowsAutoStopDecision::ClearPending
        } else {
            WindowsAutoStopDecision::NoChange
        };
    }

    if input.room_mode {
        if let Some(src) = input.pending_source {
            if src != WindowsAutoStopSource::ExtendedSilence || input.any_audio_silent_secs < 5.0 {
                return WindowsAutoStopDecision::ClearPending;
            }
            if input.pending_deadline_reached {
                return WindowsAutoStopDecision::TriggerStop;
            }
            return WindowsAutoStopDecision::NoChange;
        }
        if input.elapsed_secs >= WINDOWS_EXTENDED_SILENCE_SECS
            && input.any_audio_silent_secs >= WINDOWS_EXTENDED_SILENCE_SECS
        {
            return WindowsAutoStopDecision::ArmExtendedSilence;
        }
        return WindowsAutoStopDecision::NoChange;
    }

    if let Some(src) = input.pending_source {
        let active_audio_resumed = match src {
            WindowsAutoStopSource::WindowGone => {
                input.app_detected
                    || input.any_audio_silent_secs < 5.0
                    || (input.smart_auto_stop_enabled && input.tracked_app_mic_active == Some(true))
            }
            WindowsAutoStopSource::WindowGoneFarewell => {
                input.app_detected
                    || input.tracked_app_mic_active == Some(true)
                    || input.tracked_app_output_active == Some(true)
                    || input.mic_silent_secs < 1.5
            }
            WindowsAutoStopSource::TrackedAppAudioEnded => {
                input.app_detected
                    || input.tracked_app_mic_active == Some(true)
                    || input.tracked_app_output_active == Some(true)
                    || input.mic_silent_secs < 5.0
                    || (input.smart_auto_stop_enabled && input.recent_audio_device_switch)
            }
            WindowsAutoStopSource::TrackedAppAudioEndedFarewell => {
                input.app_detected
                    || input.tracked_app_mic_active == Some(true)
                    || input.tracked_app_output_active == Some(true)
                    || input.mic_silent_secs < 2.0
                    || (input.smart_auto_stop_enabled && input.recent_audio_device_switch)
            }
            WindowsAutoStopSource::ExtendedSilence => {
                if input.smart_auto_stop_enabled
                    && input.has_tracked_app
                    && input.tracked_app_mic_active == Some(false)
                    && input.tracked_app_output_active == Some(false)
                {
                    input.mic_silent_secs < 5.0
                } else {
                    input.any_audio_silent_secs < 5.0
                }
            }
        };
        if active_audio_resumed {
            return WindowsAutoStopDecision::ClearPending;
        }
        if input.pending_deadline_reached {
            return WindowsAutoStopDecision::TriggerStop;
        }
        return WindowsAutoStopDecision::NoChange;
    }

    if input.smart_auto_stop_enabled && input.recent_audio_device_switch {
        return WindowsAutoStopDecision::NoChange;
    }

    let reconnecting_hold = input.has_glitch_veto || input.recent_network_drop;

    if input.smart_auto_stop_enabled
        && input.has_tracked_app
        && !input.app_detected
        && input.tracked_app_mic_active == Some(false)
        && input.tracked_app_output_active == Some(false)
    {
        if input.has_mutual_farewell && !reconnecting_hold {
            if input.any_audio_silent_secs >= 2.0 && input.mic_silent_secs >= 2.0 {
                return WindowsAutoStopDecision::ArmWindowGoneFarewell;
            }
            if input.mic_silent_secs >= 3.0 {
                return WindowsAutoStopDecision::ArmTrackedAppAudioEndedFarewell;
            }
        }
        if input.mic_silent_secs >= 30.0 {
            return WindowsAutoStopDecision::ArmTrackedAppAudioEnded;
        }
    }

    if input.smart_auto_stop_enabled
        && input.has_tracked_app
        && !input.app_detected
        && input.has_mutual_farewell
        && !reconnecting_hold
        && input.tracked_app_mic_active != Some(true)
        && input.tracked_app_output_active != Some(true)
        && input.any_audio_silent_secs >= 2.0
        && input.mic_silent_secs >= 2.0
    {
        return WindowsAutoStopDecision::ArmWindowGoneFarewell;
    }

    if input.has_tracked_app
        && !input.app_detected
        && input.any_audio_silent_secs >= 20.0
        && (!input.smart_auto_stop_enabled || input.tracked_app_mic_active != Some(true))
    {
        return WindowsAutoStopDecision::ArmWindowGone;
    }

    let extended_silence_triggered = input.elapsed_secs >= WINDOWS_EXTENDED_SILENCE_SECS
        && (input.any_audio_silent_secs >= WINDOWS_EXTENDED_SILENCE_SECS
            || (input.smart_auto_stop_enabled
                && input.has_tracked_app
                && input.tracked_app_mic_active == Some(false)
                && input.tracked_app_output_active == Some(false)
                && input.mic_silent_secs >= WINDOWS_EXTENDED_SILENCE_SECS));
    if extended_silence_triggered {
        return WindowsAutoStopDecision::ArmExtendedSilence;
    }

    WindowsAutoStopDecision::NoChange
}

#[allow(clippy::too_many_arguments)]
pub fn evaluate_windows_auto_stop(
    auto_stop_enabled: bool,
    is_paused: bool,
    suppress_auto_stop: bool,
    has_tracked_app: bool,
    app_detected: bool,
    pending_deadline_reached: bool,
    pending_source: Option<WindowsAutoStopSource>,
    system_silent_secs: f64,
    any_audio_silent_secs: f64,
    elapsed_secs: f64,
) -> WindowsAutoStopDecision {
    evaluate_windows_auto_stop_v2(WindowsAutoStopInput {
        auto_stop_enabled,
        is_paused,
        suppress_auto_stop,
        room_mode: false,
        smart_auto_stop_enabled: false,
        has_tracked_app,
        app_detected,
        tracked_app_mic_active: None,
        tracked_app_output_active: None,
        pending_deadline_reached,
        pending_source,
        system_silent_secs,
        mic_silent_secs: any_audio_silent_secs,
        any_audio_silent_secs,
        elapsed_secs,
        recent_audio_device_switch: false,
        recent_network_drop: false,
        has_mutual_farewell: false,
        has_glitch_veto: false,
    })
}

/// Runs Smart Auto-Stop v2 silently while `labs_smart_auto_stop_enabled` is false
/// so shadow telemetry measures lead time and speech after a hypothetical stop.
#[derive(Debug, Default)]
pub struct WindowsAutoStopShadowTracker {
    room_mode: bool,
    pending_source: Option<WindowsAutoStopSource>,
    pending_deadline: Option<chrono::DateTime<chrono::Utc>>,
    first_would_stop_at: Option<Instant>,
    first_would_stop_reason: Option<WindowsAutoStopSource>,
    first_app_name: Option<String>,
    first_mic_active: Option<bool>,
    first_output_active: Option<bool>,
    speech_after_would_stop: bool,
    speech_events_after_would_stop: u32,
    last_speech_age_secs: Option<f64>,
}

impl WindowsAutoStopShadowTracker {
    pub fn reset(&mut self, room_mode: bool) {
        *self = Self {
            room_mode,
            ..Self::default()
        };
    }

    pub fn evaluate(
        &mut self,
        input: WindowsAutoStopInput,
        app_name: Option<&str>,
    ) {
        self.evaluate_at(input, app_name, Instant::now(), Utc::now());
    }

    pub fn evaluate_at(
        &mut self,
        mut input: WindowsAutoStopInput,
        app_name: Option<&str>,
        now_instant: Instant,
        now_utc: chrono::DateTime<chrono::Utc>,
    ) {
        if let Some(stopped_at) = self.first_would_stop_at {
            let since_would_stop = now_instant
                .saturating_duration_since(stopped_at)
                .as_secs_f64();
            let audible_age = if input.has_tracked_app
                && !self.room_mode
                && input.tracked_app_mic_active == Some(false)
                && input.tracked_app_output_active == Some(false)
            {
                input.mic_silent_secs
            } else {
                input.any_audio_silent_secs
            };
            if since_would_stop >= 2.0 && audible_age + 2.0 < since_would_stop {
                let is_new_event = self
                    .last_speech_age_secs
                    .map(|prev| audible_age + 1.0 < prev)
                    .unwrap_or(true);
                if is_new_event {
                    self.speech_after_would_stop = true;
                    self.speech_events_after_would_stop =
                        self.speech_events_after_would_stop.saturating_add(1);
                }
                self.last_speech_age_secs = Some(audible_age);
            } else if since_would_stop >= 2.0 {
                self.last_speech_age_secs = Some(audible_age);
            }
            return;
        }

        input.smart_auto_stop_enabled = true;
        input.room_mode = self.room_mode;
        input.pending_source = self.pending_source;
        input.pending_deadline_reached = self.pending_deadline.is_some_and(|d| now_utc >= d);

        let arm_source = |source: WindowsAutoStopSource, this: &mut Self| {
            let secs = source.effective_countdown_secs(
                true,
                input.has_glitch_veto,
                input.recent_network_drop,
            );
            this.pending_source = Some(source);
            this.pending_deadline = Some(now_utc + chrono::Duration::seconds(secs));
        };

        match evaluate_windows_auto_stop_v2(input) {
            WindowsAutoStopDecision::ClearPending => {
                self.pending_source = None;
                self.pending_deadline = None;
            }
            WindowsAutoStopDecision::ArmWindowGone => {
                arm_source(WindowsAutoStopSource::WindowGone, self);
            }
            WindowsAutoStopDecision::ArmWindowGoneFarewell => {
                arm_source(WindowsAutoStopSource::WindowGoneFarewell, self);
            }
            WindowsAutoStopDecision::ArmTrackedAppAudioEnded => {
                arm_source(WindowsAutoStopSource::TrackedAppAudioEnded, self);
            }
            WindowsAutoStopDecision::ArmTrackedAppAudioEndedFarewell => {
                arm_source(WindowsAutoStopSource::TrackedAppAudioEndedFarewell, self);
            }
            WindowsAutoStopDecision::ArmExtendedSilence => {
                arm_source(WindowsAutoStopSource::ExtendedSilence, self);
            }
            WindowsAutoStopDecision::TriggerStop => {
                self.first_would_stop_at = Some(now_instant);
                self.first_would_stop_reason = self.pending_source;
                self.first_app_name = app_name.map(String::from);
                self.first_mic_active = input.tracked_app_mic_active;
                self.first_output_active = input.tracked_app_output_active;
                self.pending_source = None;
                self.pending_deadline = None;
            }
            WindowsAutoStopDecision::NoChange => {}
        }
    }

    pub fn finalize_props(
        &self,
        stopped_at: Instant,
        duration_secs: f64,
        fallback_app_name: Option<&str>,
        actual_stop_was_auto: bool,
    ) -> serde_json::Map<String, Value> {
        let resolved_app = self
            .first_app_name
            .as_deref()
            .or(fallback_app_name)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("unknown");

        let mut props = serde_json::Map::new();
        props.insert("schema_version".to_string(), json!(1));
        props.insert(
            "would_have_stopped".to_string(),
            json!(self.first_would_stop_at.is_some()),
        );
        props.insert(
            "would_stop_reason".to_string(),
            json!(
                self.first_would_stop_reason
                    .map(|r| r.reason_str())
                    .unwrap_or("none")
            ),
        );
        props.insert("actual_stop_was_auto".to_string(), json!(actual_stop_was_auto));
        props.insert("app_name".to_string(), json!(resolved_app));
        props.insert("is_room_mode".to_string(), json!(self.room_mode));
        props.insert(
            "speech_after_would_stop".to_string(),
            json!(self.speech_after_would_stop),
        );
        props.insert(
            "speech_events_after_would_stop".to_string(),
            json!(self.speech_events_after_would_stop),
        );
        props.insert(
            "recording_duration_seconds".to_string(),
            json!(duration_secs.max(0.0).round() as u64),
        );
        if let Some(would_at) = self.first_would_stop_at {
            let lead = stopped_at
                .saturating_duration_since(would_at)
                .as_secs_f64()
                .round() as u64;
            props.insert("lead_time_seconds".to_string(), json!(lead));
        }
        if let Some(mic_active) = self.first_mic_active {
            props.insert("tracked_app_mic_active".to_string(), json!(mic_active));
        }
        if let Some(output_active) = self.first_output_active {
            props.insert("tracked_app_output_active".to_string(), json!(output_active));
        }
        props
    }
}

#[derive(Default)]
pub struct AuthLifecycleState {
    pub epoch: u64,
    pub active_attempt: Option<u64>,
    pub cancel_tx: Option<tokio::sync::oneshot::Sender<()>>,
}

pub struct ActiveCommandRunState {
    pub run_id: String,
    pub cancel_tx: tokio::sync::watch::Sender<bool>,
    /// The agent accepted the command and will answer later. A newer command then leaves it be.
    pub awaiting_callback: bool,
}

/// Resolves once the run is cancelled, and never if its sender just goes away.
async fn command_cancelled(cancel: &mut tokio::sync::watch::Receiver<bool>) {
    if cancel.wait_for(|cancelled| *cancelled).await.is_err() {
        std::future::pending::<()>().await;
    }
}

impl AppState {
    /// Initializes `AppState` rooted at `paths` using environment Convex endpoints.
    pub fn new(paths: AppPaths, tokio_rt: tokio::runtime::Handle) -> Result<Arc<Self>> {
        let convex = ConvexClient::new(AuthEnvironmentConfig::from_env());
        Self::new_with_convex(paths, tokio_rt, convex)
    }

    /// Initializes `AppState` with an explicit `ConvexClient` instance.
    pub fn new_with_convex(
        paths: AppPaths,
        tokio_rt: tokio::runtime::Handle,
        convex: ConvexClient,
    ) -> Result<Arc<Self>> {
        paths.ensure_dirs().context("ensure Resonant app dirs")?;
        let settings = SettingsManager::load(paths.clone()).context("load settings")?;
        let store = DataStore::open(&paths.db_path).context("open SQLite datastore")?;
        let _ = crate::organization::ensure_built_in_folders(&store);

        let archive = ArchiveWriter::new(paths.clone());
        let _ = archive.ensure_dirs();
        let memory = MemoryIndexManager::new(&paths.data_root, &paths.db_path);

        let template_store =
            MeetingTemplateStore::load_from(paths.data_root.join("meeting_templates.json"));
        let ask_template_store =
            MeetingAskTemplateStore::load_from(paths.data_root.join("ask_templates.json"));
        let calendar = CalendarProvider::new(paths.data_root.join("calendars"));
        let _ = calendar.ensure_dir();

        let webhooks = WebhookDispatcher::default();
        let command_webhooks = CommandWebhookSender::default();
        let command_pairing = Arc::new(CommandCallbackCoordinator::new(paths.user_dir.clone()));
        let mcp_manager = MCPManager::for_current_exe();
        let remote_mcp_dir = paths.user_dir.join("community");
        std::fs::create_dir_all(&remote_mcp_dir).context("create community remote MCP dir")?;
        let remote_mcp = Arc::new(
            RemoteMCPManager::new(&remote_mcp_dir, tokio_rt.clone())
                .context("init remote MCP manager")?,
        );

        let downloader =
            ModelDownloader::new(paths.models_dir.clone()).context("init model downloader")?;
        let stt = LocalSttEngine::new(paths.models_dir.clone());
        let diarizer = LocalDiarizer::new(paths.models_dir.clone());
        let voice_enrollment = VoiceEnrollmentManager::new(paths.voiceprints_dir.clone());
        let analytics = AnalyticsManager::new(&paths.data_root, tokio_rt.clone());

        let state = Arc::new(Self {
            paths,
            settings,
            store,
            archive,
            memory,
            template_store: RwLock::new(template_store),
            ask_template_store: RwLock::new(ask_template_store),
            enhancing_meeting_ids: Mutex::new(HashSet::new()),
            calendar,
            webhooks,
            command_webhooks,
            command_pairing,
            active_command_run: Mutex::new(None),
            last_command_reply: Mutex::new(None),
            mcp_manager,
            remote_mcp,
            convex,
            local_api: Mutex::new(None),
            downloader,
            stt,
            diarizer,
            voice_enrollment,
            mic_monitor: Mutex::new(MicLevelMonitor::new()),
            hotkey_handle: Mutex::new(None),
            indicator_in_use: AtomicBool::new(false),
            ambient_handle: Mutex::new(None),
            stt_lock: Mutex::new(()),
            host_sink: RwLock::new(None),
            generation: AtomicU64::new(1),
            dictation: Mutex::new(DictationRuntimeState::default()),
            meeting: Mutex::new(MeetingRecorderState::default()),
            meeting_loopback: Mutex::new(None),
            meeting_screen_stop: Mutex::new(None),
            auto_stop_shadow: Mutex::new(WindowsAutoStopShadowTracker::default()),
            companion: Mutex::new(CompanionState::default()),
            onboarding: Mutex::new(OnboardingRuntimeState::default()),
            downloads: Mutex::new(DownloadTrackingState::default()),
            auth_lifecycle: Mutex::new(AuthLifecycleState::default()),
            auth_pending_email: Mutex::new(None),
            dismissed_meeting_keys: Mutex::new(Vec::new()),
            last_auto_stopped_meeting_id: Mutex::new(None),
            app_terminating: AtomicBool::new(false),
            last_note_autosave_at: Mutex::new(None),
            voice_enroll_push_running: AtomicBool::new(false),
            has_loaded_local_model: AtomicBool::new(false),
            has_user_triggered_overlay: AtomicBool::new(false),
            dictation_waiting_stt: AtomicBool::new(false),
            pending_main_route: Mutex::new(None),
            indicator_epoch: AtomicU64::new(0),
            indicator_showing_transient: AtomicBool::new(false),
            paste_recovery: Mutex::new(None),
            has_any_dictation: AtomicBool::new(false),
            runaway_guard: crate::runaway_guard::RunawayGuardRuntime::new(),
            person_merges: crate::person_merges::PersonMergeCoordinator::new(),
            analytics,
            tokio_rt,
        });

        let retention_days = state.settings.snapshot().history_retention_days;
        if retention_days > 0 {
            let _ = state.store.prune_by_retention(retention_days as i64);
        }
        state.refresh_has_any_dictation();
        state.recover_interrupted_meetings_on_startup();
        let _ = state.memory.reconcile_if_ready(&state.store);

        let weak_for_pair = Arc::downgrade(&state);
        state.command_pairing.set_on_paired(Arc::new(move |payload| {
            if let Some(st) = weak_for_pair.upgrade() {
                st.handle_pairing_completed(payload);
            }
        }));
        let weak_for_dl = Arc::downgrade(&state);
        state.command_pairing.set_on_deeplink_url(Arc::new(move |raw_url| {
            if let Some(st) = weak_for_dl.upgrade() {
                st.handle_incoming_url(&raw_url);
            }
        }));

        let weak_for_remote_mcp = Arc::downgrade(&state);
        state.remote_mcp.set_on_changed(Arc::new(move || {
            if let Some(st) = weak_for_remote_mcp.upgrade() {
                let st_bg = Arc::clone(&st);
                st.tokio_rt.spawn_blocking(move || {
                    let payload = st_bg.remote_mcp_status_value();
                    st_bg.push("mcp.remoteChanged", payload);
                });
            }
        }));

        state.sync_local_api_server();
        state.sync_remote_mcp();
        Ok(state)
    }

    pub fn refresh_has_any_dictation(&self) {
        let has_any = self
            .store
            .list_dictations(Some(1))
            .map(|v| !v.is_empty())
            .unwrap_or(false);
        self.has_any_dictation.store(has_any, Ordering::Relaxed);
    }

    pub fn begin_gui_analytics_session(&self) {
        let s = self.settings.snapshot();
        let ctx = self.analytics.start_gui_session(
            s.analytics_enabled,
            s.hipaa_mode,
            s.beta_updates,
            s.user_id.as_deref(),
            s.user_email.as_deref(),
        );
        self.analytics
            .sync_extended_telemetry_state(s.effective_extended_telemetry_enabled());
        self.analytics.capture(
            "app_launched",
            build_props([
                ("is_first_launch", json!(ctx.is_first_launch)),
                ("is_new_day", json!(ctx.is_new_day)),
                ("launch_number", json!(ctx.launch_number)),
                (
                    "days_since_install",
                    ctx.days_since_install.map(|d| json!(d)).unwrap_or(Value::Null),
                ),
                (
                    "previous_session_unclean_exit",
                    json!(ctx.previous_session_unclean_exit),
                ),
                ("os_family", json!("Windows")),
                ("arch", json!(std::env::consts::ARCH)),
            ]),
        );
        if let Some(prev) = ctx.updated_from_version {
            self.analytics.capture(
                "app_updated",
                build_props([("previous_version", json!(prev))]),
            );
        }
        if ctx.is_new_day {
            self.analytics.capture(
                "daily_active",
                build_props([
                    (
                        "days_since_install",
                        ctx.days_since_install.map(|d| json!(d)).unwrap_or(Value::Null),
                    ),
                    ("launch_number", json!(ctx.launch_number)),
                ]),
            );
        }
    }

    pub fn finish_gui_analytics_session(&self) {
        let dictating = self
            .dictation
            .lock()
            .map(|g| g.is_recording)
            .unwrap_or(false);
        let in_meeting = self
            .meeting
            .lock()
            .map(|m| m.is_recording())
            .unwrap_or(false);
        self.analytics.finish_gui_session(dictating || in_meeting);
    }

    pub fn memory_status_dto(&self) -> MemoryStatusDTO {
        self.memory.status()
    }

    pub fn rebuild_memory_index(&self) -> Result<MemoryStatusDTO> {
        self.memory.rebuild(&self.store)
    }

    pub fn clear_and_pause_memory_index(&self) -> Result<MemoryStatusDTO> {
        self.memory.clear_and_pause()
    }

    pub fn resume_memory_index(&self) -> Result<MemoryStatusDTO> {
        self.memory.resume(&self.store)
    }

    pub fn set_host_sink(&self, sink: Option<HostSink>) {
        if let Ok(mut guard) = self.host_sink.write() {
            *guard = sink;
        }
    }

    pub fn begin_auth_attempt(&self, cancel_tx: Option<tokio::sync::oneshot::Sender<()>>) -> u64 {
        if let Ok(mut lc) = self.auth_lifecycle.lock() {
            if let Some(old) = lc.cancel_tx.take() {
                let _ = old.send(());
            }
            lc.epoch = lc.epoch.wrapping_add(1).max(1);
            lc.active_attempt = Some(lc.epoch);
            lc.cancel_tx = cancel_tx;
            lc.epoch
        } else {
            0
        }
    }

    pub fn end_auth_attempt_if_current(&self, attempt_epoch: u64) {
        if let Ok(mut lc) = self.auth_lifecycle.lock() {
            if lc.active_attempt == Some(attempt_epoch) {
                lc.active_attempt = None;
                lc.cancel_tx = None;
            }
        }
    }

    pub fn cancel_pending_auth(&self) {
        if let Ok(mut lc) = self.auth_lifecycle.lock() {
            if let Some(tx) = lc.cancel_tx.take() {
                let _ = tx.send(());
            }
            lc.epoch = lc.epoch.wrapping_add(1).max(1);
            lc.active_attempt = None;
        }
    }

    pub fn current_generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }

    pub fn bump_generation(&self) -> u64 {
        self.generation.fetch_add(1, Ordering::SeqCst) + 1
    }

    pub fn emit_host(&self, event: HostEvent) {
        if let Ok(guard) = self.host_sink.read() {
            if let Some(ref sink) = *guard {
                sink(event);
            }
        }
    }

    pub fn push(&self, name: &str, payload: Value) {
        self.push_targeted(SurfaceTarget::All, Some(self.current_generation()), name, payload);
    }

    pub fn push_to(&self, surface: Surface, name: &str, payload: Value) {
        self.push_targeted(
            SurfaceTarget::One(surface),
            Some(self.current_generation()),
            name,
            payload,
        );
    }

    pub fn push_targeted(
        &self,
        target: SurfaceTarget,
        generation: Option<u64>,
        name: &str,
        payload: Value,
    ) {
        self.emit_host(HostEvent::Push {
            target,
            generation,
            name: name.to_string(),
            payload,
        });
    }

    fn active_dictation_model_id(&self) -> String {
        let s = self.settings.snapshot();
        if s.selected_model_id.is_empty() {
            crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
        } else {
            s.selected_model_id
        }
    }

    pub fn is_overlay_ready(&self) -> bool {
        let active_id = self.active_dictation_model_id();
        indicator_policy::is_overlay_ready(
            self.has_loaded_local_model.load(Ordering::SeqCst),
            self.stt.is_loaded(&active_id),
            self.has_user_triggered_overlay.load(Ordering::SeqCst),
        )
    }

    /// `model_id` just transcribed, so whatever an abandoned load of it left behind is out of
    /// date. A load that is still wanted keeps its place.
    fn clear_stale_load_failure(&self, model_id: &str) {
        let changed = self.downloads.lock().is_ok_and(|mut dl| {
            dl.forget_abandoned_load(model_id, |attempt| self.stt.is_attempt_active(attempt))
        });
        if changed {
            self.push(
                "models.changed",
                serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
            );
        }
    }

    pub fn mark_local_model_loaded(&self) {
        let prev = self.has_loaded_local_model.swap(true, Ordering::SeqCst);
        if !prev {
            self.refresh_idle_indicator_if_applicable();
        }
    }

    pub fn mark_overlay_user_triggered(&self) {
        self.has_user_triggered_overlay.store(true, Ordering::SeqCst);
    }

    fn emit_indicator(&self, mut vis: IndicatorVisualState, transient: bool) -> u64 {
        vis.model_maker = crate::models::catalog::model_maker(&self.active_dictation_model_id()).to_string();
        self.indicator_showing_transient.store(transient, Ordering::SeqCst);
        let epoch = self
            .indicator_epoch
            .fetch_add(1, Ordering::SeqCst)
            .wrapping_add(1);
        self.emit_host(HostEvent::IndicatorUpdate(vis));
        epoch
    }

    /// Sends the speech models to the Glass Pill, for the menu over its logo.
    pub fn show_indicator_models(&self) {
        let options = self
            .models_snapshot()
            .dictation
            .into_iter()
            .map(|m| IndicatorModelOption {
                id: m.id,
                name: m.display_name,
                maker: m.maker,
                is_active: m.is_active,
                is_downloaded: m.is_downloaded,
                size_label: m.size_label,
                status_text: m.status_text.filter(|_| m.is_downloading),
            })
            .collect();
        self.emit_host(HostEvent::IndicatorModels(options));
    }

    pub fn dismiss_error_immediately(&self) {
        self.indicator_showing_transient.store(false, Ordering::SeqCst);
        self.indicator_epoch.fetch_add(1, Ordering::SeqCst);
    }

    pub fn current_model_transfer(&self) -> Option<IndicatorModelTransferState> {
        let (
            onboarding_completed,
            active_display_name,
            is_downloading,
            download_progress,
            download_phase,
            preparation_state,
            active_source,
            meeting_name,
            meeting_progress,
        ) = match self.downloads.lock() {
            Ok(dl) => {
                let s = self.settings.snapshot();
                let active_id = if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id.clone()
                };
                let active_display_name =
                    dictation_model_spec(&active_id).map(|m| m.display_name);
                let active_dl = dl.dictation_active.contains_key(&active_id);
                let status = dl.dictation_status.get(&active_id);
                let status_progress = status.map(|st| st.progress).unwrap_or(0.0);
                let phase = status.map(|st| st.phase).unwrap_or(DownloadPhase::Preparing);
                let is_loading = dl
                    .dictation_loading
                    .as_ref()
                    .is_some_and(|(id, _)| id == &active_id);
                let source = dl
                    .dictation_loading
                    .as_ref()
                    .filter(|(id, _)| id == &active_id)
                    .map(|(_, src)| *src)
                    .or_else(|| dl.dictation_source.get(&active_id).copied());

                let prep_state = if active_dl {
                    indicator_policy::ModelPreparationState::Downloading(status_progress)
                } else if is_loading {
                    indicator_policy::ModelPreparationState::Loading
                } else if status.and_then(|st| st.error.as_ref()).is_some() {
                    indicator_policy::ModelPreparationState::Failed
                } else if self.stt.is_loaded(&active_id) {
                    indicator_policy::ModelPreparationState::Ready
                } else {
                    indicator_policy::ModelPreparationState::Idle
                };

                let active_meeting_id = if dl.meeting_active.contains_key(&s.meeting_transcription_backend) {
                    Some(s.meeting_transcription_backend.as_str())
                } else {
                    dl.meeting_active.keys().next().map(String::as_str)
                };
                let (m_name, m_prog) = match active_meeting_id {
                    Some(mid) => (
                        meeting_backend_spec(mid).map(|m| m.display_name),
                        dl.meeting_status.get(mid).map(|st| st.progress).unwrap_or(0.0),
                    ),
                    None => (None, 0.0),
                };

                (
                    s.onboarding_completed,
                    active_display_name,
                    active_dl,
                    status_progress,
                    phase,
                    prep_state,
                    source,
                    m_name,
                    m_prog,
                )
            }
            Err(_) => {
                let s = self.settings.snapshot();
                let active_id = if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id
                };
                let active_display_name =
                    dictation_model_spec(&active_id).map(|m| m.display_name);
                (
                    s.onboarding_completed,
                    active_display_name,
                    false,
                    0.0,
                    DownloadPhase::Preparing,
                    if self.stt.is_loaded(&active_id) {
                        indicator_policy::ModelPreparationState::Ready
                    } else {
                        indicator_policy::ModelPreparationState::Idle
                    },
                    None,
                    None,
                    0.0,
                )
            }
        };

        indicator_policy::resolve_model_transfer(
            onboarding_completed,
            active_display_name,
            preparation_state,
            is_downloading,
            download_progress,
            download_phase,
            active_source,
            meeting_name,
            meeting_progress,
        )
    }

    pub fn refresh_idle_indicator_if_applicable(&self) {
        if !self.is_dictation_idle() || self.indicator_showing_transient.load(Ordering::SeqCst) {
            return;
        }
        let meeting_active = self
            .meeting
            .try_lock()
            .ok()
            .and_then(|m| m.phase)
            .is_some_and(|p| matches!(p, MeetingPhase::Starting | MeetingPhase::Recording));
        if meeting_active {
            return;
        }
        self.hide_indicator();
    }

    fn maybe_refresh_transfer_indicator(
        &self,
        throttle: &Mutex<(Option<Instant>, Option<DownloadPhase>)>,
        phase: DownloadPhase,
        fraction: f64,
    ) {
        let now = Instant::now();
        let should_refresh = if let Ok(mut guard) = throttle.lock() {
            let (last_emit, last_phase) = *guard;
            if indicator_policy::should_emit_transfer_refresh(
                last_emit,
                last_phase,
                now,
                phase,
                fraction,
                indicator_policy::TRANSFER_REFRESH_INTERVAL,
            ) {
                *guard = (Some(now), Some(phase));
                true
            } else {
                false
            }
        } else {
            false
        };
        if should_refresh {
            self.refresh_idle_indicator_if_applicable();
        }
    }

    fn indicator_model_options(&self) -> (String, String, Vec<IndicatorModelOption>) {
        let active_id = self.active_dictation_model_id();
        let catalog = dictation_model_catalog();
        let active_name = catalog
            .iter()
            .find(|m| m.id == active_id)
            .and_then(|m| {
                indicator_policy::clean_model_name(Some(m.display_name))
                    .or_else(|| Some(m.display_name.to_string()))
            })
            .unwrap_or_else(|| active_id.clone());
        let opts = catalog
            .into_iter()
            .map(|spec| {
                let downloaded =
                    is_dictation_model_downloaded(&self.paths.models_dir, spec.id);
                let clean = indicator_policy::clean_model_name(Some(spec.display_name))
                    .unwrap_or_else(|| spec.display_name.to_string());
                IndicatorModelOption {
                    is_active: spec.id == active_id,
                    id: spec.id.to_string(),
                    name: clean,
                    maker: crate::models::catalog::model_maker(spec.id).to_string(),
                    is_downloaded: downloaded,
                    size_label: String::new(),
                    status_text: None,
                }
            })
            .collect();
        (active_id, active_name, opts)
    }

    fn apply_indicator_layout_defaults(
        &self,
        vis: &mut IndicatorVisualState,
        s: &crate::settings::PersistedSettings,
        include_models: bool,
    ) {
        vis.bottom_pill_position_x = s.bottom_pill_position_x;
        vis.bottom_pill_position_y = s.bottom_pill_position_y;
        vis.glass_circle_enabled = Some(s.glass_circle_enabled);
        vis.glass_circle_hide_when_idle = Some(s.glass_circle_hide_when_idle);
        vis.glass_circle_position_x = s.glass_circle_position_x;
        vis.glass_circle_position_y = s.glass_circle_position_y;
        if include_models {
            let (active_id, active_name, models) = self.indicator_model_options();
            vis.active_model_id = Some(active_id);
            vis.active_model_name = Some(active_name);
            vis.available_models = Some(models);
        }
    }

    pub fn update_indicator_from_settings(&self,
        kind: &str,
        state: &str,
        level: f64,
        preview_text: Option<String>,
    ) {
        self.update_indicator_from_settings_with_stage(kind, state, level, preview_text, None);
    }

    fn current_model_status(&self, state: &str) -> Option<IndicatorModelStatus> {
        if !matches!(
            state,
            "recording" | "listening" | "transcribing" | "processing"
        ) {
            return None;
        }
        let active_id = self.active_dictation_model_id();
        let active_name = dictation_model_spec(&active_id)
            .and_then(|m| {
                indicator_policy::clean_model_name(Some(m.display_name))
                    .or_else(|| Some(m.display_name.to_string()))
            })
            .unwrap_or_else(|| active_id.clone());

        let (is_downloading, download_progress, is_loading) = self
            .downloads
            .try_lock()
            .map(|dl| {
                let downloading = dl.dictation_active.contains_key(&active_id);
                let prog = dl.dictation_status.get(&active_id).map(|st| st.progress);
                let loading = dl
                    .dictation_loading
                    .as_ref()
                    .is_some_and(|(id, _)| id == &active_id);
                (downloading, prog, loading)
            })
            .unwrap_or((false, None, false));

        let is_loaded = self.stt.is_loaded(&active_id);
        let at_stop = matches!(state, "transcribing" | "processing");
        let kind = if is_downloading {
            if at_stop {
                "bufferingAtStop"
            } else {
                "downloadingForNext"
            }
        } else if is_loading || !is_loaded {
            if at_stop {
                "bufferingAtStop"
            } else {
                "warmingWhileListening"
            }
        } else {
            return None;
        };

        let catalog = dictation_model_catalog();
        let fallback_model_name = catalog
            .iter()
            .find(|m| m.id != active_id && self.stt.is_loaded(m.id))
            .or_else(|| {
                catalog.iter().find(|m| {
                    m.id != active_id && is_dictation_model_downloaded(&self.paths.models_dir, m.id)
                })
            })
            .and_then(|m| {
                indicator_policy::clean_model_name(Some(m.display_name))
                    .or_else(|| Some(m.display_name.to_string()))
            });

        Some(IndicatorModelStatus {
            kind: kind.to_string(),
            model_name: active_name,
            fallback_model_name,
            progress: if is_downloading { download_progress } else { None },
        })
    }

    pub fn update_indicator_from_settings_with_stage(
        &self,
        kind: &str,
        state: &str,
        level: f64,
        preview_text: Option<String>,
        processing_stage_override: Option<String>,
    ) {
        let s = self.settings.snapshot();
        let (
            caret,
            window_rect,
            mode,
            locked,
            elapsed_seconds,
            mic_name,
            mic_fallback,
            mic_unavailable_name,
            available_mics,
            stored_preview,
            mic_pending,
        ) = if kind == "dictation" {
            self.dictation
                .try_lock()
                .map(|g| {
                    let elapsed = g
                        .started_instant
                        .map(|t| t.elapsed().as_secs_f64())
                        .unwrap_or(0.0);
                    (
                        if state != "idle" { g.target_caret } else { None },
                        if state != "idle" { g.target_window_rect } else { None },
                        Some(g.mode.clone()),
                        Some(g.locked),
                        if g.is_recording { Some(elapsed) } else { None },
                        g.active_mic_name.clone(),
                        if g.mic_fallback { Some(true) } else { None },
                        g.mic_unavailable_name.clone(),
                        if g.available_mics.is_empty() {
                            None
                        } else {
                            Some(g.available_mics.clone())
                        },
                        if state == "recording" || state == "listening" {
                            g.last_live_text.clone()
                        } else {
                            None
                        },
                        g.mic_pending.then_some(true),
                    )
                })
                .unwrap_or((None, None, None, None, None, None, None, None, None, None, None))
        } else {
            (None, None, None, None, None, None, None, None, None, None, None)
        };
        let resolved_preview = preview_text.or(stored_preview);
        let processing_stage = processing_stage_override.or_else(|| {
            if state == "transcribing" {
                Some("Transcribing…".to_string())
            } else {
                None
            }
        });
        let hotkey_label = Some(hotkey_trigger_display_name(&s.hotkey_trigger));
        let hotkey_mode = Some(s.hotkey_mode.clone());
        let mic_selection = Some(s.microphone_selection.clone());
        let model_transfer = if kind == "dictation" && state == "idle" {
            self.current_model_transfer()
        } else {
            None
        };
        let model_status = if kind == "dictation" {
            self.current_model_status(state)
        } else {
            None
        };
        let runaway_warning_hint = if kind == "dictation" && state == "recording" {
            self.runaway_guard.warning_hint()
        } else {
            None
        };
        let mut vis = IndicatorVisualState {
            kind: kind.to_string(),
            style: if kind == "meeting" {
                s.meeting_indicator_style.clone()
            } else {
                s.dictation_indicator_style.clone()
            },
            state: state.to_string(),
            level: level.clamp(0.0, 1.0),
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout.clone(),
            glass_orb_size: s.glass_orb_size.clone(),
            glass_orb_tint: s.glass_orb_tint.clone(),
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            preview_text: resolved_preview,
            caret,
            window_rect,
            mode,
            locked,
            elapsed_seconds,
            hotkey_label,
            hotkey_mode,
            processing_stage,
            mic_name,
            mic_fallback,
            mic_unavailable_name,
            mic_selection,
            available_mics,
            mic_pending,
            // The Glass Pill comes out to work and leaves again, as on the Mac.
            notch_idle_visible: Some(s.notch_idle_visible && s.bottom_pill_layout != "glass"),
            model_transfer,
            model_status,
            runaway_warning_hint,
            ..Default::default()
        };
        self.apply_indicator_layout_defaults(&mut vis, &s, kind == "dictation");
        self.emit_indicator(vis, false);
    }

    pub fn hide_indicator(&self) {
        self.update_indicator_from_settings("dictation", "idle", 0.0, None);
    }

    pub fn is_meeting_recording(&self) -> bool {
        self.meeting
            .lock()
            .map(|m| matches!(m.phase, Some(MeetingPhase::Starting | MeetingPhase::Recording)))
            .unwrap_or(false)
    }

    pub fn set_meeting_mic_muted(&self, muted: bool) {
        if let Ok(lb) = self.meeting_loopback.lock() {
            if let Some(ref sess) = *lb {
                sess.set_mic_muted(muted);
            }
        }
    }

    pub fn restore_indicator_after_transient(&self) {
        self.hide_indicator();
        if self.is_meeting_recording() {
            self.emit_meeting_indicator(0.0);
        }
    }

    pub fn refresh_active_indicator(&self) {
        let snap = self
            .dictation
            .try_lock()
            .ok()
            .map(|g| (g.phase.clone(), g.last_live_text.clone()));
        if let Some((phase, live_text)) = snap {
            if phase != "idle" {
                let st = if phase == "starting" { "recording" } else { phase.as_str() };
                self.update_indicator_from_settings("dictation", st, 0.0, live_text);
                return;
            }
        }
        let meeting_active = self
            .meeting
            .try_lock()
            .ok()
            .and_then(|m| m.phase)
            .is_some_and(|p| matches!(p, MeetingPhase::Starting | MeetingPhase::Recording));
        if meeting_active {
            self.emit_meeting_indicator(0.0);
        } else {
            self.hide_indicator();
        }
    }

    pub fn select_microphone_from_indicator(&self, selection: &str) -> Result<()> {
        let trimmed = selection.trim();
        self.settings.apply_settings_patch(&json!({
            "microphoneSelection": trimmed,
        }))?;
        let (devices, routing) = self.resolve_mic_routing();
        let mic_opts: Vec<IndicatorMicOption> = devices
            .into_iter()
            .filter(|d| d.is_available)
            .map(|d| IndicatorMicOption {
                id: d.id,
                name: d.name,
                is_default: d.is_default,
            })
            .collect();
        if let Ok(mut g) = self.dictation.lock() {
            g.apply_microphone_pick(routing, mic_opts);
        }
        self.push("settings.changed", serde_json::to_value(self.full_settings_dto()).unwrap_or(Value::Null));
        self.emit_host(HostEvent::RefreshTrayMenu);
        self.refresh_active_indicator();
        Ok(())
    }

    pub fn reset_indicator_position(&self) -> Result<()> {
        self.settings.update(|s| {
            s.bottom_pill_position_x = None;
            s.bottom_pill_position_y = None;
            s.glass_circle_position_x = None;
            s.glass_circle_position_y = None;
            s.glass_orb_position_x = 0.5;
            s.glass_orb_position_y = 0.0;
        })?;
        if let Ok(dto) = serde_json::to_value(self.full_settings_dto()) {
            self.push("settings.changed", dto);
        }
        self.emit_host(HostEvent::RefreshTrayMenu);
        self.refresh_active_indicator();
        Ok(())
    }

    pub fn lock_dictation_hands_free(&self) {
        let is_recording = || self.dictation.lock().is_ok_and(|g| g.is_recording);
        if !is_recording() {
            return;
        }
        // The keyboard hook has to agree, or letting go of the trigger would still stop it.
        if let Ok(hh) = self.hotkey_handle.lock() {
            if hh.as_ref().is_some_and(|h| !h.lock_hands_free()) {
                return;
            }
        }
        let should_refresh = if let Ok(mut g) = self.dictation.lock() {
            if g.is_recording {
                g.locked = true;
                true
            } else {
                false
            }
        } else {
            false
        };
        if should_refresh {
            self.runaway_guard.set_hands_free_locked(true);
            self.refresh_active_indicator();
        }
    }

    pub fn paste_last_transcript(&self) -> Result<()> {
        let last = self
            .store
            .list_dictations(Some(1))?
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("No recent dictation available to paste."))?;
        let s = self.settings.snapshot();
        let paste_mode = PasteDeliveryMode::from_wire(&s.paste_delivery_mode);
        let outcome = deliver_text(
            &last.text,
            true,
            s.copy_to_clipboard_enabled,
            false,
            paste_mode,
        )?;
        if !outcome.pasted && outcome.copied_to_clipboard {
            let _ = copy_to_clipboard(&last.text);
        }
        Ok(())
    }

    pub fn suppress_word_learn(&self, spoken: &str, written: &str) {
        let _ = self.store.insert_dictionary_word(&crate::db::DictionaryWordRecord {
            id: Uuid::new_v4().to_string(),
            spoken: spoken.trim().to_string(),
            written: written.trim().to_string(),
            auto_learned: true,
            suppressed: true,
            created_at: Utc::now().to_rfc3339(),
        });
        self.push("feed.changed", Value::Null);
        self.restore_indicator_after_transient();
    }

    pub fn undo_word_learn(&self, spoken: &str, written: &str) {
        if let Ok(words) = self.store.list_dictionary_words(true) {
            for w in words {
                if w.spoken.eq_ignore_ascii_case(spoken.trim())
                    && w.written.eq_ignore_ascii_case(written.trim())
                {
                    let _ = self.store.delete_dictionary_word(&w.id);
                }
            }
        }
        self.push("feed.changed", Value::Null);
        self.restore_indicator_after_transient();
    }

    pub fn show_dictation_done(self: &Arc<Self>, label: String) {
        let s = self.settings.snapshot();
        let mut vis = IndicatorVisualState {
            kind: "dictation".to_string(),
            style: s.dictation_indicator_style.clone(),
            state: "done".to_string(),
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout.clone(),
            glass_orb_size: s.glass_orb_size.clone(),
            glass_orb_tint: s.glass_orb_tint.clone(),
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            done_text: Some(label),
            ..Default::default()
        };
        self.apply_indicator_layout_defaults(&mut vis, &s, false);
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_millis(1100)).await;
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if indicator_policy::should_auto_dismiss_transient(
                clear_state.indicator_epoch.load(Ordering::SeqCst),
                epoch,
                &phase,
            ) {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn show_dictation_error(self: &Arc<Self>, message: String) {
        let s = self.settings.snapshot();
        let lower = message.to_ascii_lowercase();
        let (title, action_label, action_kind) = if lower.contains("locked or sleeping") {
            // The microphone is fine, so don't send the user to pick another one.
            (
                "Dictation paused".to_string(),
                "Try again".to_string(),
                "retry".to_string(),
            )
        } else if lower.contains("model") || lower.contains("download") {
            (
                "Speech model needed".to_string(),
                "Open speech models".to_string(),
                "openModelsSettings".to_string(),
            )
        } else if lower.contains("microphone") || lower.contains("audio") || lower.contains("input") {
            (
                "Microphone issue".to_string(),
                "Choose microphone".to_string(),
                "openAudioSettings".to_string(),
            )
        } else {
            (
                "Dictation issue".to_string(),
                "Try again".to_string(),
                "retry".to_string(),
            )
        };
        let mut vis = IndicatorVisualState {
            kind: "dictation".to_string(),
            style: s.dictation_indicator_style.clone(),
            state: "error".to_string(),
            level: 0.0,
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout.clone(),
            glass_orb_size: s.glass_orb_size.clone(),
            glass_orb_tint: s.glass_orb_tint.clone(),
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            error_message: Some(message),
            error_title: Some(title),
            error_action_label: Some(action_label),
            error_action_kind: Some(action_kind),
            ..Default::default()
        };
        self.apply_indicator_layout_defaults(&mut vis, &s, false);
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_millis(4500)).await;
            // Its buttons stay put while the pointer is on them, and for a moment after.
            // Capped, so a lost "pointer left" message cannot pin it to the screen.
            for _ in 0..60 {
                if clear_state.indicator_epoch.load(Ordering::SeqCst) != epoch
                    || !clear_state.indicator_in_use.load(Ordering::SeqCst)
                {
                    break;
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if indicator_policy::should_auto_dismiss_transient(
                clear_state.indicator_epoch.load(Ordering::SeqCst),
                epoch,
                &phase,
            ) {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn show_paste_hint(self: &Arc<Self>, text: String) {
        let s = self.settings.snapshot();
        let vis = IndicatorVisualState {
            kind: "pasteHint".to_string(),
            style: s.dictation_indicator_style,
            state: "active".to_string(),
            text: Some(text),
            paste_hint_kind: Some("clipboard".to_string()),
            ..Default::default()
        };
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_secs(4)).await;
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if indicator_policy::should_auto_dismiss_transient(
                clear_state.indicator_epoch.load(Ordering::SeqCst),
                epoch,
                &phase,
            ) {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn format_recovery_snippet(text: &str) -> String {
        let normalized = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let mut chars = normalized.chars();
        let taken: String = chars.by_ref().take(71).collect();
        if chars.next().is_some() {
            format!("{taken}…")
        } else {
            normalized
        }
    }

    fn emit_paste_recovery_state(&self, reason: &str, text: &str, copied: bool) {
        let s = self.settings.snapshot();
        let mut vis = IndicatorVisualState {
            kind: "dictation".to_string(),
            style: s.dictation_indicator_style.clone(),
            state: "pasteRecovery".to_string(),
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout.clone(),
            glass_orb_size: s.glass_orb_size.clone(),
            glass_orb_tint: s.glass_orb_tint.clone(),
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            paste_recovery: Some(IndicatorPasteRecovery {
                reason: reason.to_string(),
                snippet: Self::format_recovery_snippet(text),
                copied,
            }),
            ..Default::default()
        };
        self.apply_indicator_layout_defaults(&mut vis, &s, false);
        self.emit_indicator(vis, true);
    }

    pub fn show_paste_recovery(&self, reason: &str, text: String, copied: bool) {
        if let Ok(mut g) = self.paste_recovery.lock() {
            *g = Some(PasteRecoveryState {
                text: text.clone(),
                reason: reason.to_string(),
                copied,
            });
        }
        self.emit_paste_recovery_state(reason, &text, copied);
    }

    pub fn copy_active_paste_recovery(&self) -> bool {
        let updated = if let Ok(mut g) = self.paste_recovery.lock() {
            if let Some(ref mut rec) = *g {
                let ok = copy_to_clipboard(&rec.text).is_ok();
                if ok {
                    rec.copied = true;
                }
                Some((rec.reason.clone(), rec.text.clone(), rec.copied, ok))
            } else {
                None
            }
        } else {
            None
        };
        if let Some((reason, text, copied, ok)) = updated {
            self.emit_paste_recovery_state(&reason, &text, copied);
            ok
        } else {
            false
        }
    }

    pub fn retry_active_paste_recovery(self: &Arc<Self>) -> bool {
        let snapshot = self
            .paste_recovery
            .lock()
            .ok()
            .and_then(|g| g.clone());
        let Some(rec) = snapshot else {
            return false;
        };
        let s = self.settings.snapshot();
        let paste_mode = PasteDeliveryMode::from_wire(&s.paste_delivery_mode);
        let outcome = deliver_text(
            &rec.text,
            true,
            s.copy_to_clipboard_enabled,
            s.auto_send_enabled,
            paste_mode,
        )
        .ok();
        let pasted = outcome.as_ref().is_some_and(|o| o.pasted);
        if pasted {
            if let Ok(mut g) = self.paste_recovery.lock() {
                *g = None;
            }
            self.show_dictation_done("Pasted".to_string());
        } else {
            let copied = rec.copied
                || outcome.as_ref().is_some_and(|o| o.copied_to_clipboard)
                || copy_to_clipboard(&rec.text).is_ok();
            if let Ok(mut g) = self.paste_recovery.lock() {
                if let Some(ref mut cur) = *g {
                    cur.copied = copied;
                }
            }
            self.emit_paste_recovery_state(&rec.reason, &rec.text, copied);
        }
        pasted
    }

    pub fn dismiss_paste_recovery(&self) {
        if let Ok(mut g) = self.paste_recovery.lock() {
            *g = None;
        }
        self.restore_indicator_after_transient();
    }

    pub fn switch_to_fallback_dictation_model(self: &Arc<Self>) -> Result<()> {
        let active_id = self.active_dictation_model_id();
        let catalog = dictation_model_catalog();
        let fallback = catalog
            .iter()
            .find(|m| m.id != active_id && self.stt.is_loaded(m.id))
            .or_else(|| {
                catalog.iter().find(|m| {
                    m.id != active_id && is_dictation_model_downloaded(&self.paths.models_dir, m.id)
                })
            })
            .ok_or_else(|| anyhow!("No downloaded fallback speech model available"))?;
        self.select_dictation_model(fallback.id)
    }

    pub fn show_runaway_notice(
        self: &Arc<Self>,
        title: String,
        detail: String,
        saved_to_history: bool,
    ) {
        let s = self.settings.snapshot();
        let vis = IndicatorVisualState {
            kind: "notice".to_string(),
            style: s.dictation_indicator_style,
            state: "active".to_string(),
            notice_title: Some(title),
            notice_detail: Some(detail),
            notice_saved: Some(saved_to_history),
            ..Default::default()
        };
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_secs(4)).await;
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if indicator_policy::should_auto_dismiss_transient(
                clear_state.indicator_epoch.load(Ordering::SeqCst),
                epoch,
                &phase,
            ) {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn is_dictation_idle(&self) -> bool {
        self.dictation
            .lock()
            .map(|g| !g.is_recording && g.phase == "idle")
            .unwrap_or(false)
    }

    pub fn handle_pairing_completed(&self, payload: CommandPairingPayload) {
        self.emit_host(HostEvent::ShowMain {
            route: Some(json!({ "screen": "settings", "section": "commands" })),
        });
        self.push_to(
            Surface::Main,
            "commands.pairing",
            serde_json::to_value(payload).unwrap_or(Value::Null),
        );
    }

    pub fn handle_incoming_url(self: &Arc<Self>, raw_url: &str) {
        let trimmed = raw_url.trim();
        let lower = trimmed.to_ascii_lowercase();
        if !lower.starts_with("resonant://") && !lower.starts_with("resonantmac://") {
            return;
        }
        if lower.contains("://commands") {
            match self.command_pairing.handle_deeplink_url(trimmed) {
                Ok(_) => {}
                Err(err) => {
                    warn!(error = %err, "Failed handling command pairing deep link");
                    self.emit_host(HostEvent::ShowMain {
                        route: Some(json!({ "screen": "settings", "section": "commands" })),
                    });
                }
            }
        } else {
            self.emit_host(HostEvent::ShowMain { route: None });
        }
    }

    pub fn show_command_thinking(
        &self,
        agent_name: &str,
        preset: Option<&str>,
        note: &str,
        step_count: usize,
        run_id: &str,
    ) {
        if !self.is_dictation_idle() {
            return;
        }
        let s = self.settings.snapshot();
        let vis = IndicatorVisualState {
            kind: "dictation".to_string(),
            style: s.dictation_indicator_style,
            state: "processing".to_string(),
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout,
            glass_orb_size: s.glass_orb_size,
            glass_orb_tint: s.glass_orb_tint,
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            mode: Some("command".to_string()),
            processing_stage: Some(note.to_string()),
            command_agent_name: Some(agent_name.to_string()),
            command_agent_preset: preset.map(ToOwned::to_owned),
            command_step_note: Some(note.to_string()),
            command_step_count: Some(step_count),
            command_run_id: Some(run_id.to_string()),
            ..Default::default()
        };
        self.emit_indicator(vis, true);
    }

    pub fn show_command_reply(
        self: &Arc<Self>,
        agent_name: &str,
        preset: Option<&str>,
        reply_text: &str,
        item_id: &str,
        success: bool,
    ) {
        let trimmed = reply_text.trim();
        if trimmed.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.last_command_reply.lock() {
            *guard = Some((item_id.to_string(), trimmed.to_string()));
        }
        let s = self.settings.snapshot();
        if success && s.ai_command_reply_mode == "openApp" {
            self.emit_host(HostEvent::ShowMain {
                route: Some(json!({ "screen": "commands", "itemId": item_id })),
            });
            if self.is_dictation_idle() {
                self.show_dictation_done(format!("{agent_name} replied"));
            }
            return;
        }
        if !self.is_dictation_idle() {
            return;
        }
        let is_long = trimmed.chars().count() > 180 || trimmed.lines().count() > 2;
        let vis = IndicatorVisualState {
            kind: "commandReply".to_string(),
            style: s.dictation_indicator_style,
            state: if success { "done" } else { "error" }.to_string(),
            hue: s.dictation_orb_hue,
            bottom_pill_layout: s.bottom_pill_layout,
            glass_orb_size: s.glass_orb_size,
            glass_orb_tint: s.glass_orb_tint,
            glass_orb_opacity: s.glass_orb_opacity,
            glass_orb_position_x: s.glass_orb_position_x,
            glass_orb_position_y: s.glass_orb_position_y,
            command_agent_name: Some(agent_name.to_string()),
            command_agent_preset: preset.map(ToOwned::to_owned),
            command_reply_text: Some(trimmed.to_string()),
            command_reply_is_long: Some(is_long),
            command_item_id: Some(item_id.to_string()),
            ..Default::default()
        };
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        let expected_item = item_id.to_string();
        let wait_secs = if is_long { 30 } else { 20 };
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_secs(wait_secs)).await;
            let still_same = clear_state
                .last_command_reply
                .lock()
                .map(|g| g.as_ref().is_some_and(|(id, _)| id == &expected_item))
                .unwrap_or(false);
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if still_same
                && indicator_policy::should_auto_dismiss_transient(
                    clear_state.indicator_epoch.load(Ordering::SeqCst),
                    epoch,
                    &phase,
                )
            {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn cancel_active_command_run(&self) {
        if let Ok(mut guard) = self.active_command_run.lock() {
            if let Some(run) = guard.take() {
                let _ = run.cancel_tx.send(true);
            }
        }
        if self.is_dictation_idle() {
            self.restore_indicator_after_transient();
        }
    }

    pub fn dismiss_command_reply_indicator(&self) {
        if let Ok(mut guard) = self.last_command_reply.lock() {
            *guard = None;
        }
        if self.is_dictation_idle() {
            self.restore_indicator_after_transient();
        }
    }

    pub fn copy_last_command_reply(&self) -> bool {
        let text = self
            .last_command_reply
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|(_, t)| t.clone()));
        if let Some(text) = text {
            return copy_to_clipboard(&text).is_ok();
        }
        false
    }

    pub fn paste_last_command_reply(&self) -> bool {
        let text = self
            .last_command_reply
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|(_, t)| t.clone()));
        if let Some(text) = text {
            if let Ok(outcome) = deliver_text(&text, true, true, false, PasteDeliveryMode::Automatic) {
                return outcome.pasted || outcome.copied_to_clipboard;
            }
        }
        false
    }

    pub fn open_command_reply_in_main(&self, item_id: Option<&str>) {
        let fallback_id = self
            .last_command_reply
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|(id, _)| id.clone()));
        let resolved_id = item_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or(fallback_id);
        let route = if let Some(id) = resolved_id {
            json!({ "screen": "commands", "itemId": id })
        } else {
            json!({ "screen": "commands" })
        };
        self.emit_host(HostEvent::ShowMain { route: Some(route) });
        if self.is_dictation_idle() {
            self.hide_indicator();
        }
    }

    pub fn show_word_learn(self: &Arc<Self>, spoken: String, written: String, count: u32) {
        let s = self.settings.snapshot();
        if s.hipaa_mode {
            return;
        }
        let vis = IndicatorVisualState {
            kind: "wordLearn".to_string(),
            style: s.dictation_indicator_style,
            state: "active".to_string(),
            spoken: Some(spoken),
            written: Some(written),
            count: Some(count),
            word_learn_kind: Some("confirm".to_string()),
            word_learn_duration_ms: Some(8000),
            ..Default::default()
        };
        let epoch = self.emit_indicator(vis, true);
        let clear_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(Duration::from_secs(8)).await;
            let phase = clear_state
                .dictation
                .lock()
                .map(|g| g.phase.clone())
                .unwrap_or_default();
            if indicator_policy::should_auto_dismiss_transient(
                clear_state.indicator_epoch.load(Ordering::SeqCst),
                epoch,
                &phase,
            ) {
                clear_state.restore_indicator_after_transient();
            }
        });
    }

    pub fn enrich_meeting_detail(&self, detail: &mut crate::db::MeetingDetail) {
        let s = self.settings.snapshot();
        detail.meeting_tags_enabled = Some(s.labs_meeting_tags_enabled);
        detail.voice_id_enabled = Some(s.meeting_voiceprint_learning_enabled);
    }

    pub fn emit_meeting_indicator(&self, level: f64) {
        let s = self.settings.snapshot();
        if s.meeting_indicator_style == "screenEdge" {
            let companion_open = self
                .companion
                .try_lock()
                .map(|c| c.mode != CompanionMode::Closed)
                .unwrap_or(false);
            if companion_open {
                // Screen-edge meetings are rendered directly by the WebView2 Companion dock.
                return;
            }
        }
        let snap = self.meeting.try_lock().ok().and_then(|m| {
            let phase = m.phase?;
            if !matches!(phase, MeetingPhase::Starting | MeetingPhase::Recording) {
                return None;
            }
            Some((
                phase.wire().to_string(),
                m.title.clone(),
                m.active_seconds(),
                m.paused,
            ))
        });
        let Some((phase_str, title, duration_seconds, paused)) = snap else {
            return;
        };
        let vis = IndicatorVisualState {
            kind: "meeting".to_string(),
            style: s.meeting_indicator_style,
            state: "recording".to_string(),
            level: level.clamp(0.0, 1.0),
            phase: Some(phase_str),
            title,
            duration_seconds: Some(duration_seconds),
            muted: Some(false),
            paused: Some(paused),
            ..Default::default()
        };
        self.emit_indicator(vis, false);
    }

    pub fn is_logged_in(&self) -> bool {
        let has_token = self
            .settings
            .get_secret(SECRET_CONVEX_TOKEN)
            .ok()
            .flatten()
            .map(|t| !t.trim().is_empty())
            .unwrap_or(false);
        has_token || self.settings.snapshot().user_id.is_some()
    }

    pub fn resolve_mic_routing(&self) -> (Vec<AudioInputDevice>, MicrophoneRoutingResult) {
        let s = self.settings.snapshot();
        let devices = enumerate_capture_devices();
        let selection = if let Some(uid) = s.input_device_uid.as_deref().filter(|v| !v.is_empty()) {
            MicrophoneSelection::Device(uid.to_string())
        } else if s.follow_system_microphone {
            MicrophoneSelection::SystemDefault
        } else {
            MicrophoneSelection::from_setting_str(&s.microphone_selection)
        };
        let routing = resolve_microphone_routing(
            &devices,
            &selection,
            &s.microphone_priority_uids,
            &s.microphone_device_names,
        );
        (devices, routing)
    }

    pub fn full_settings_dto(&self) -> FullSettings {
        let s = self.settings.snapshot();
        let (devices, routing) = self.resolve_mic_routing();
        let available_mics: Vec<MicOption> = devices
            .iter()
            .filter(|d| d.is_available)
            .map(|d| MicOption {
                uid: d.id.clone(),
                name: d.name.clone(),
            })
            .collect();

        let templates: Vec<TemplateOption> = self
            .template_store
            .read()
            .map(|ts| {
                ts.all_templates()
                    .into_iter()
                    .map(|t| TemplateOption {
                        id: t.id,
                        name: t.name,
                    })
                    .collect()
            })
            .unwrap_or_default();

        let dictations = self.store.list_dictations(None).unwrap_or_default();
        let memos = self.store.list_memos(None).unwrap_or_default();
        let total_words: u64 = dictations
            .iter()
            .map(|d| d.word_count.max(0) as u64)
            .sum::<u64>()
            + memos
                .iter()
                .map(|m| m.word_count.max(0) as u64)
                .sum::<u64>();

        let (local_api_port, local_api_running) = match self.local_api.lock() {
            Ok(g) => match &*g {
                Some(h) => (h.port, true),
                None => (crate::api::http_server::DEFAULT_LOCAL_API_PORT, false),
            },
            Err(_) => (crate::api::http_server::DEFAULT_LOCAL_API_PORT, false),
        };

        let ctx = FullSettingsRuntimeContext {
            available_mics,
            available_displays: crate::win32::window_chrome::enumerate_displays(),
            templates,
            calendar_authorized: s.meeting_use_calendar_hints,
            is_logged_in: self.is_logged_in(),
            has_hardware_notch: false,
            total_words,
            resolved_input_device_name: routing.resolved_device_name,
            input_routing_message: routing.input_routing_message,
            is_lid_closed: false,
            local_api_port,
            local_api_running,
        };
        self.settings.full_settings(&ctx)
    }

    pub fn ai_config(&self) -> AIEngineConfig {
        let s = self.settings.snapshot();
        self.ai_config_from_settings(&s)
    }

    fn ai_config_from_settings(&self, s: &crate::settings::PersistedSettings) -> AIEngineConfig {
        let byok_api_key = self
            .settings
            .get_secret(SECRET_BYOK_API_KEY)
            .ok()
            .flatten()
            .unwrap_or_default();
        let local_api_key = self
            .settings
            .get_secret(SECRET_LOCAL_AI_API_KEY)
            .ok()
            .flatten()
            .unwrap_or_default();
        AIEngineConfig {
            mode: AIProcessingMode::from_wire(&s.ai_processing_mode),
            dictation_cleanup_enabled: s.ai_dictation_cleanup_enabled,
            use_cli_in_auto: s.ai_use_cli_in_auto,
            preferred_cli: s.ai_preferred_cli.clone(),
            byok_provider: AIBYOKProvider::from_wire(&s.ai_byok_provider),
            byok_model: s.ai_byok_model.clone(),
            byok_base_url: s.ai_byok_base_url.clone(),
            byok_api_key,
            local_preset: LocalAIProviderPreset::from_wire(&s.local_ai_provider_preset),
            local_endpoint_url: s.local_ai_endpoint_url.clone(),
            local_model_name: s.local_ai_model_name.clone(),
            local_api_key,
            hipaa_mode: s.hipaa_mode,
        }
    }

    pub fn sync_local_api_server(&self) {
        let s = self.settings.snapshot();
        if let Ok(mut guard) = self.local_api.lock() {
            if let Some(ref handle) = *guard {
                handle.set_hipaa_mode(s.hipaa_mode);
            }
            if s.local_api_enabled && guard.is_none() {
                let cfg = LocalApiConfig {
                    dot_resonant_dir: self.paths.user_dir.clone(),
                    db_path: self.paths.db_path.clone(),
                    archive_dir: self.paths.archive_dir.clone(),
                    hipaa_mode: s.hipaa_mode,
                    port: crate::api::http_server::DEFAULT_LOCAL_API_PORT,
                };
                let rt = self.tokio_rt.clone();
                let res = tokio::task::block_in_place(|| rt.block_on(start_local_api_server(cfg)));
                match res {
                    Ok(handle) => {
                        info!(port = handle.port, "Started Windows Local API server");
                        *guard = Some(handle);
                    }
                    Err(err) => {
                        warn!(error = %err, "Failed starting Local API server");
                    }
                }
            } else if !s.local_api_enabled && guard.is_some() {
                *guard = None;
                info!("Stopped Windows Local API server");
            }
        }
    }

    pub fn sync_remote_mcp(&self) {
        let s = self.settings.snapshot();
        let cf_token = self
            .settings
            .get_secret(SECRET_REMOTE_MCP_CF_TOKEN)
            .ok()
            .flatten()
            .filter(|v| !v.trim().is_empty());
        let mode = RemoteMCPMode::from_wire(&s.remote_mcp_mode);
        self.remote_mcp.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: self.paths.user_dir.clone(),
            db_path: self.paths.db_path.clone(),
            archive_dir: self.paths.archive_dir.clone(),
            enabled: s.remote_mcp_enabled,
            mode,
            custom_public_url: s.remote_mcp_custom_url,
            cloudflare_tunnel_token: cf_token,
            secret_path_enabled: s.remote_mcp_secret_path_enabled,
            hipaa_mode: s.hipaa_mode,
        });
    }

    pub fn remote_mcp_status_dto(&self) -> RemoteMCPStatusDTO {
        let s = self.settings.snapshot();
        let has_cf_token = self
            .settings
            .get_secret(SECRET_REMOTE_MCP_CF_TOKEN)
            .ok()
            .flatten()
            .is_some_and(|v| !v.trim().is_empty());
        self.remote_mcp.status_dto(
            s.remote_mcp_enabled,
            RemoteMCPMode::from_wire(&s.remote_mcp_mode),
            &s.remote_mcp_custom_url,
            s.remote_mcp_secret_path_enabled,
            has_cf_token,
            s.hipaa_mode,
        )
    }

    pub fn remote_mcp_status_value(&self) -> Value {
        serde_json::to_value(self.remote_mcp_status_dto()).unwrap_or_else(|_| json!({}))
    }

    pub async fn remote_mcp_status_value_async(self: &Arc<Self>) -> Value {
        let st = Arc::clone(self);
        tokio::task::spawn_blocking(move || st.remote_mcp_status_value())
            .await
            .unwrap_or_else(|_| json!({}))
    }

    pub fn models_snapshot(&self) -> ModelsSnapshot {
        let (
            s,
            has_active_dictation_dl,
            dl_dict,
            dl_meet,
            dl_spk,
            is_meeting_downloading,
            dictation_active_ids,
            dictation_loading_id,
        ) = match self.downloads.lock() {
            Ok(d) => (
                self.settings.snapshot(),
                !d.dictation_active.is_empty(),
                d.dictation_status.clone(),
                d.meeting_status.clone(),
                d.speaker_status.clone(),
                !d.meeting_active.is_empty(),
                d.dictation_active.keys().cloned().collect::<HashSet<String>>(),
                d.dictation_loading.as_ref().map(|(id, _)| id.clone()),
            ),
            Err(_) => (
                self.settings.snapshot(),
                false,
                HashMap::new(),
                HashMap::new(),
                HashMap::new(),
                false,
                HashSet::new(),
                None,
            ),
        };
        let active_id = if s.selected_model_id.is_empty() {
            None
        } else {
            Some(s.selected_model_id.clone())
        };
        let active_meeting_backend_id = if s.meeting_transcription_backend.is_empty() {
            DEFAULT_MEETING_BACKEND_ID.to_string()
        } else {
            s.meeting_transcription_backend.clone()
        };
        let is_dictation_busy = has_active_dictation_dl
            || self
                .dictation
                .lock()
                .map(|d| d.is_recording || d.phase == "transcribing")
                .unwrap_or(false);
        let is_meeting_recording = self
            .meeting
            .lock()
            .map(|m| m.is_recording())
            .unwrap_or(false);

        let dictation = dictation_model_catalog()
            .into_iter()
            .map(|spec| {
                let is_downloaded = is_dictation_model_downloaded(&self.paths.models_dir, spec.id);
                let is_loaded = self.stt.is_loaded(spec.id);
                let dl = dl_dict.get(spec.id);
                let is_loading = dictation_loading_id.as_deref() == Some(spec.id);
                let is_downloading = is_loading
                    || dictation_active_ids.contains(spec.id)
                    || dl
                        .map(|v| v.error.is_none() && v.status_text.is_some() && !is_downloaded)
                        .unwrap_or(false);
                DictationModelDTO {
                    id: spec.id.to_string(),
                    display_name: spec.display_name.to_string(),
                    description: spec.description.to_string(),
                    size_bytes: spec.size_bytes,
                    size_label: format_model_size(spec.size_bytes),
                    is_active: active_id.as_deref() == Some(spec.id),
                    is_downloaded,
                    is_loaded,
                    is_downloading,
                    download_progress: if is_downloaded {
                        1.0
                    } else {
                        dl.map(|v| v.progress).unwrap_or(0.0)
                    },
                    status_text: dl
                        .and_then(|v| v.status_text.clone())
                        .or_else(|| {
                            is_loading
                                .then(|| onboarding_gate::LOADING_MODEL_STATUS.to_string())
                        }),
                    error: dl.and_then(|v| v.error.clone()),
                    model_url: Some(spec.model_url.to_string()),
                    supported_language_count: spec.supported_languages.len(),
                    supports_auto_language: spec.supports_auto_language,
                    maker: spec.maker.to_string(),
                    supported_languages: spec
                        .supported_languages
                        .iter()
                        .map(|x| x.to_string())
                        .collect(),
                }
            })
            .collect();

        let meeting = meeting_backend_catalog()
            .into_iter()
            .map(|spec| {
                let is_downloaded =
                    is_meeting_backend_downloaded(&self.paths.models_dir, spec.id);
                let dl = dl_meet.get(spec.id);
                let is_downloading = self
                    .downloads
                    .lock()
                    .map(|d| d.meeting_active.contains_key(spec.id))
                    .unwrap_or(false);
                let supported_languages = spec
                    .shared_dictation_model_id
                    .and_then(dictation_model_spec)
                    .map(|d| {
                        d.supported_languages
                            .iter()
                            .map(|x| x.to_string())
                            .collect()
                    })
                    .unwrap_or_default();

                MeetingModelDTO {
                    id: spec.id.to_string(),
                    display_name: spec.display_name.to_string(),
                    description: spec.description.to_string(),
                    size_label: spec.size_label.to_string(),
                    is_active: active_meeting_backend_id == spec.id,
                    is_default: spec.is_default,
                    is_downloaded,
                    is_downloading,
                    download_progress: if is_downloaded {
                        1.0
                    } else {
                        dl.map(|v| v.progress).unwrap_or(0.0)
                    },
                    shares_memory: spec.shares_memory,
                    unavailable_reason: spec.unavailable_reason.map(String::from),
                    note: spec.note.map(String::from),
                    error: dl.and_then(|v| v.error.clone()),
                    maker: spec.maker.to_string(),
                    supported_languages,
                }
            })
            .collect();

        let speakers = speaker_model_catalog()
            .into_iter()
            .map(|spec| {
                let is_downloaded =
                    is_speaker_model_downloaded(&self.paths.models_dir, spec.id);
                let dl = dl_spk.get(spec.id);
                let is_downloading = self
                    .downloads
                    .lock()
                    .map(|d| d.speaker_active.contains_key(spec.id))
                    .unwrap_or(false);
                SpeakerModelDTO {
                    id: spec.id.to_string(),
                    display_name: spec.display_name.to_string(),
                    description: spec.description.to_string(),
                    size_label: spec.size_label.to_string(),
                    is_downloaded,
                    is_downloading,
                    download_progress: if is_downloaded {
                        1.0
                    } else {
                        dl.map(|v| v.progress).unwrap_or(0.0)
                    },
                    error: dl.and_then(|v| v.error.clone()),
                }
            })
            .collect();

        ModelsSnapshot {
            active_dictation_model_id: active_id,
            is_dictation_busy,
            dictation,
            active_meeting_backend_id,
            is_meeting_recording,
            is_meeting_downloading,
            meeting,
            speakers,
        }
    }

    pub fn spawn_download_dictation_model(self: &Arc<Self>, model_id: &str) {
        self.spawn_download_dictation_model_with_source(
            model_id,
            indicator_policy::ModelPreparationSource::Settings,
        );
    }

    fn emit_model_prepare_started(
        &self,
        model_id: &str,
        source: indicator_policy::ModelPreparationSource,
        phase: &str,
        download_required: bool,
    ) {
        self.analytics.capture(
            "model_prepare_started",
            build_props([
                ("schema_version", json!(1)),
                (
                    "model_family",
                    json!(AnalyticsSanitizer::classify_model_family(model_id)),
                ),
                ("source", json!(source.as_analytics_str())),
                ("phase", json!(phase)),
                ("download_required", json!(download_required)),
            ]),
        );
    }

    fn emit_model_prepare_finished(
        &self,
        model_id: &str,
        source: indicator_policy::ModelPreparationSource,
        phase: &str,
        download_required: bool,
        download_performed: bool,
        started: Instant,
        error_kind: Option<&str>,
    ) {
        let duration_ms = started.elapsed().as_millis() as u64;
        let mut props = build_props([
            ("schema_version", json!(1)),
            (
                "model_family",
                json!(AnalyticsSanitizer::classify_model_family(model_id)),
            ),
            ("source", json!(source.as_analytics_str())),
            ("phase", json!(phase)),
            ("download_required", json!(download_required)),
            ("download_performed", json!(download_performed)),
            ("duration_ms", json!(duration_ms)),
        ]);
        if let Some(kind) = error_kind {
            props.insert("error_kind".to_string(), json!(kind));
            self.analytics.capture("model_prepare_failed", props);
        } else {
            self.analytics.capture("model_prepare_succeeded", props);
        }
    }

    fn reserve_preload_under_lock(
        &self,
        dl: &mut DownloadTrackingState,
        id: &str,
        source: indicator_policy::ModelPreparationSource,
    ) -> std::result::Result<Option<(u64, Option<bool>)>, String> {
        match self.stt.reserve_or_join_preload(id) {
            Ok(PreloadReservation::AlreadyLoaded(_)) => {
                dl.clear_dictation_ready_state(id);
                Ok(None)
            }
            Ok(PreloadReservation::Start {
                attempt_id,
                prefer_gpu,
            }) => {
                dl.set_dictation_loading_state(id, source, attempt_id);
                Ok(Some((attempt_id, Some(prefer_gpu))))
            }
            Ok(PreloadReservation::Join { attempt_id }) => {
                dl.set_dictation_loading_state(id, source, attempt_id);
                Ok(Some((attempt_id, None)))
            }
            Err(err) => {
                let msg = err.to_string();
                dl.record_dictation_load_error(id, msg.clone());
                Err(msg)
            }
        }
    }

    fn prepare_preload_after_download(
        &self,
        id: &str,
        source: indicator_policy::ModelPreparationSource,
        cancel: &DownloadCancelToken,
    ) -> DownloadPreloadPlan {
        let Ok(mut dl) = self.downloads.lock() else {
            return DownloadPreloadPlan::Failed("Downloads mutex poisoned".to_string());
        };
        let is_current = dl
            .dictation_active
            .get(id)
            .is_some_and(|cur| cur.is_same(cancel));
        if !is_current || cancel.is_cancelled() {
            return DownloadPreloadPlan::Skip;
        }
        dl.dictation_active.remove(id);
        if self.active_dictation_model_id() != id {
            dl.dictation_source.remove(id);
            dl.dictation_status.insert(
                id.to_string(),
                DownloadStatus {
                    progress: 1.0,
                    status_text: None,
                    error: None,
                    phase: DownloadPhase::Finalizing,
                },
            );
            return DownloadPreloadPlan::Skip;
        }
        match self.reserve_preload_under_lock(&mut dl, id, source) {
            Ok(None) => DownloadPreloadPlan::AlreadyLoaded,
            Ok(Some((attempt_id, prefer_gpu))) => DownloadPreloadPlan::Run {
                attempt_id,
                prefer_gpu,
            },
            Err(msg) => DownloadPreloadPlan::Failed(msg),
        }
    }

    fn record_dictation_download_progress(
        &self,
        id: &str,
        cancel: &DownloadCancelToken,
        prog: crate::models::DownloadProgress,
    ) -> bool {
        let Ok(mut dl) = self.downloads.lock() else {
            return false;
        };
        if cancel.is_cancelled()
            || !dl
                .dictation_active
                .get(id)
                .is_some_and(|cur| cur.is_same(cancel))
        {
            return false;
        }
        dl.dictation_status.insert(
            id.to_string(),
            DownloadStatus {
                progress: prog.fraction,
                status_text: Some(prog.status_text),
                error: None,
                phase: prog.phase,
            },
        );
        true
    }

    fn plan_preload_under_lock(
        &self,
        dl: &mut DownloadTrackingState,
        id: &str,
        source: indicator_policy::ModelPreparationSource,
    ) -> (SpawnPreloadPlan, Option<u64>) {
        let cancelled_other = dl.cancel_other_loading(id);
        let plan = if dl.dictation_active.contains_key(id)
            || dl
                .dictation_loading
                .as_ref()
                .is_some_and(|(cur, _)| cur == id)
        {
            SpawnPreloadPlan::AlreadyActiveOrLoading
        } else {
            match self.reserve_preload_under_lock(dl, id, source) {
                Ok(None) => SpawnPreloadPlan::AlreadyLoaded,
                Ok(Some((attempt_id, prefer_gpu))) => SpawnPreloadPlan::Run {
                    attempt_id,
                    prefer_gpu,
                },
                Err(msg) => SpawnPreloadPlan::Failed(msg),
            }
        };
        (plan, cancelled_other)
    }

    fn finish_spawn_preload_plan(
        self: &Arc<Self>,
        id: String,
        source: indicator_policy::ModelPreparationSource,
        plan: SpawnPreloadPlan,
    ) {
        match plan {
            SpawnPreloadPlan::StaleSelection => {}
            SpawnPreloadPlan::AlreadyActiveOrLoading => {
                self.push(
                    "models.changed",
                    serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
                );
                self.push_onboarding_changed();
                self.refresh_idle_indicator_if_applicable();
            }
            SpawnPreloadPlan::AlreadyLoaded => {
                self.mark_local_model_loaded();
                self.push(
                    "models.changed",
                    serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
                );
                self.push_onboarding_changed();
                self.refresh_idle_indicator_if_applicable();
            }
            SpawnPreloadPlan::Run {
                attempt_id,
                prefer_gpu,
            } => {
                self.push(
                    "models.changed",
                    serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
                );
                self.push_onboarding_changed();
                self.refresh_idle_indicator_if_applicable();

                let stt_this = Arc::clone(self);
                self.tokio_rt.spawn(async move {
                    stt_this
                        .run_preload_and_record(&id, source, attempt_id, prefer_gpu)
                        .await;
                    stt_this.push(
                        "models.changed",
                        serde_json::to_value(stt_this.models_snapshot()).unwrap_or(Value::Null),
                    );
                    stt_this.push_onboarding_changed();
                    stt_this.refresh_idle_indicator_if_applicable();
                });
            }
            SpawnPreloadPlan::Failed(msg) => {
                let started = Instant::now();
                let kind = AnalyticsSanitizer::classify_model_error_kind(&msg);
                self.emit_model_prepare_started(&id, source, "load", false);
                self.emit_model_prepare_finished(
                    &id,
                    source,
                    "load",
                    false,
                    false,
                    started,
                    Some(kind),
                );
                self.push(
                    "models.changed",
                    serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
                );
                self.push_onboarding_changed();
                self.refresh_idle_indicator_if_applicable();
            }
        }
    }

    pub fn spawn_download_dictation_model_with_source(
        self: &Arc<Self>,
        model_id: &str,
        source: indicator_policy::ModelPreparationSource,
    ) {
        let id = model_id.to_string();
        if dictation_model_spec(&id).is_none() {
            return;
        }

        let cancel = DownloadCancelToken::new();
        let (already_active, dl_snapshot) = {
            let mut dl = self.downloads.lock().expect("downloads lock poisoned");
            let _ = self.settings.update(|s| {
                s.selected_model_id = id.clone();
            });
            if let Some(attempt_id) = dl.cancel_other_loading(&id) {
                self.stt.cancel_preload_attempt(attempt_id);
            }
            if dl.dictation_active.contains_key(&id) {
                (true, ())
            } else {
                dl.dictation_active.insert(id.clone(), cancel.clone());
                dl.dictation_source.insert(id.clone(), source);
                dl.dictation_status.insert(
                    id.clone(),
                    DownloadStatus {
                        progress: 0.0,
                        status_text: Some("Starting download…".to_string()),
                        error: None,
                        phase: DownloadPhase::Preparing,
                    },
                );
                (false, ())
            }
        };
        let _ = dl_snapshot;
        self.push("models.changed", serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null));
        self.push("onboarding.changed", serde_json::to_value(self.onboarding_snapshot_dto()).unwrap_or(Value::Null));
        self.refresh_idle_indicator_if_applicable();
        if already_active {
            return;
        }

        let this = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            this.emit_model_prepare_started(&id, source, "download", true);
            let dl_started = Instant::now();
            let progress_state = Arc::clone(&this);
            let progress_id = id.clone();
            let progress_cancel = cancel.clone();
            let throttle = Mutex::new((None::<Instant>, None::<DownloadPhase>));
            let cb = Arc::new(move |prog: crate::models::DownloadProgress| {
                let phase = prog.phase;
                let fraction = prog.fraction;
                if !progress_state.record_dictation_download_progress(
                    &progress_id,
                    &progress_cancel,
                    prog,
                ) {
                    return;
                }
                progress_state.push(
                    "models.changed",
                    serde_json::to_value(progress_state.models_snapshot()).unwrap_or(Value::Null),
                );
                progress_state.push(
                    "onboarding.changed",
                    serde_json::to_value(progress_state.onboarding_snapshot_dto()).unwrap_or(Value::Null),
                );
                progress_state.maybe_refresh_transfer_indicator(&throttle, phase, fraction);
            });

            let result = this
                .downloader
                .download_dictation_model(&id, cancel.clone(), Some(cb))
                .await;

            match result {
                Ok(_) => {
                    this.emit_model_prepare_finished(
                        &id,
                        source,
                        "download",
                        true,
                        true,
                        dl_started,
                        None,
                    );
                    match this.prepare_preload_after_download(&id, source, &cancel) {
                        DownloadPreloadPlan::Skip => {}
                        DownloadPreloadPlan::AlreadyLoaded => {
                            this.mark_local_model_loaded();
                        }
                        DownloadPreloadPlan::Run {
                            attempt_id,
                            prefer_gpu,
                        } => {
                            this.push(
                                "models.changed",
                                serde_json::to_value(this.models_snapshot()).unwrap_or(Value::Null),
                            );
                            this.push_onboarding_changed();
                            this.refresh_idle_indicator_if_applicable();
                            this.run_preload_and_record(&id, source, attempt_id, prefer_gpu)
                                .await;
                        }
                        DownloadPreloadPlan::Failed(msg) => {
                            let started = Instant::now();
                            let kind = AnalyticsSanitizer::classify_model_error_kind(&msg);
                            this.emit_model_prepare_started(&id, source, "load", false);
                            this.emit_model_prepare_finished(
                                &id,
                                source,
                                "load",
                                false,
                                false,
                                started,
                                Some(kind),
                            );
                        }
                    }
                }
                Err(err) => {
                    let err_kind = AnalyticsSanitizer::classify_model_error_kind(&err.to_string());
                    if !cancel.is_cancelled() {
                        send_windows_toast(
                            "Speech model download failed",
                            &format!("Couldn't download {id}. {err}"),
                            None,
                        );
                    }
                    if let Ok(mut dl) = this.downloads.lock() {
                        if dl
                            .dictation_active
                            .get(&id)
                            .is_some_and(|cur| cur.is_same(&cancel))
                        {
                            dl.dictation_active.remove(&id);
                            dl.dictation_source.remove(&id);
                            dl.dictation_status.insert(
                                id.clone(),
                                DownloadStatus {
                                    progress: 0.0,
                                    status_text: None,
                                    error: Some(err.to_string()),
                                    phase: DownloadPhase::Preparing,
                                },
                            );
                        }
                    }
                    this.emit_model_prepare_finished(
                        &id,
                        source,
                        "download",
                        true,
                        true,
                        dl_started,
                        Some(err_kind),
                    );
                }
            }

            this.push("models.changed", serde_json::to_value(this.models_snapshot()).unwrap_or(Value::Null));
            this.push("onboarding.changed", serde_json::to_value(this.onboarding_snapshot_dto()).unwrap_or(Value::Null));
            this.refresh_idle_indicator_if_applicable();
        });
    }

    async fn run_preload_and_record(
        self: &Arc<Self>,
        id: &str,
        source: indicator_policy::ModelPreparationSource,
        attempt_id: u64,
        prefer_gpu: Option<bool>,
    ) -> bool {
        self.emit_model_prepare_started(id, source, "load", false);
        let load_started = Instant::now();
        let display_name = dictation_model_spec(id)
            .map(|s| s.display_name)
            .unwrap_or(id);

        let stt_this = Arc::clone(self);
        let load_id = id.to_string();
        let preload_res = onboarding_gate::preload_model_with_timeout(
            onboarding_gate::MODEL_LOAD_TIMEOUT,
            display_name,
            move || match prefer_gpu {
                Some(gpu) => stt_this.stt.preload_attempt(&load_id, attempt_id, gpu),
                None => stt_this.stt.wait_for_attempt_timeout(
                    &load_id,
                    attempt_id,
                    onboarding_gate::MODEL_LOAD_TIMEOUT,
                ),
            },
        )
        .await;
        if preload_res.is_err() {
            self.stt.cancel_preload_attempt(attempt_id);
        }
        let preload_ok = preload_res.is_ok();
        let preload_err_kind = preload_res.as_ref().err().map(|(kind, _)| *kind);
        let mut was_loading = false;
        if let Ok(mut dl) = self.downloads.lock() {
            was_loading = dl
                .dictation_loading
                .as_ref()
                .is_some_and(|(cur, _)| cur == id)
                && dl.dictation_loading_attempt == Some(attempt_id);
            if was_loading {
                dl.dictation_loading = None;
                dl.dictation_loading_attempt = None;
                dl.dictation_source.remove(id);
                let error = preload_res.err().map(|(_, msg)| msg);
                dl.dictation_status.insert(
                    id.to_string(),
                    DownloadStatus {
                        progress: 1.0,
                        status_text: None,
                        error,
                        phase: DownloadPhase::Finalizing,
                    },
                );
            }
        }
        self.emit_model_prepare_finished(
            id,
            source,
            "load",
            false,
            false,
            load_started,
            preload_err_kind,
        );
        if was_loading && preload_ok {
            self.mark_local_model_loaded();
        }
        was_loading && preload_ok
    }

    fn spawn_preload_model(
        self: &Arc<Self>,
        model_id: &str,
        source: indicator_policy::ModelPreparationSource,
    ) {
        let id = model_id.to_string();
        let plan = {
            let mut dl = self.downloads.lock().expect("downloads lock poisoned");
            if self.active_dictation_model_id() != id {
                SpawnPreloadPlan::StaleSelection
            } else {
                let (plan, cancelled_other) = self.plan_preload_under_lock(&mut dl, &id, source);
                if let Some(attempt_id) = cancelled_other {
                    self.stt.cancel_preload_attempt(attempt_id);
                }
                plan
            }
        };
        self.finish_spawn_preload_plan(id, source, plan);
    }

    pub fn preload_active_model_on_launch(self: &Arc<Self>) {
        let s = self.settings.snapshot();
        if !s.onboarding_completed {
            return;
        }
        let ai_cfg = self.ai_config();
        if ai_cfg.dictation_cleanup_enabled && ai_cfg.mode != AIProcessingMode::Offline {
            self.tokio_rt.spawn(async move {
                AIEngineService::prewarm_capabilities(&ai_cfg).await;
            });
        }
        let model_id = self.active_dictation_model_id();
        if !is_dictation_model_downloaded(&self.paths.models_dir, &model_id) {
            return;
        }
        self.spawn_preload_model(&model_id, indicator_policy::ModelPreparationSource::AppLaunch);
    }

    pub fn select_dictation_model(self: &Arc<Self>, model_id: &str) -> Result<()> {
        if dictation_model_spec(model_id).is_none() {
            return Err(anyhow!("Unknown dictation model: {model_id}"));
        }
        let plan = {
            let mut dl = self.downloads.lock().expect("downloads lock poisoned");
            let is_downloaded = is_dictation_model_downloaded(&self.paths.models_dir, model_id);
            self.settings.update(|s| {
                s.selected_model_id = model_id.to_string();
            })?;
            if is_downloaded {
                let (plan, cancelled_other) = self.plan_preload_under_lock(
                    &mut dl,
                    model_id,
                    indicator_policy::ModelPreparationSource::Settings,
                );
                if let Some(attempt_id) = cancelled_other {
                    self.stt.cancel_preload_attempt(attempt_id);
                }
                Some(plan)
            } else {
                if let Some(attempt_id) = dl.cancel_other_loading(model_id) {
                    self.stt.cancel_preload_attempt(attempt_id);
                }
                None
            }
        };
        if let Some(plan) = plan {
            self.finish_spawn_preload_plan(
                model_id.to_string(),
                indicator_policy::ModelPreparationSource::Settings,
                plan,
            );
        } else {
            self.push(
                "models.changed",
                serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null),
            );
            self.push_onboarding_changed();
            self.refresh_idle_indicator_if_applicable();
        }
        self.refresh_active_indicator();
        Ok(())
    }

    pub fn delete_dictation_model(self: &Arc<Self>, model_id: &str) -> Result<()> {
        if dictation_model_spec(model_id).is_none() {
            return Err(anyhow!("Unknown dictation model: {model_id}"));
        }
        if let Ok(mut dl) = self.downloads.lock() {
            if let Some(tok) = dl.dictation_active.remove(model_id) {
                tok.cancel();
            }
            dl.dictation_status.remove(model_id);
            dl.dictation_source.remove(model_id);
            if dl.dictation_loading.as_ref().is_some_and(|(cur, _)| cur == model_id) {
                dl.dictation_loading = None;
                if let Some(attempt_id) = dl.dictation_loading_attempt.take() {
                    self.stt.cancel_preload_attempt(attempt_id);
                }
            }
        }
        self.stt.unload_if(model_id);
        self.downloader.delete_dictation_model(model_id)?;
        self.push("models.changed", serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null));
        self.push("onboarding.changed", serde_json::to_value(self.onboarding_snapshot_dto()).unwrap_or(Value::Null));
        self.refresh_idle_indicator_if_applicable();
        Ok(())
    }

    pub fn spawn_download_meeting_backend(self: &Arc<Self>, backend_id: &str) {
        let Some(spec) = meeting_backend_catalog().into_iter().find(|m| m.id == backend_id) else {
            return;
        };
        let _ = self.settings.update(|s| {
            s.meeting_transcription_backend = backend_id.to_string();
        });
        let Some(dict_id) = spec.shared_dictation_model_id else {
            self.push("models.changed", serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null));
            return;
        };

        let cancel = DownloadCancelToken::new();
        let bid = backend_id.to_string();
        {
            let mut dl = self.downloads.lock().expect("downloads lock poisoned");
            if dl.meeting_active.contains_key(&bid) {
                return;
            }
            dl.meeting_active.insert(bid.clone(), cancel.clone());
            dl.meeting_status.insert(
                bid.clone(),
                DownloadStatus {
                    progress: 0.0,
                    status_text: Some("Downloading meeting model…".to_string()),
                    error: None,
                    phase: DownloadPhase::Preparing,
                },
            );
        }
        self.push("models.changed", serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null));
        self.refresh_idle_indicator_if_applicable();

        let this = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            let pstate = Arc::clone(&this);
            let pbid = bid.clone();
            let throttle = Mutex::new((None::<Instant>, None::<DownloadPhase>));
            let cb = Arc::new(move |prog: crate::models::DownloadProgress| {
                let phase = prog.phase;
                let fraction = prog.fraction;
                if let Ok(mut dl) = pstate.downloads.lock() {
                    dl.meeting_status.insert(
                        pbid.clone(),
                        DownloadStatus {
                            progress: fraction,
                            status_text: Some(prog.status_text),
                            error: None,
                            phase,
                        },
                    );
                }
                pstate.push(
                    "models.changed",
                    serde_json::to_value(pstate.models_snapshot()).unwrap_or(Value::Null),
                );
                pstate.maybe_refresh_transfer_indicator(&throttle, phase, fraction);
            });
            let res = this
                .downloader
                .download_dictation_model(dict_id, cancel, Some(cb))
                .await;
            if let Ok(mut dl) = this.downloads.lock() {
                dl.meeting_active.remove(&bid);
                match res {
                    Ok(_) => {
                        dl.meeting_status.insert(
                            bid.clone(),
                            DownloadStatus {
                                progress: 1.0,
                                status_text: None,
                                error: None,
                                phase: DownloadPhase::Finalizing,
                            },
                        );
                    }
                    Err(e) => {
                        send_windows_toast(
                            "Meeting model download failed",
                            &format!("Couldn't download {bid}. {e}"),
                            None,
                        );
                        dl.meeting_status.insert(
                            bid.clone(),
                            DownloadStatus {
                                progress: 0.0,
                                status_text: None,
                                error: Some(e.to_string()),
                                phase: DownloadPhase::Preparing,
                            },
                        );
                    }
                }
            }
            this.push("models.changed", serde_json::to_value(this.models_snapshot()).unwrap_or(Value::Null));
            this.refresh_idle_indicator_if_applicable();
        });
    }

    pub fn spawn_download_speaker_model(self: &Arc<Self>, speaker_id: &str) {
        if speaker_model_spec(speaker_id).is_none() {
            return;
        }
        let sid = speaker_id.to_string();
        let cancel = DownloadCancelToken::new();
        {
            let mut dl = self.downloads.lock().expect("downloads lock poisoned");
            if dl.speaker_active.contains_key(&sid) {
                return;
            }
            dl.speaker_active.insert(sid.clone(), cancel.clone());
            dl.speaker_status.insert(
                sid.clone(),
                DownloadStatus {
                    progress: 0.0,
                    status_text: Some("Downloading speaker model…".to_string()),
                    error: None,
                    phase: DownloadPhase::Preparing,
                },
            );
        }
        self.push("models.changed", serde_json::to_value(self.models_snapshot()).unwrap_or(Value::Null));

        let this = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            let pstate = Arc::clone(&this);
            let psid = sid.clone();
            let cb = Arc::new(move |prog: crate::models::DownloadProgress| {
                if let Ok(mut dl) = pstate.downloads.lock() {
                    dl.speaker_status.insert(
                        psid.clone(),
                        DownloadStatus {
                            progress: prog.fraction,
                            status_text: Some(prog.status_text),
                            error: None,
                            phase: prog.phase,
                        },
                    );
                }
                pstate.push(
                    "models.changed",
                    serde_json::to_value(pstate.models_snapshot()).unwrap_or(Value::Null),
                );
            });
            let res = this
                .downloader
                .download_speaker_model(&sid, cancel, Some(cb))
                .await;
            if let Ok(mut dl) = this.downloads.lock() {
                dl.speaker_active.remove(&sid);
                match res {
                    Ok(_) => {
                        dl.speaker_status.insert(
                            sid.clone(),
                            DownloadStatus {
                                progress: 1.0,
                                status_text: None,
                                error: None,
                                phase: DownloadPhase::Finalizing,
                            },
                        );
                    }
                    Err(e) => {
                        send_windows_toast(
                            "Speaker model download failed",
                            &format!("Couldn't download {sid}. {e}"),
                            None,
                        );
                        dl.speaker_status.insert(
                            sid.clone(),
                            DownloadStatus {
                                progress: 0.0,
                                status_text: None,
                                error: Some(e.to_string()),
                                phase: DownloadPhase::Preparing,
                            },
                        );
                    }
                }
            }
            this.push("models.changed", serde_json::to_value(this.models_snapshot()).unwrap_or(Value::Null));
            this.push("voice.enrollState", serde_json::to_value(this.voice_status_dto()).unwrap_or(Value::Null));
        });
    }

    pub fn voice_status_dto(&self) -> VoiceProfileStatusDTO {
        let s = self.settings.snapshot();
        let speaker_ready = is_speaker_model_downloaded(&self.paths.models_dir, "recording")
            || is_speaker_model_downloaded(&self.paths.models_dir, "room");
        let (_, routing) = self.resolve_mic_routing();
        self.voice_enrollment.status(
            s.meeting_voiceprint_learning_enabled,
            s.save_audio_enabled,
            speaker_ready,
            routing.resolved_device.is_some(),
        )
    }

    pub fn spawn_voice_enrollment_push_loop(self: &Arc<Self>) {
        if self.voice_enroll_push_running.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(80)).await;
                let st = this.voice_status_dto();
                let still_active = st.is_recording || st.is_saving;
                this.push(
                    "voice.enrollState",
                    serde_json::to_value(&st).unwrap_or(Value::Null),
                );
                if !still_active {
                    break;
                }
            }
            this.voice_enroll_push_running.store(false, Ordering::SeqCst);
        });
    }

    pub fn onboarding_snapshot_dto(&self) -> OnboardingSnapshotDTO {
        let (s, model_id, downloaded, is_dl, is_loading, st) = match self.downloads.lock() {
            Ok(d) => {
                let s = self.settings.snapshot();
                let model_id = if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id.clone()
                };
                let downloaded = is_dictation_model_downloaded(&self.paths.models_dir, &model_id);
                let is_dl = d.dictation_active.contains_key(&model_id);
                let is_loading = d
                    .dictation_loading
                    .as_ref()
                    .is_some_and(|(cur, _)| cur == &model_id);
                let st = d.dictation_status.get(&model_id).cloned();
                (s, model_id, downloaded, is_dl, is_loading, st)
            }
            Err(_) => {
                let s = self.settings.snapshot();
                let model_id = if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id.clone()
                };
                let downloaded = is_dictation_model_downloaded(&self.paths.models_dir, &model_id);
                (s, model_id, downloaded, false, false, None)
            }
        };
        let onb = self
            .onboarding
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let (devices, _routing) = self.resolve_mic_routing();
        let available_mics: Vec<MicOption> = devices
            .iter()
            .filter(|d| d.is_available)
            .map(|d| MicOption {
                uid: d.id.clone(),
                name: d.name.clone(),
            })
            .collect();

        let step = if s.onboarding_resume_step.trim().is_empty() {
            "welcome".to_string()
        } else {
            s.onboarding_resume_step.clone()
        };
        let step_index = onboarding_gate::step_index(&step);

        let display_name = dictation_model_spec(&model_id)
            .map(|m| m.display_name.to_string())
            .unwrap_or_else(|| "Parakeet v3".to_string());
        let status_text = st
            .as_ref()
            .and_then(|v| v.status_text.clone())
            .or_else(|| is_loading.then(|| onboarding_gate::LOADING_MODEL_STATUS.to_string()));
        let model_error = st.as_ref().and_then(|v| v.error.clone());
        let is_preparing = is_dl || is_loading;
        let ready = onboarding_gate::model_ready(
            downloaded,
            is_preparing,
            status_text.as_deref(),
            model_error.as_deref(),
        );

        let is_recording = self
            .dictation
            .lock()
            .map(|d| d.is_recording)
            .unwrap_or(false);
        let has_mic = !available_mics.is_empty();

        let mcp_snap = self.mcp_manager.clients_snapshot(s.mcp_server_enabled);
        let detected_agent_clients: Vec<String> = mcp_snap
            .clients
            .into_iter()
            .filter(|c| c.detected)
            .map(|c| c.name)
            .collect();

        OnboardingSnapshotDTO {
            step,
            step_index,
            total_steps: 4,
            trigger_key: s.hotkey_trigger.clone(),
            trigger_key_label: hotkey_trigger_display_name(&s.hotkey_trigger),
            trigger_short_name: hotkey_trigger_keycap_name(&s.hotkey_trigger),
            hotkey_mode: s.hotkey_mode.clone(),
            trigger_options: hotkey_trigger_options(&s.hotkey_trigger),
            fn_fallback_reason: None,
            selected_mic: onboarding_gate::selected_mic(
                s.input_device_uid.as_deref(),
                s.follow_system_microphone,
                &s.microphone_selection,
            ),
            available_mics,
            permissions: OnboardingPermissionsDTO {
                microphone: has_mic,
                microphone_not_determined: false,
                accessibility: true,
                accessibility_prompt_fired: onb.accessibility_prompt_fired,
                input_monitoring: true,
                input_monitoring_prompt_fired: onb.input_monitoring_prompt_fired,
                all_granted: has_mic,
            },
            model: OnboardingModelDTO {
                id: model_id,
                display_name,
                ready,
                is_downloading: is_preparing,
                progress: if downloaded && !is_dl {
                    1.0
                } else {
                    st.as_ref().map(|v| v.progress).unwrap_or(0.0)
                },
                status_text,
                error: model_error.clone(),
            },
            is_recording,
            is_finishing_capture: onb.is_finishing_capture,
            practice_outcome: onb.practice_outcome.clone(),
            practice_preview: onb.practice_preview,
            delivered_app_name: onb.delivered_app_name,
            failed_attempts: onb.failed_attempts,
            last_failure_was_microphone_start: onb.last_failure_was_mic_start,
            skip_reason: onboarding_gate::skip_reason(
                onb.practice_outcome.as_deref(),
                model_error.is_some(),
                onb.failed_attempts,
                onb.skip_delay_elapsed,
            )
            .map(str::to_string),
            can_continue_practice: onboarding_gate::can_continue_practice(onb.practice_outcome.as_deref()),
            shows_microphone_picker: onboarding_gate::shows_microphone_picker(onb.practice_outcome.as_deref()),
            detected_agent_clients,
            agent_access_enabled: onboarding_gate::agent_access_default(onb.agent_access_default),
        }
    }

    /// Pushes a fresh onboarding snapshot to every surface listening for it.
    pub fn push_onboarding_changed(&self) {
        self.push(
            "onboarding.changed",
            serde_json::to_value(self.onboarding_snapshot_dto()).unwrap_or(Value::Null),
        );
    }

    /// Onboarding is open (first run, or reopened from Settings).
    pub fn onboarding_active(&self) -> bool {
        !self.settings.snapshot().onboarding_completed
    }

    /// Clears the practice outcome, counters and timer so a reopened
    /// onboarding starts clean. Prompt flags reset too: the user may need them again.
    pub fn reset_onboarding_runtime(&self) {
        let s = self.settings.snapshot();
        let reopened_with = s
            .onboarding_completed
            .then_some(s.agent_access_enabled || s.mcp_server_enabled || s.local_api_enabled);
        if let Ok(mut onb) = self.onboarding.lock() {
            let next_generation = onb.practice_timer_generation.wrapping_add(1);
            *onb = OnboardingRuntimeState::default();
            onb.practice_timer_generation = next_generation;
            onb.agent_access_default = reopened_with;
        }
    }

    /// Cancels a pending practice skip timer without touching the outcome.
    pub fn cancel_onboarding_practice_timer(&self) {
        if let Ok(mut onb) = self.onboarding.lock() {
            onb.practice_timer_generation = onb.practice_timer_generation.wrapping_add(1);
            onb.skip_delay_elapsed = false;
        }
    }

    /// Called whenever onboarding lands on a step: arms the practice gate on
    /// `practice` and cancels its timer everywhere else.
    pub fn onboarding_enter_step(self: &Arc<Self>, step: &str) {
        if step == "practice" {
            self.arm_onboarding_practice();
        } else {
            self.cancel_onboarding_practice_timer();
        }
    }

    /// Practice step entry: someone who already dictated on this PC can
    /// continue at once; everyone else gets a clean slate and a 30s timer
    /// after which "Skip for now" appears.
    pub fn arm_onboarding_practice(self: &Arc<Self>) {
        let existing_dictations = self.store.count_dictations().unwrap_or(0);
        let generation = {
            let Ok(mut onb) = self.onboarding.lock() else { return };
            onb.practice_timer_generation = onb.practice_timer_generation.wrapping_add(1);
            onb.skip_delay_elapsed = false;
            if onb.practice_outcome.is_some() {
                return;
            }
            onb.practice_preview = None;
            onb.delivered_app_name = None;
            if existing_dictations > 0 {
                onb.practice_outcome = Some("already_activated".to_string());
                return;
            }
            onb.practice_timer_generation
        };
        let this = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            tokio::time::sleep(onboarding_gate::SKIP_DELAY).await;
            let fire = match this.onboarding.lock() {
                Ok(mut onb) if onb.practice_timer_generation == generation => {
                    onb.skip_delay_elapsed = true;
                    true
                }
                _ => false,
            };
            if fire {
                this.push_onboarding_changed();
            }
        });
    }

    /// A practice attempt ended without a transcript. `mic_start` marks a
    /// recording that never opened the microphone, so the hint points there.
    pub fn record_onboarding_practice_failure(&self, mic_start: bool) {
        if !self.onboarding_active() {
            return;
        }
        if let Ok(mut onb) = self.onboarding.lock() {
            onb.is_finishing_capture = false;
            if onb.practice_outcome.is_none() {
                onb.failed_attempts += 1;
                onb.last_failure_was_mic_start = mic_start;
            }
        }
        self.push_onboarding_changed();
    }

    /// First run on a fresh PC: fetch the default speech model in the
    /// background while the user reads the welcome step, like macOS does.
    /// Called from the GUI entry point only, so `AppState::new` (and every
    /// unit test) never starts a network download.
    pub fn prefetch_onboarding_model_if_needed(self: &Arc<Self>) {
        let s = self.settings.snapshot();
        if s.onboarding_completed {
            return;
        }
        let model_id = self.active_dictation_model_id();
        if is_dictation_model_downloaded(&self.paths.models_dir, &model_id) {
            self.spawn_preload_model(
                &model_id,
                indicator_policy::ModelPreparationSource::OnboardingPrefetch,
            );
            return;
        }
        let already = self
            .downloads
            .lock()
            .map(|d| d.dictation_active.contains_key(&model_id))
            .unwrap_or(true);
        if !already {
            info!(model = %model_id, "Prefetching speech model during onboarding");
            self.spawn_download_dictation_model_with_source(
                &model_id,
                indicator_policy::ModelPreparationSource::OnboardingPrefetch,
            );
        }
    }

    pub fn run_post_processing(
        &self,
        raw_text: &str,
        timings: &[TranscriptTokenTiming],
        ctx: Option<&ActiveWindowContext>,
        language: Option<&str>,
    ) -> crate::text_processing::PostProcessingResult {
        self.run_post_processing_with_packet(raw_text, timings, ctx, None, language)
    }

    pub fn run_post_processing_with_packet(
        &self,
        raw_text: &str,
        timings: &[TranscriptTokenTiming],
        ctx: Option<&ActiveWindowContext>,
        packet_override: Option<&ContextPacket>,
        language: Option<&str>,
    ) -> crate::text_processing::PostProcessingResult {
        let s = self.settings.snapshot();
        let cfg = PostProcessingConfiguration {
            remove_fillers_enabled: s.remove_fillers_enabled,
            remove_false_starts_enabled: s.remove_false_starts_enabled,
            itn_enabled: s.itn_enabled,
            auto_punctuation_enabled: s.auto_punctuation_enabled,
            bullet_points_enabled: s.bullet_points_enabled,
            ..Default::default()
        };

        let corrections: Vec<DictionaryCorrectionSnapshot> = self
            .store
            .list_dictionary_words(false)
            .unwrap_or_default()
            .into_iter()
            .map(|w| DictionaryCorrectionSnapshot::new(w.spoken, w.written))
            .collect();

        let smart_links: Vec<SmartLink> = self
            .store
            .list_smart_links()
            .unwrap_or_default()
            .into_iter()
            .map(|sl| SmartLink {
                trigger: sl.trigger,
                url: sl.url,
                label: if sl.label.trim().is_empty() {
                    None
                } else {
                    Some(sl.label)
                },
                is_enabled: sl.is_enabled,
            })
            .collect();

        let mut full_cfg = cfg;
        full_cfg.smart_links = smart_links;

        let packet = packet_override.cloned().or_else(|| {
            ctx.map(|c| ContextPacket {
                app_name: Some(c.app_name.clone()),
                window_title: Some(c.window_title.clone()),
                entities: Vec::<ContextEntity>::new(),
            })
        });

        PostProcessor::run(
            raw_text,
            &full_cfg,
            &corrections,
            packet.as_ref(),
            timings,
            language,
        )
    }

    pub fn build_context_json(ctx: Option<&ActiveWindowContext>, hipaa_mode: bool) -> Option<String> {
        let c = ctx?;
        if hipaa_mode || c.is_excluded {
            return None;
        }
        let mut entities: Vec<(&str, ContextEntityKind)> = Vec::new();
        if !c.window_title.trim().is_empty() {
            entities.push((c.window_title.as_str(), ContextEntityKind::AppTerm));
        }
        let _ = entities;
        serde_json::to_string(&json!({
            "appName": c.app_name,
            "bundleId": c.bundle_id,
            "windowTitle": c.window_title,
            "url": c.url_hint,
        }))
        .ok()
    }

    /// Starts dictation or voice memo capture (`mode`: `"dictation" | "command" | "memo"`).
    pub fn start_dictation(self: Arc<Self>, mode: &str) -> Result<Value> {
        if !self.runaway_guard.ensure_capture_allowed() {
            return Err(anyhow!(
                "Microphone capture is paused while Windows is locked or sleeping."
            ));
        }
        let mode_str = mode.to_string();
        let s = self.settings.snapshot();
        let new_session_id = Uuid::new_v4().to_string();
        let started_at_iso = Utc::now().to_rfc3339();
        {
            let mut guard = self.dictation.lock().expect("dictation lock poisoned");
            if guard.is_recording || matches!(guard.phase.as_str(), "starting" | "transcribing") {
                if mode_str == "memo"
                    && guard.mode == "dictation"
                    && guard
                        .started_instant
                        .is_some_and(|t| t.elapsed() < Duration::from_millis(600))
                {
                    guard.mode = "memo".to_string();
                    let sid_upgrade = guard.session_id.clone();
                    let payload = json!({
                        "isRecording": guard.is_recording,
                        "startedAt": guard.started_at_iso,
                        "source": guard.mode,
                        "micName": guard.active_mic_name,
                    });
                    drop(guard);
                    self.runaway_guard
                        .disarm_if_matching(None, sid_upgrade.as_deref(), false);
                    self.push("recording.changed", payload.clone());
                    self.refresh_active_indicator();
                    return Ok(payload);
                }
                return Ok(json!({
                    "isRecording": guard.is_recording,
                    "startedAt": guard.started_at_iso,
                    "source": guard.mode,
                    "micName": guard.active_mic_name,
                }));
            }
            guard.phase = "starting".to_string();
            guard.is_recording = true;
            guard.capture_generation = guard.capture_generation.wrapping_add(1);
            guard.session_id = Some(new_session_id.clone());
            guard.mode = mode_str.clone();
            guard.locked = false;
            guard.started_at_iso = Some(started_at_iso.clone());
            guard.started_instant = Some(Instant::now());
            guard.active_mic_name = None;
            guard.mic_fallback = false;
            guard.mic_unavailable_name = None;
            guard.available_mics.clear();
            guard.mic_pending = false;
            guard.model_id = Some(self.active_dictation_model_id());
            guard.target_context = None;
            guard.target_caret = None;
            guard.target_window_rect = None;
            guard.trigger_target = capture_trigger_target();
            guard.lifecycle_epoch = self.runaway_guard.lifecycle_epoch();
            guard.last_live_text = None;
            self.runaway_guard
                .note_capture_attempt_started(&new_session_id, &mode_str, &s.hotkey_mode);
        }

        // Show the recording pill/indicator at trigger press before UIA, mic routing,
        // cue playback, audio ducking, or WASAPI session startup, and dismiss any error.
        if let Ok(mut pr) = self.paste_recovery.lock() {
            *pr = None;
        }
        self.mark_overlay_user_triggered();
        self.dismiss_error_immediately();
        if indicator_policy::shows_instant_trigger_overlay(&s.dictation_indicator_style) {
            self.update_indicator_from_settings("dictation", "recording", 0.0, None);
        }

        let target_context = if s.context_metadata_enabled && !s.hipaa_mode && mode_str != "memo" {
            Some(capture_active_window_context(
                &s.ambient_excluded_bundle_ids,
                s.selection_transform_enabled || s.auto_send_enabled || mode_str == "command",
            ))
        } else {
            None
        };
        let target_hwnd = target_context.as_ref().map(|c| c.hwnd).unwrap_or(0);
        let target_window_rect = active_window_rect(target_hwnd);
        let target_caret = target_context
            .as_ref()
            .and_then(|c| c.caret_rect.as_ref())
            .map(|cr| IndicatorPoint {
                x: cr.x + cr.width,
                y: cr.y,
            })
            .or_else(|| active_caret_point(target_hwnd));

        let (devices, routing) = self.resolve_mic_routing();
        let device_uid = routing.resolved_device.as_ref().map(|d| d.id.clone());
        let mic_name = routing.resolved_device_name.clone();
        let mic_fallback = routing.is_fallback;
        let mic_unavailable_name = routing.unavailable_name.clone();
        let mic_opts: Vec<IndicatorMicOption> = devices
            .into_iter()
            .filter(|d| d.is_available)
            .map(|d| IndicatorMicOption {
                id: d.id,
                name: d.name,
                is_default: d.is_default,
            })
            .collect();
        enum PreStartOwnership {
            Proceed { meeting_active: bool },
            LostOwnership,
            Blocked,
        }

        let pre_start = {
            let mut guard = self.dictation.lock().expect("dictation lock poisoned");
            if guard.session_id.as_deref() != Some(&new_session_id) {
                PreStartOwnership::LostOwnership
            } else if !self.runaway_guard.ensure_capture_allowed() {
                guard.phase = "idle".to_string();
                guard.is_recording = false;
                guard.session_id = None;
                guard.started_at_iso = None;
                guard.started_instant = None;
                PreStartOwnership::Blocked
            } else {
                guard.active_mic_name = mic_name.clone();
                guard.mic_fallback = mic_fallback;
                guard.mic_unavailable_name = mic_unavailable_name;
                guard.available_mics = mic_opts;
                guard.target_caret = target_caret;
                guard.target_window_rect = target_window_rect;
                let meeting_active = self.is_meeting_recording();
                if meeting_active {
                    self.set_meeting_mic_muted(true);
                }
                PreStartOwnership::Proceed { meeting_active }
            }
        };
        let (meeting_active, did_mute_meeting) = match pre_start {
            PreStartOwnership::Proceed { meeting_active } => (meeting_active, meeting_active),
            PreStartOwnership::LostOwnership => {
                self.runaway_guard
                    .disarm_if_matching(None, Some(&new_session_id), false);
                return Ok(json!({
                    "isRecording": false,
                    "startedAt": null,
                    "source": null,
                    "micName": null,
                }));
            }
            PreStartOwnership::Blocked => {
                self.runaway_guard
                    .disarm_if_matching(None, Some(&new_session_id), false);
                self.restore_indicator_after_transient();
                return Err(anyhow!(
                    "Microphone capture is paused while Windows is locked or sleeping."
                ));
            }
        };

        let save_wav_path = if s.save_audio_enabled && !s.hipaa_mode {
            Some(self.paths.audio_dir.join(format!("dict_{new_session_id}.wav")))
        } else {
            None
        };

        play_cue(
            AudioCueKind::Start,
            s.sounds_enabled,
            s.sounds_volume as f32,
        );

        let ducker = if s.duck_system_audio_while_recording && !meeting_active {
            let mut d = SystemAudioDucker::new();
            if d.duck(0.25).is_ok() {
                Some(d)
            } else {
                None
            }
        } else {
            None
        };

        let state_lvl = Arc::clone(&self);
        let mode_lvl = mode_str.clone();
        let mic_lvl = mic_name.clone();
        let on_level = Arc::new(move |snap: CaptureLevelSnapshot| {
            state_lvl.runaway_guard.record_capture_level_db(snap.db);
            state_lvl.push(
                "mic.level",
                json!({
                    "level": snap.level,
                    "active": true,
                    "source": mode_lvl,
                    "micName": mic_lvl,
                }),
            );
            state_lvl.update_indicator_from_settings("dictation", "recording", snap.level, None);
        });

        let active_model_id = if s.selected_model_id.is_empty() {
            crate::models::DEFAULT_DICTATION_MODEL_ID
        } else {
            s.selected_model_id.as_str()
        };
        let model_family = AnalyticsSanitizer::classify_model_family(active_model_id);

        let session = match AudioCaptureSession::start(
            CaptureConfig {
                device_uid,
                save_wav_path,
                level_push_hz: 15,
                max_duration_secs: None,
            },
            Some(on_level),
            None,
        ) {
            Ok(sess) => sess,
            Err(err) => {
                self.runaway_guard
                    .disarm_if_matching(None, Some(&new_session_id), false);
                let mut cleared_current = false;
                if let Ok(mut guard) = self.dictation.lock() {
                    if guard.session_id.as_deref() == Some(&new_session_id) {
                        guard.phase = "idle".to_string();
                        guard.is_recording = false;
                        guard.session_id = None;
                        guard.started_at_iso = None;
                        guard.started_instant = None;
                        cleared_current = true;
                    }
                    if did_mute_meeting
                        && !guard.is_recording
                        && !matches!(guard.phase.as_str(), "starting" | "recording")
                    {
                        self.set_meeting_mic_muted(false);
                    }
                }
                drop(ducker);
                if cleared_current && self.is_dictation_idle() {
                    // A click may have locked the hook while the microphone was still opening.
                    // Left locked, the next press would ask to stop instead of start.
                    if let Ok(hh) = self.hotkey_handle.lock() {
                        if let Some(ref h) = *hh {
                            h.sync_recording_active(false);
                        }
                    }
                }
                if cleared_current {
                    // The pill already shows "recording" from the trigger press. Go straight
                    // to the error state instead of idle: an idle refresh hides the window and
                    // the caller's error re-shows it, which flickers the overlay.
                    self.show_dictation_error(err.to_string());
                }
                self.record_onboarding_practice_failure(true);
                let err_event = if mode_str == "memo" {
                    "memo_error"
                } else {
                    "dictation_error"
                };
                self.analytics.capture(
                    err_event,
                    build_props([
                        ("stage", json!("start")),
                        (
                            "error_kind",
                            json!(AnalyticsSanitizer::classify_dictation_error_kind(
                                &err.to_string()
                            )),
                        ),
                        ("model_family", json!(model_family)),
                        ("mode", json!(mode_str)),
                    ]),
                );
                return Err(err);
            }
        };

        let resolved_mic_name = Some(session.device_name())
            .filter(|v| !v.is_empty())
            .or(mic_name);
        let initial_peak_db = session.current_peak_db();

        enum CommitOutcome {
            Committed,
            LostOwnership { abandoned_session: AudioCaptureSession, abandoned_ducker: Option<SystemAudioDucker> },
            Blocked { abandoned_session: AudioCaptureSession, abandoned_ducker: Option<SystemAudioDucker> },
        }

        let commit_outcome = {
            let mut guard = self.dictation.lock().expect("dictation lock poisoned");
            if guard.session_id.as_deref() != Some(&new_session_id) {
                if did_mute_meeting
                    && !guard.is_recording
                    && !matches!(guard.phase.as_str(), "starting" | "recording")
                {
                    self.set_meeting_mic_muted(false);
                }
                CommitOutcome::LostOwnership {
                    abandoned_session: session,
                    abandoned_ducker: ducker,
                }
            } else if !self.runaway_guard.ensure_capture_allowed() {
                guard.phase = "idle".to_string();
                guard.is_recording = false;
                guard.session_id = None;
                guard.started_at_iso = None;
                guard.started_instant = None;
                if did_mute_meeting {
                    self.set_meeting_mic_muted(false);
                }
                CommitOutcome::Blocked {
                    abandoned_session: session,
                    abandoned_ducker: ducker,
                }
            } else {
                guard.phase = "recording".to_string();
                guard.is_recording = true;
                guard.active_mic_name = resolved_mic_name.clone();
                let live_hint = guard.last_live_text.clone();
                guard.session = Some(session);
                guard.ducker = ducker;
                guard.target_context = target_context;
                guard.target_caret = target_caret;
                guard.target_window_rect = target_window_rect;
                if mode_str == "dictation" || mode_str == "command" {
                    self.runaway_guard.arm_for_session(
                        &self,
                        &new_session_id,
                        &mode_str,
                        initial_peak_db,
                        live_hint.as_deref(),
                    );
                } else {
                    self.runaway_guard
                        .disarm_if_matching(None, Some(&new_session_id), false);
                }
                CommitOutcome::Committed
            }
        };
        match commit_outcome {
            CommitOutcome::Committed => {}
            CommitOutcome::LostOwnership {
                abandoned_session,
                abandoned_ducker,
            } => {
                self.runaway_guard
                    .disarm_if_matching(None, Some(&new_session_id), false);
                abandoned_session.cancel();
                if let Some(mut dk) = abandoned_ducker {
                    let _ = dk.restore();
                }
                return Ok(json!({
                    "isRecording": false,
                    "startedAt": null,
                    "source": null,
                    "micName": null,
                }));
            }
            CommitOutcome::Blocked {
                abandoned_session,
                abandoned_ducker,
            } => {
                self.runaway_guard
                    .disarm_if_matching(None, Some(&new_session_id), false);
                abandoned_session.cancel();
                if let Some(mut dk) = abandoned_ducker {
                    let _ = dk.restore();
                }
                self.restore_indicator_after_transient();
                return Err(anyhow!(
                    "Microphone capture is paused while Windows is locked or sleeping."
                ));
            }
        };

        let (capture_gen, sample_handle) = {
            let guard = self.dictation.lock().expect("dictation lock poisoned");
            (
                guard.capture_generation,
                guard.session.as_ref().map(|sess| sess.sample_buffer_handle()),
            )
        };
        let cohere_style = Self::dictation_transcript_style(&s);
        let prewarm_cfg = self.ai_config();
        if prewarm_cfg.dictation_cleanup_enabled && prewarm_cfg.mode != AIProcessingMode::Offline {
            self.tokio_rt.spawn(async move {
                AIEngineService::prewarm_capabilities(&prewarm_cfg).await;
            });
        }
        if s.live_transcript_preview_enabled && mode_str != "command" {
            if let Some(sample_handle) = sample_handle {
                self.spawn_live_preview_loop(
                    capture_gen,
                    sample_handle,
                    active_model_id.to_string(),
                    s.transcription_language.clone(),
                    s.primed_languages.clone(),
                    cohere_style,
                );
            }
        }

        self.emit_host(HostEvent::TrayState(TrayVisualState::Recording));
        self.update_indicator_from_settings("dictation", "recording", 0.0, None);
        let payload = json!({
            "isRecording": true,
            "startedAt": started_at_iso,
            "source": mode_str,
            "micName": resolved_mic_name,
        });
        self.push("recording.changed", payload.clone());
        if let Ok(hh) = self.hotkey_handle.lock() {
            if let Some(ref h) = *hh {
                h.sync_recording_active(true);
            }
        }
        if !s.onboarding_completed {
            self.push_onboarding_changed();
        }
        if mode_str == "dictation" {
            self.analytics.capture(
                "dictation_started",
                build_props([
                    ("mode", json!(mode_str)),
                    ("model_family", json!(model_family)),
                    ("hotkey_mode", json!(s.hotkey_mode)),
                    ("mic_fallback", json!(mic_fallback)),
                ]),
            );
        }
        Ok(payload)
    }

    fn strip_stt_special_tokens(raw: &str) -> String {
        let mut out = String::with_capacity(raw.len());
        let mut rest = raw;
        while let Some(start) = rest.find("<|") {
            out.push_str(&rest[..start]);
            if let Some(end) = rest[start + 2..].find("|>") {
                rest = &rest[start + 2 + end + 2..];
            } else {
                rest = "";
                break;
            }
        }
        out.push_str(rest);
        out.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    pub fn dictation_transcript_style(
        s: &crate::settings::PersistedSettings,
    ) -> crate::models::transcribe_ffi::TranscriptStyle {
        if s.remove_fillers_enabled && s.remove_false_starts_enabled {
            crate::models::transcribe_ffi::TranscriptStyle::Clean
        } else {
            crate::models::transcribe_ffi::TranscriptStyle::Verbatim
        }
    }

    pub fn collect_forbidden_context_terms(ctx: Option<&ActiveWindowContext>) -> Vec<String> {
        let Some(c) = ctx else {
            return Vec::new();
        };
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        let mut push_term = |raw: &str| {
            let trimmed = raw.trim();
            if trimmed.chars().count() < 4 {
                return;
            }
            let lower = trimmed.to_ascii_lowercase();
            if matches!(
                lower.as_str(),
                "home" | "work" | "mail" | "code" | "chat" | "file" | "page" | "note" | "notes"
                    | "view" | "edit" | "help" | "window" | "chrome" | "edge" | "firefox"
                    | "google" | "microsoft" | "untitled" | "document" | "search" | "settings"
                    | "http" | "https" | "localhost" | "with" | "from" | "this" | "that"
                    | "your" | "their" | "about"
            ) {
                return;
            }
            if seen.insert(lower) {
                out.push(trimmed.to_string());
            }
        };

        if let Some(ref url) = c.url_hint {
            if let Some(after_scheme) = url.split("://").nth(1).or(Some(url.as_str())) {
                let host = after_scheme.split(['/', '?', '#']).next().unwrap_or("");
                for label in host.split('.') {
                    if !matches!(
                        label.to_ascii_lowercase().as_str(),
                        "www" | "com" | "org" | "net" | "io" | "ai" | "co"
                    ) {
                        push_term(label);
                    }
                }
            }
        }
        for tok in c.window_title.split(|ch: char| !ch.is_alphanumeric()) {
            push_term(tok);
        }
        for tok in c.app_name.split(|ch: char| !ch.is_alphanumeric()) {
            push_term(tok);
        }
        if let Some(ref sur) = c.surrounding_text {
            for tok in sur.split(|ch: char| !ch.is_alphanumeric()).take(80) {
                if tok.chars().next().is_some_and(char::is_uppercase) {
                    push_term(tok);
                }
            }
        }
        out
    }

    fn spawn_live_preview_loop(
        self: &Arc<Self>,
        capture_gen: u64,
        sample_handle: crate::audio::CaptureSampleBuffer,
        model_id: String,
        transcription_language: String,
        primed_languages: Vec<String>,
        cohere_style: crate::models::transcribe_ffi::TranscriptStyle,
    ) {
        let state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(850));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            tick.tick().await;
            let mut last_len: usize = 0;

            loop {
                tick.tick().await;
                let still_live = state
                    .dictation
                    .try_lock()
                    .map(|g| g.is_recording && g.capture_generation == capture_gen)
                    .unwrap_or(true);
                if !still_live {
                    break;
                }
                if state.dictation_waiting_stt.load(Ordering::Acquire)
                    || !state.stt.is_loaded(&model_id)
                {
                    continue;
                }

                let Some((samples, level)) = sample_handle.try_tail_snapshot(&mut last_len) else {
                    continue;
                };

                let st_bg = Arc::clone(&state);
                let mid = model_id.clone();
                let lang_cfg = transcription_language.clone();
                let primed = primed_languages.clone();
                let preview_res = tokio::task::spawn_blocking(move || {
                    if st_bg.dictation_waiting_stt.load(Ordering::Acquire) {
                        return None;
                    }
                    let Ok(_lock) = st_bg.stt_lock.try_lock() else {
                        return None;
                    };
                    if st_bg.dictation_waiting_stt.load(Ordering::Acquire) {
                        return None;
                    }
                    let lang = if lang_cfg == "auto" {
                        None
                    } else {
                        Some(lang_cfg.as_str())
                    };
                    let out = st_bg
                        .stt
                        .transcribe_samples_with_options(
                            &mid,
                            &samples,
                            lang,
                            &primed,
                            cohere_style,
                        )
                        .ok()?;
                    let cleaned = AppState::strip_stt_special_tokens(&out.text);
                    if cleaned.is_empty() {
                        None
                    } else {
                        Some(cleaned)
                    }
                })
                .await
                .ok()
                .flatten();

                let Some(preview) = preview_res else {
                    continue;
                };
                let mut changed = false;
                let updated = if let Ok(mut guard) = state.dictation.lock() {
                    if guard.is_recording && guard.capture_generation == capture_gen {
                        if guard.last_live_text.as_deref() != Some(&preview) {
                            guard.last_live_text = Some(preview.clone());
                            changed = true;
                        }
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                if !updated {
                    break;
                }
                if changed {
                    state.update_indicator_from_settings(
                        "dictation",
                        "recording",
                        level,
                        Some(preview),
                    );
                }
            }
        });
    }

    /// Stops dictation / memo recording, runs local ONNX STT + ITN + post-processing + paste,
    /// and saves the entry cleanly to SQLite & Markdown archive.
    pub fn stop_dictation(self: Arc<Self>) -> Result<Value> {
        Ok(self
            .stop_dictation_with_options(StopDictationOptions::default())?
            .payload)
    }

    pub(crate) fn stop_dictation_with_options(
        self: Arc<Self>,
        opts: StopDictationOptions,
    ) -> Result<StopDictationOutcome> {
        let idle_payload = json!({
            "isRecording": false,
            "startedAt": null,
            "source": null,
            "micName": null,
        });
        let (
            session,
            ducker,
            mode,
            started_iso,
            elapsed_fallback,
            target_ctx,
            trigger_target,
            lifecycle_epoch,
            sess_id,
            started_model,
        ) = {
            let mut guard = self.dictation.lock().expect("dictation lock poisoned");
            if !guard.is_recording {
                return Ok(StopDictationOutcome {
                    payload: idle_payload,
                    saved_to_history: false,
                });
            }
            if let Some(ref expected) = opts.expected_session_id {
                if guard.session_id.as_deref() != Some(expected.as_str()) {
                    return Ok(StopDictationOutcome {
                        payload: idle_payload,
                        saved_to_history: false,
                    });
                }
            }
            guard.is_recording = false;
            guard.phase = "transcribing".to_string();
            let sess = guard.session.take();
            let duck = guard.ducker.take();
            let md = guard.mode.clone();
            let iso = guard.started_at_iso.take();
            let el = guard
                .started_instant
                .take()
                .map(|t| t.elapsed().as_secs_f64())
                .unwrap_or(0.0);
            let ctx = guard.target_context.take();
            let trigger = guard.trigger_target.take();
            let epoch = guard.lifecycle_epoch;
            let sid = guard.session_id.clone();
            (sess, duck, md, iso, el, ctx, trigger, epoch, sid, guard.model_id.take())
        };
        self.runaway_guard
            .disarm_if_matching(None, sess_id.as_deref(), false);

        self.set_meeting_mic_muted(false);
        if let Ok(hh) = self.hotkey_handle.lock() {
            if let Some(ref h) = *hh {
                h.sync_recording_active(false);
            }
        }

        let s = self.settings.snapshot();
        play_cue(
            AudioCueKind::Stop,
            s.sounds_enabled,
            s.sounds_volume as f32,
        );
        if let Some(mut d) = ducker {
            let _ = d.restore();
        }

        self.update_indicator_from_settings("dictation", "transcribing", 0.0, None);
        self.emit_host(HostEvent::TrayState(if self.is_meeting_recording() {
            TrayVisualState::Meeting
        } else {
            TrayVisualState::Idle
        }));

        let onboarding_open = !s.onboarding_completed;
        let Some(sess) = session else {
            if let Ok(mut g) = self.dictation.lock() {
                if g.session_id == sess_id {
                    g.phase = "idle".to_string();
                    g.session_id = None;
                }
            }
            self.restore_indicator_after_transient();
            self.push("recording.changed", idle_payload.clone());
            if onboarding_open {
                if let Ok(mut onb) = self.onboarding.lock() {
                    onb.is_finishing_capture = false;
                }
                self.push_onboarding_changed();
            }
            return Ok(StopDictationOutcome {
                payload: idle_payload,
                saved_to_history: false,
            });
        };

        // Onboarding shows "Transcribing…" from key release until the text lands.
        if onboarding_open {
            if let Ok(mut onb) = self.onboarding.lock() {
                onb.is_finishing_capture = true;
            }
            self.push_onboarding_changed();
        }
        // Dictating into Resonant's own onboarding window (its practice pad, or
        // nowhere in particular) is not delivery to another app.
        let own_pid = std::process::id();
        let self_targeted = target_ctx.as_ref().is_some_and(|c| c.pid == own_pid);
        let external_app_name = target_ctx
            .as_ref()
            .filter(|c| c.pid != own_pid && !c.app_name.trim().is_empty())
            .map(|c| c.app_name.clone());

        let selected_model = self.active_dictation_model_id();
        let model_ids = indicator_policy::models_for_finished_recording(
            &selected_model,
            started_model.as_deref(),
            self.stt.is_loaded(&selected_model),
            |id| is_dictation_model_downloaded(&self.paths.models_dir, id),
        );
        let model_family = AnalyticsSanitizer::classify_model_family(
            model_ids.first().unwrap_or(&selected_model),
        );
        let pipeline_started = Instant::now();

        struct DictationStopTelemetry {
            final_text: String,
            model_family: &'static str,
            mic_lost: bool,
            show_clipboard_hint: bool,
            duration_secs: f64,
            transcription_ms: u64,
            post_process_ms: u64,
            cleanup_ms: u64,
            paste_ms: u64,
            did_paste: bool,
            copied_to_clipboard: bool,
            auto_sent: bool,
            paste_method_used: Option<&'static str>,
            used_cleanup: bool,
            cleanup_engine: Option<String>,
            used_transform: bool,
            cleanup_attempted: bool,
            transform_attempted: bool,
            saved_to_history: bool,
        }

        let result: Result<DictationStopTelemetry> = (|| {
            let capture = sess.stop()?;
            // Half a sentence is worth keeping, but not worth pasting, sending or acting on.
            let mic_lost = capture.device_lost;
            if mic_lost && mode == "command" {
                return Err(anyhow!("Microphone disconnected. The command was not sent."));
            }
            let duration_secs = capture.duration_secs.max(elapsed_fallback);

            let lang = if s.transcription_language == "auto" {
                None
            } else {
                Some(s.transcription_language.as_str())
            };

            if model_ids.is_empty() {
                return Err(anyhow!(
                    "Speech model '{selected_model}' is not downloaded yet. Open Settings -> Speech Models to download it."
                ));
            }
            struct SttWaitGuard<'a>(&'a AtomicBool);
            impl Drop for SttWaitGuard<'_> {
                fn drop(&mut self) {
                    self.0.store(false, Ordering::Release);
                }
            }
            let stt_started = Instant::now();
            let stt_out = {
                self.dictation_waiting_stt.store(true, Ordering::Release);
                let wait_guard = SttWaitGuard(&self.dictation_waiting_stt);
                let _lock = self.stt_lock.lock().expect("stt lock poisoned");
                drop(wait_guard);
                let cohere_style = if s.remove_fillers_enabled && s.remove_false_starts_enabled {
                    crate::models::transcribe_ffi::TranscriptStyle::Clean
                } else {
                    crate::models::transcribe_ffi::TranscriptStyle::Verbatim
                };
                let mut attempts = model_ids.iter().map(|id| {
                    self.stt
                        .transcribe_samples_with_options(
                            id,
                            &capture.samples_16k,
                            lang,
                            &s.primed_languages,
                            cohere_style,
                        )
                        .inspect_err(|err| warn!(model = %id, error = %err, "Transcription failed"))
                });
                // The words outlive a model that was picked mid-recording and would not run.
                let first = attempts.next().expect("model_ids is not empty");
                first.or_else(|err| attempts.find_map(Result::ok).ok_or(err))?
            };
            let transcription_ms = stt_started.elapsed().as_millis() as u64;
            self.mark_local_model_loaded();
            self.clear_stale_load_failure(&stt_out.model_id);

            let timings: Vec<TranscriptTokenTiming> = stt_out
                .tokens
                .iter()
                .map(|t| TranscriptTokenTiming::new(t.text.clone(), t.start as f64, t.end as f64))
                .collect();

            let post_started = Instant::now();
            let post = self.run_post_processing(
                &stt_out.text,
                &timings,
                target_ctx.as_ref(),
                lang,
            );
            let post_process_ms = post_started.elapsed().as_millis() as u64;
            let mut final_text = post.text.trim().to_string();

            let mut transform_attempted = false;
            let mut used_transform = false;
            let mut transformed_expected_selection: Option<String> = None;
            let mut cleanup_attempted = false;
            let mut used_cleanup = false;
            let mut cleanup_engine: Option<String> = None;
            let mut cleanup_ms: u64 = 0;

            if !final_text.is_empty() {
                let ai_cfg = self.ai_config();
                if !opts.suppress_selection_transform
                    && !mic_lost
                    && (s.selection_transform_enabled || mode == "command")
                {
                    if let Some(ctx) = target_ctx
                        .as_ref()
                        .filter(|c| !c.selected_text_unsafe_for_replacement)
                    {
                        if let Some(selected) = ctx
                            .selected_text
                            .as_deref()
                            .filter(|t| !t.trim().is_empty())
                            .filter(|t| !SelectionTransformSupport::is_attachment_only_selection(t))
                            .filter(|t| {
                                mode == "command"
                                    || !SelectionTransformSupport::is_passive_single_url_selection(t)
                            })
                        {
                            transform_attempted = true;
                            if let Some(fp) = SelectionTransformSupport::apply_local_fast_path(
                                &final_text,
                                selected,
                            ) {
                                if !SelectionTransformSupport::contains_prompt_xml_leak(&fp.text) {
                                    final_text = fp.text;
                                    used_transform = true;
                                    transformed_expected_selection = Some(selected.to_string());
                                }
                            }
                        }
                    }
                }
                if ai_cfg.dictation_cleanup_enabled
                    && !matches!(
                        ai_cfg.mode,
                        AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
                    )
                {
                    self.update_indicator_from_settings_with_stage(
                        "dictation",
                        "transcribing",
                        0.0,
                        None,
                        Some("Cleaning up…".to_string()),
                    );
                    cleanup_attempted = true;
                    let terms: Vec<String> = self
                        .store
                        .list_dictionary_words(false)
                        .unwrap_or_default()
                        .into_iter()
                        .map(|w| w.written)
                        .collect();
                    let forbidden_terms = Self::collect_forbidden_context_terms(target_ctx.as_ref());
                    let ctx_hint = target_ctx.as_ref().map(|c| c.app_name.clone());
                    let rt = self.tokio_rt.clone();
                    let cleanup_started = Instant::now();
                    let cleaned_opt = tokio::task::block_in_place(|| {
                        rt.block_on(AIEngineService::cleanup_dictation_guarded(
                            &stt_out.text,
                            &final_text,
                            ctx_hint.as_deref(),
                            &terms,
                            &forbidden_terms,
                            &ai_cfg,
                        ))
                    });
                    cleanup_ms = cleanup_started.elapsed().as_millis() as u64;
                    if let Some((cleaned, engine)) = cleaned_opt {
                        if !cleaned.trim().is_empty() {
                            final_text = cleaned.trim().to_string();
                            used_cleanup = true;
                            cleanup_engine = Some(engine);
                        }
                    }
                }
            }

            let word_count = final_text.split_whitespace().count() as i64;
            let created_at = started_iso.unwrap_or_else(|| Utc::now().to_rfc3339());
            let id = Uuid::new_v4().to_string();
            let title = make_short_title(
                &final_text,
                if mode == "memo" {
                    "Voice Memo"
                } else if mode == "command" {
                    "Voice Command"
                } else {
                    "Dictation"
                },
            );
            let audio_path_str = capture.wav_path.as_ref().map(|p| p.to_string_lossy().to_string());

            let mut show_clipboard_hint = false;
            let mut paste_ms: u64 = 0;
            let mut did_paste = false;
            let mut copied_to_clipboard = false;
            let mut auto_sent = false;
            let mut paste_method_used: Option<&'static str> = None;
            let mut saved_to_history = false;
            if !final_text.is_empty() {
                if mode == "memo" {
                    let memo = MemoRecord {
                        id: id.clone(),
                        title,
                        text: final_text.clone(),
                        created_at,
                        duration_seconds: duration_secs,
                        word_count,
                        audio_path: audio_path_str,
                        tags: Vec::new(),
                    };
                    self.store.insert_memo(&memo)?;
                    let _ = self.archive.write_memo(&memo);
                    self.memory.index_memo(&memo);
                    saved_to_history = true;
                } else if mode == "command" {
                    // Handled asynchronously below via `run_ai_command` so Command Mode
                    // never pastes into the active application or blocks subsequent captures.
                } else {
                    let rec = DictationRecord {
                        id: id.clone(),
                        title,
                        text: final_text.clone(),
                        raw_text: Some(stt_out.text.clone()),
                        created_at,
                        app_name: target_ctx.as_ref().map(|c| c.app_name.clone()),
                        bundle_id: target_ctx.as_ref().map(|c| c.bundle_id.clone()),
                        url: target_ctx.as_ref().and_then(|c| c.url_hint.clone()),
                        duration_seconds: duration_secs,
                        word_count,
                        folder_path: None,
                        audio_path: audio_path_str,
                        tags: Vec::new(),
                        context_json: Self::build_context_json(target_ctx.as_ref(), s.hipaa_mode),
                        mode: mode.clone(),
                        external_id: None,
                    };
                    self.store.insert_dictation(&rec)?;
                    self.has_any_dictation.store(true, Ordering::Relaxed);
                    let _ = self.archive.write_dictation(&rec);
                    self.memory.index_dictation(&rec);
                    saved_to_history = true;

                    // Locked, disconnected or asleep since the recording: keep it in History only.
                    let delivery_allowed =
                        || self.runaway_guard.delivery_still_allowed(lifecycle_epoch);
                    if !opts.suppress_auto_paste && !mic_lost && delivery_allowed() {
                        let paste_mode = PasteDeliveryMode::from_wire(&s.paste_delivery_mode);
                        // Only a selection rewrite can damage an unreadable selection; plain
                        // dictation pastes over it exactly like typing would.
                        let downgrade_to_clipboard = s.selection_transform_enabled
                            && target_ctx
                                .as_ref()
                                .is_some_and(|c| c.selected_text_unsafe_for_replacement);
                        let expected_hwnd = if !downgrade_to_clipboard && used_transform {
                            target_ctx.as_ref().map(|c| c.hwnd).filter(|&h| h != 0)
                        } else {
                            None
                        };
                        let office_validator = if !downgrade_to_clipboard && used_transform {
                            target_ctx
                                .as_ref()
                                .zip(transformed_expected_selection.as_deref())
                                .and_then(|(ctx, expected_sel)| {
                                    crate::win32::selection_safety::requires_live_selection_check(
                                        &ctx.bundle_id,
                                        &ctx.window_title,
                                        ctx.url_hint.as_deref(),
                                        true,
                                        Some(expected_sel),
                                    )
                                    .then(|| {
                                        let hwnd = ctx.hwnd;
                                        let pid = ctx.pid;
                                        let bundle_id = ctx.bundle_id.clone();
                                        let expected = expected_sel.to_string();
                                        move || {
                                            let live_sel =
                                                crate::win32::context::read_live_selected_text(
                                                    hwnd, pid,
                                                );
                                            let ok = crate::win32::selection_safety::live_selection_matches(
                                                live_sel.is_some(),
                                                live_sel.as_deref(),
                                                &expected,
                                            );
                                            if !ok {
                                                tracing::warn!(
                                                    bundle_id = %bundle_id,
                                                    "Live Office selection changed or became unreadable right before rewrite dispatch; retaining on clipboard only"
                                                );
                                            }
                                            ok
                                        }
                                    })
                                })
                        } else {
                            None
                        };
                        let enter_validator = if !downgrade_to_clipboard && s.auto_send_enabled {
                            target_ctx.as_ref().and_then(|ctx| {
                                ctx.focused_control.as_ref().filter(|_| ctx.hwnd != 0).map(
                                    |expected_ctrl| {
                                        let hwnd = ctx.hwnd;
                                        let pid = ctx.pid;
                                        let expected_ctrl = expected_ctrl.clone();
                                        move || {
                                            let live = crate::win32::context::read_live_focused_control(
                                                hwnd, pid,
                                            );
                                            crate::win32::context::focused_control_matches(
                                                Some(&expected_ctrl),
                                                live.as_ref(),
                                            )
                                        }
                                    },
                                )
                            })
                        } else {
                            None
                        };
                        let ready_to_paste = || {
                            delivery_allowed() && office_validator.as_ref().is_none_or(|f| f())
                        };
                        let ready_for_enter = || {
                            delivery_allowed()
                                && trigger_target_matches(
                                    trigger_target,
                                    capture_trigger_target(),
                                    enter_validator.is_some(),
                                )
                                && enter_validator.as_ref().is_none_or(|f| f())
                        };
                        let guard = crate::win32::paste::DeliveryGuard {
                            expected_hwnd,
                            pre_dispatch_check: Some(&ready_to_paste),
                            auto_send_check: Some(&ready_for_enter),
                        };
                        let paste_started = Instant::now();
                        let outcome = crate::win32::paste::deliver_text_with_guard(
                            &final_text,
                            !downgrade_to_clipboard,
                            if downgrade_to_clipboard {
                                true
                            } else {
                                s.copy_to_clipboard_enabled
                            },
                            if downgrade_to_clipboard {
                                false
                            } else {
                                s.auto_send_enabled
                            },
                            paste_mode,
                            guard,
                        )
                        .ok();
                        paste_ms = paste_started.elapsed().as_millis() as u64;
                        did_paste = outcome.as_ref().is_some_and(|o| o.pasted);
                        copied_to_clipboard = outcome.as_ref().is_some_and(|o| o.copied_to_clipboard);
                        auto_sent = outcome.as_ref().is_some_and(|o| o.auto_sent);
                        paste_method_used = outcome.as_ref().map(|o| o.method_used);
                        // Keep the text recoverable: the paste recovery bar offers Copy / Paste.
                        if !did_paste && !copied_to_clipboard {
                            copied_to_clipboard = copy_to_clipboard(&final_text).is_ok();
                        }
                        show_clipboard_hint = !did_paste && copied_to_clipboard;
                    }

                    // Schedule post-paste learning only if paste succeeded, target stays focused, and readback is safe.
                    if did_paste && s.auto_learn_vocabulary_enabled && !s.hipaa_mode {
                        if let Some(ref ctx) = target_ctx {
                            if !ctx.is_excluded
                                && ctx.hwnd != 0
                                && !crate::win32::selection_safety::bypasses_correction_readback(
                                    &ctx.bundle_id,
                                    &ctx.window_title,
                                    ctx.url_hint.as_deref(),
                                )
                            {
                                let learn_state = Arc::clone(&self);
                                let pasted_copy = final_text.clone();
                                let expected_hwnd = ctx.hwnd;
                                let expected_pid = ctx.pid;
                                let app_name_copy = ctx.app_name.clone();
                                let bundle_copy = ctx.bundle_id.clone();
                                self.tokio_rt.spawn(async move {
                                    tokio::time::sleep(Duration::from_secs(4)).await;
                                    let fresh = learn_state.settings.snapshot();
                                    if !fresh.auto_learn_vocabulary_enabled || fresh.hipaa_mode {
                                        return;
                                    }
                                    let snap = capture_active_window_context(
                                        &fresh.ambient_excluded_bundle_ids,
                                        true,
                                    );
                                    if snap.is_excluded
                                        || snap.hwnd != expected_hwnd
                                        || (expected_pid != 0 && snap.pid != expected_pid)
                                        || !snap.bundle_id.eq_ignore_ascii_case(&bundle_copy)
                                    {
                                        return;
                                    }
                                    if let Some(after) = snap.surrounding_text.as_deref() {
                                        let known_words = learn_state
                                            .store
                                            .list_dictionary_words(true)
                                            .unwrap_or_default();
                                        let mut shown_card = false;
                                        for (spoken, corrected) in
                                            extract_post_paste_corrections(&pasted_copy, after)
                                        {
                                            let already_known = known_words.iter().any(|w| {
                                                w.spoken.eq_ignore_ascii_case(&spoken)
                                                    && w.written.eq_ignore_ascii_case(&corrected)
                                            });
                                            let _ = learn_state.store.insert_correction_event(
                                                &CorrectionEventRecord {
                                                    id: Uuid::new_v4().to_string(),
                                                    spoken: spoken.clone(),
                                                    corrected: corrected.clone(),
                                                    app_name: Some(app_name_copy.clone()),
                                                    bundle_id: Some(bundle_copy.clone()),
                                                    created_at: Utc::now().to_rfc3339(),
                                                },
                                            );
                                            if !already_known && !shown_card {
                                                let count = learn_state
                                                    .store
                                                    .list_correction_events(Some(50))
                                                    .unwrap_or_default()
                                                    .into_iter()
                                                    .filter(|e| {
                                                        e.spoken.eq_ignore_ascii_case(&spoken)
                                                            && e.corrected
                                                                .eq_ignore_ascii_case(&corrected)
                                                    })
                                                    .count()
                                                    .max(1) as u32;
                                                learn_state.show_word_learn(
                                                    spoken,
                                                    corrected,
                                                    count,
                                                );
                                                shown_card = true;
                                            }
                                        }
                                    }
                                });
                            }
                        }
                    }
                }
            }

            Ok(DictationStopTelemetry {
                final_text,
                model_family: AnalyticsSanitizer::classify_model_family(&stt_out.model_id),
                mic_lost,
                show_clipboard_hint,
                duration_secs,
                transcription_ms,
                post_process_ms,
                cleanup_ms,
                paste_ms,
                did_paste,
                copied_to_clipboard,
                auto_sent,
                paste_method_used,
                used_cleanup,
                cleanup_engine,
                used_transform,
                cleanup_attempted,
                transform_attempted,
                saved_to_history,
            })
        })();

        let mut cmd_gen: u64 = 0;
        if let Ok(mut guard) = self.dictation.lock() {
            cmd_gen = guard.capture_generation;
            if guard.session_id == sess_id {
                guard.phase = "idle".to_string();
                guard.is_recording = false;
                guard.locked = false;
                guard.session_id = None;
                guard.target_caret = None;
                guard.target_window_rect = None;
            }
        }
        self.push("recording.changed", idle_payload.clone());
        self.emit_host(HostEvent::RefreshTrayMenu);

        let telemetry = match result {
            Ok(t) => t,
            Err(err) => {
                if let Ok(mut onb) = self.onboarding.lock() {
                    onb.is_finishing_capture = false;
                }
                if onboarding_open && mode != "command" {
                    self.record_onboarding_practice_failure(false);
                } else if onboarding_open {
                    self.push_onboarding_changed();
                }
                let err_event = if mode == "memo" {
                    "memo_error"
                } else {
                    "dictation_error"
                };
                self.analytics.capture(
                    err_event,
                    build_props([
                        ("stage", json!("finish")),
                        (
                            "error_kind",
                            json!(AnalyticsSanitizer::classify_dictation_error_kind(
                                &err.to_string()
                            )),
                        ),
                        ("model_family", json!(model_family)),
                        ("mode", json!(mode)),
                    ]),
                );
                self.show_dictation_error(err.to_string());
                return Err(err);
            }
        };
        let final_text = telemetry.final_text;
        let model_family = telemetry.model_family;
        let show_clipboard_hint = telemetry.show_clipboard_hint;
        let duration_secs = telemetry.duration_secs;

        if mode == "command" {
            if let Ok(mut onb) = self.onboarding.lock() {
                onb.is_finishing_capture = false;
            }
            if onboarding_open {
                self.push_onboarding_changed();
            }
            if final_text.trim().is_empty() {
                self.restore_indicator_after_transient();
                return Ok(StopDictationOutcome {
                    payload: idle_payload,
                    saved_to_history: false,
                });
            }
            let st = Arc::clone(&self);
            let ctx = target_ctx.map(|c| CommandExecutionContext {
                folder_path: None,
                app_name: Some(c.app_name),
                bundle_id: Some(c.bundle_id),
                window_title: if c.is_excluded { None } else { Some(c.window_title) },
                selected_text: if c.is_excluded { None } else { c.selected_text },
            });
            self.tokio_rt.spawn(async move {
                let outcome = st
                    .run_ai_command(&final_text, None, None, duration_secs, ctx, true)
                    .await;
                let still_current = st
                    .dictation
                    .lock()
                    .map(|g| {
                        g.capture_generation == cmd_gen && !g.is_recording && g.phase == "idle"
                    })
                    .unwrap_or(false);
                if still_current {
                    if outcome.opened {
                        if let Some(reply) = outcome.reply_text {
                            let item_id = outcome.item_id.unwrap_or_default();
                            st.show_command_reply(&outcome.client_name, None, &reply, &item_id, true);
                        } else if outcome.method != "webhook" {
                            if let Some(msg) = outcome.message {
                                st.show_paste_hint(msg);
                            }
                        } else if outcome.steps.as_ref().is_some_and(|v| !v.is_empty()) {
                            st.show_dictation_done(format!("{} done", outcome.client_name));
                        } else {
                            st.show_dictation_done(format!("Sent to {}", outcome.client_name));
                        }
                    } else if let Some(msg) = outcome.message {
                        if msg.to_ascii_lowercase().contains("cancelled") {
                            st.restore_indicator_after_transient();
                        } else {
                            st.show_dictation_error(msg);
                        }
                    } else {
                        st.restore_indicator_after_transient();
                    }
                }
            });
            return Ok(StopDictationOutcome {
                payload: idle_payload,
                saved_to_history: false,
            });
        }

        // Onboarding practice in Resonant's own window: the text shows in the
        // practice card, so a "Copied. Press Ctrl+V" toast would only confuse.
        let onboarding_self_target = onboarding_open && self_targeted;
        let has_text = !final_text.trim().is_empty();
        // Paste recovery only applies when delivery was allowed to run: a lock, sleep or a
        // suppressed auto-paste keeps the text in History only, as on the Mac.
        let recovery_allowed = mode == "dictation"
            && has_text
            && !onboarding_self_target
            && !opts.suppress_auto_paste
            && self.runaway_guard.delivery_still_allowed(lifecycle_epoch);
        if opts.suppress_done_indicator {
            self.restore_indicator_after_transient();
        } else if telemetry.mic_lost {
            crate::runaway_guard::show_microphone_lost_notice(&self, telemetry.saved_to_history);
        } else if recovery_allowed && !telemetry.did_paste {
            self.show_paste_recovery(
                "pasteFailed",
                final_text.clone(),
                telemetry.copied_to_clipboard,
            );
        } else if recovery_allowed && s.auto_send_enabled && !telemetry.auto_sent {
            self.show_paste_recovery(
                "pastedNotSent",
                final_text.clone(),
                telemetry.copied_to_clipboard,
            );
        } else if show_clipboard_hint && !onboarding_self_target {
            self.show_paste_hint("Copied. Press Ctrl+V to paste.".to_string());
        } else if has_text {
            let label = if mode == "memo" {
                "Memo saved"
            } else if onboarding_self_target {
                "Captured"
            } else if telemetry.did_paste {
                "Pasted"
            } else {
                "Saved to History"
            };
            self.show_dictation_done(label.to_string());
        } else {
            self.restore_indicator_after_transient();
        }

        let total_ms = pipeline_started.elapsed().as_millis() as u64;
        let duration_ms = (duration_secs.max(0.0) * 1000.0).round() as u64;
        if !has_text {
            self.analytics.capture(
                "dictation_audio_unrecognized",
                build_props([
                    ("duration_ms", json!(duration_ms)),
                    ("model_family", json!(model_family)),
                    ("mode", json!(mode)),
                ]),
            );
        } else {
            let word_count = final_text.split_whitespace().count() as u64;
            if mode == "memo" {
                self.analytics.capture(
                    "memo_saved",
                    build_props([
                        ("duration_ms", json!(duration_ms)),
                        ("duration_seconds", json!(duration_secs)),
                        ("word_count", json!(word_count)),
                        ("save_audio_enabled", json!(s.save_audio_enabled)),
                        ("transcription_ms", json!(telemetry.transcription_ms)),
                        ("model_family", json!(model_family)),
                    ]),
                );
            } else {
                let (total_dictations_lifetime, is_first_dictation) =
                    self.analytics.record_dictation_completed(word_count);
                let length_bucket =
                    AnalyticsSanitizer::length_bucket(final_text.chars().count());
                let completed_props = build_props([
                    ("mode", json!(mode)),
                    ("model_family", json!(model_family)),
                    ("auto_paste_enabled", json!(true)),
                    ("auto_send_enabled", json!(s.auto_send_enabled)),
                    ("auto_pasted", json!(telemetry.did_paste)),
                    ("auto_sent", json!(telemetry.auto_sent)),
                    ("copy_to_clipboard_enabled", json!(s.copy_to_clipboard_enabled)),
                    ("copied_to_clipboard", json!(telemetry.copied_to_clipboard)),
                    ("paste_delivery_mode", json!(s.paste_delivery_mode)),
                    (
                        "paste_method_used",
                        telemetry
                            .paste_method_used
                            .map(|m| json!(m))
                            .unwrap_or(Value::Null),
                    ),
                    ("selection_transform_used", json!(telemetry.used_transform)),
                    ("ai_cleanup_used", json!(telemetry.used_cleanup)),
                    (
                        "ai_engine",
                        telemetry
                            .cleanup_engine
                            .as_deref()
                            .map(|e| json!(e))
                            .unwrap_or(Value::Null),
                    ),
                    ("duration_ms", json!(duration_ms)),
                    ("duration_seconds", json!(duration_secs)),
                    ("word_count", json!(word_count)),
                    ("pasted_length_bucket", json!(length_bucket)),
                    ("total_ms", json!(total_ms)),
                    ("transcription_ms", json!(telemetry.transcription_ms)),
                    ("post_process_ms", json!(telemetry.post_process_ms)),
                    ("cleanup_ms", json!(telemetry.cleanup_ms)),
                    ("paste_ms", json!(telemetry.paste_ms)),
                    ("is_first_dictation", json!(is_first_dictation)),
                    (
                        "total_dictations_lifetime",
                        json!(total_dictations_lifetime),
                    ),
                    ("self_targeted", json!(self_targeted)),
                ]);
                self.analytics
                    .capture("dictation_completed", completed_props.clone());
                if is_first_dictation {
                    self.analytics
                        .capture("first_dictation_completed", completed_props);
                }

                let delivery_status = if telemetry.did_paste {
                    "pasted"
                } else if show_clipboard_hint {
                    "clipboard_fallback"
                } else {
                    "failed"
                };
                let cleanup_status = if !telemetry.cleanup_attempted {
                    "not_run"
                } else if telemetry.used_cleanup {
                    "applied"
                } else {
                    "failed"
                };
                let transform_status = if !telemetry.transform_attempted {
                    "not_run"
                } else if telemetry.used_transform {
                    "applied"
                } else {
                    "no_change"
                };
                self.analytics.capture(
                    "dictation_quality_v1",
                    build_props([
                        ("schema_version", json!(4)),
                        ("pipeline_name", json!("dictation_quality")),
                        ("measurement_point", json!("windows_delivery")),
                        ("delivery_status", json!(delivery_status)),
                        ("mode", json!(mode)),
                        ("model_family", json!(model_family)),
                        ("paste_delivery_mode", json!(s.paste_delivery_mode)),
                        ("auto_paste_enabled", json!(true)),
                        ("auto_send_enabled", json!(s.auto_send_enabled)),
                        ("copy_to_clipboard_enabled", json!(s.copy_to_clipboard_enabled)),
                        ("cloud_processing_enabled", json!(false)),
                        ("low_latency_mode", json!(false)),
                        ("selection_transform_used", json!(telemetry.used_transform)),
                        ("cleanup_status", json!(cleanup_status)),
                        ("cleanup_attempted", json!(telemetry.cleanup_attempted)),
                        ("transform_status", json!(transform_status)),
                        ("transform_attempted", json!(telemetry.transform_attempted)),
                        ("readback_status", json!("unavailable")),
                        ("quality_evaluable", json!(false)),
                        ("readback_evaluable", json!(false)),
                        ("accepted_readback", json!(false)),
                        ("corrected_readback", json!(false)),
                        ("zero_edit_proxy", json!(false)),
                        ("pasted_length_bucket", json!(length_bucket)),
                        ("total_ms", json!(total_ms)),
                        ("transcription_ms", json!(telemetry.transcription_ms)),
                        ("post_process_ms", json!(telemetry.post_process_ms)),
                        ("cloud_cleanup_ms", json!(telemetry.cleanup_ms)),
                        ("paste_ms", json!(telemetry.paste_ms)),
                    ]),
                );

                if !telemetry.did_paste {
                    let delivery_event = if show_clipboard_hint {
                        "dictation_delivery_recovered"
                    } else {
                        "dictation_delivery_failed"
                    };
                    self.analytics.capture(
                        delivery_event,
                        build_props([
                            ("paste_delivery_mode", json!(s.paste_delivery_mode)),
                            (
                                "paste_method_used",
                                telemetry
                                    .paste_method_used
                                    .map(|m| json!(m))
                                    .unwrap_or(Value::Null),
                            ),
                            ("auto_send_enabled", json!(s.auto_send_enabled)),
                            ("copy_to_clipboard_enabled", json!(s.copy_to_clipboard_enabled)),
                            ("copied_fallback", json!(show_clipboard_hint)),
                            ("word_count", json!(word_count)),
                            ("mode", json!(mode)),
                            ("model_family", json!(model_family)),
                        ]),
                    );
                }
            }
        }

        if onboarding_open {
            if has_text {
                if let Ok(mut onb) = self.onboarding.lock() {
                    onb.is_finishing_capture = false;
                    // A fresh transcript replaces "already activated" too, so a
                    // reopened onboarding shows the new test.
                    if onb.practice_outcome.as_deref() != Some("skipped") {
                        onb.practice_outcome = Some("transcribed".to_string());
                    }
                    onb.practice_preview = Some(final_text.trim().to_string());
                    onb.delivered_app_name = external_app_name;
                }
            } else {
                // Too short, silent, or nothing recognised.
                self.record_onboarding_practice_failure(false);
            }
        }

        self.push("feed.changed", Value::Null);
        self.push_onboarding_changed();
        Ok(StopDictationOutcome {
            payload: idle_payload,
            saved_to_history: telemetry.saved_to_history,
        })
    }

    pub fn cancel_dictation(self: &Arc<Self>) {
        self.cancel_dictation_with_options(None, None, false);
    }

    pub(crate) fn finish_detached_dictation_cancel(
        &self,
        cancelled_generation: u64,
        reason: Option<&str>,
    ) {
        if let Some(r) = reason {
            info!(reason = r, "Completed capture cancellation");
        }
        let still_current_idle = self
            .dictation
            .lock()
            .map(|d| {
                d.capture_generation == cancelled_generation
                    && !d.is_recording
                    && d.phase == "idle"
            })
            .unwrap_or(true);
        if !still_current_idle {
            return;
        }
        self.set_meeting_mic_muted(false);
        if let Ok(hh) = self.hotkey_handle.lock() {
            if let Some(ref h) = *hh {
                h.sync_recording_active(false);
            }
        }
        self.emit_host(HostEvent::TrayState(if self.is_meeting_recording() {
            TrayVisualState::Meeting
        } else {
            TrayVisualState::Idle
        }));
        self.restore_indicator_after_transient();
        self.push(
            "recording.changed",
            json!({ "isRecording": false, "startedAt": null, "source": null, "micName": null }),
        );
        if let Ok(mut onb) = self.onboarding.lock() {
            onb.is_finishing_capture = false;
        }
        self.push_onboarding_changed();
    }

    pub(crate) fn cancel_dictation_with_options(
        self: &Arc<Self>,
        expected_session_id: Option<&str>,
        reason: Option<&str>,
        suppress_sound: bool,
    ) {
        let _ = suppress_sound;
        let (cancelled_gen, sid, sess, ducker) = {
            let mut guard = self.dictation.lock().expect("dictation lock poisoned");
            if let Some(expected) = expected_session_id {
                if guard.session_id.as_deref() != Some(expected) {
                    return;
                }
            }
            guard.detach_active_for_cancel()
        };
        if let Some(ref sid_str) = sid {
            self.runaway_guard
                .disarm_if_matching(None, Some(sid_str), false);
        } else if expected_session_id.is_none() {
            self.runaway_guard.disarm(false);
        }
        if let Some(s) = sess {
            s.cancel();
        }
        if let Some(mut d) = ducker {
            let _ = d.restore();
        }
        self.finish_detached_dictation_cancel(cancelled_gen, reason);
    }

    /// CLI helper for `--transcribe-file <wav>`: downloads the ONNX model if requested & missing,
    /// transcribes with `LocalSttEngine`, runs full `PostProcessor::run`, and optionally saves.
    pub fn transcribe_wav_file_cli(
        self: &Arc<Self>,
        wav_path: &Path,
        model_id: Option<&str>,
        download_if_missing: bool,
        save_to_store: bool,
    ) -> Result<CliTranscriptionReport> {
        let s = self.settings.snapshot();
        let target_model = model_id
            .filter(|m| !m.trim().is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id.clone()
                }
            });

        if !is_dictation_model_downloaded(&self.paths.models_dir, &target_model) {
            if download_if_missing {
                info!(model = %target_model, "Downloading missing ONNX STT model for CLI transcription");
                let dl = &self.downloader;
                let cancel = DownloadCancelToken::new();
                let rt = self.tokio_rt.clone();
                tokio::task::block_in_place(|| {
                    rt.block_on(dl.download_dictation_model(&target_model, cancel, None))
                })
                .map_err(|e| anyhow!("Failed downloading {target_model}: {e}"))?;
            } else {
                return Err(anyhow!(
                    "Model '{target_model}' is not downloaded under {}",
                    self.paths.models_dir.display()
                ));
            }
        }

        let lang = if s.transcription_language == "auto" {
            None
        } else {
            Some(s.transcription_language.as_str())
        };
        let cohere_style = if s.remove_fillers_enabled && s.remove_false_starts_enabled {
            crate::models::transcribe_ffi::TranscriptStyle::Clean
        } else {
            crate::models::transcribe_ffi::TranscriptStyle::Verbatim
        };
        let out = self.stt.transcribe_wav_file_with_options(
            &target_model,
            wav_path,
            lang,
            &s.primed_languages,
            cohere_style,
        )?;
        let timings: Vec<TranscriptTokenTiming> = out
            .tokens
            .iter()
            .map(|t| TranscriptTokenTiming::new(t.text.clone(), t.start as f64, t.end as f64))
            .collect();
        let post = self.run_post_processing(&out.text, &timings, None, lang);
        let processed = post.text.trim().to_string();
        let word_count = processed.split_whitespace().count();

        let saved_id = if save_to_store {
            let id = Uuid::new_v4().to_string();
            let rec = DictationRecord {
                id: id.clone(),
                title: make_short_title(&processed, "CLI Transcription"),
                text: processed.clone(),
                raw_text: Some(out.text.clone()),
                created_at: Utc::now().to_rfc3339(),
                app_name: Some("CLI".to_string()),
                bundle_id: Some("win.resonant-cli.exe".to_string()),
                url: None,
                duration_seconds: out.duration_seconds,
                word_count: word_count as i64,
                folder_path: None,
                audio_path: Some(wav_path.to_string_lossy().to_string()),
                tags: vec!["cli".to_string()],
                context_json: None,
                mode: "dictation".to_string(),
                external_id: None,
            };
            self.store.insert_dictation(&rec)?;
            self.has_any_dictation.store(true, Ordering::Relaxed);
            let _ = self.archive.write_dictation(&rec);
            self.memory.index_dictation(&rec);
            Some(id)
        } else {
            None
        };

        Ok(CliTranscriptionReport {
            raw_text: out.text,
            processed_text: processed,
            model_id: out.model_id,
            backend: out.backend,
            duration_seconds: out.duration_seconds,
            word_count,
            saved_id,
        })
    }

    fn continuation_candidates(&self) -> Vec<ContinuationCandidate> {
        self.store
            .list_meetings(Some(60))
            .unwrap_or_default()
            .iter()
            .filter_map(ContinuationCandidate::from_record)
            .collect()
    }

    pub fn is_meeting_recording_or_processing(&self, id: &str) -> bool {
        if self
            .enhancing_meeting_ids
            .lock()
            .map(|s| s.contains(id))
            .unwrap_or(false)
        {
            return true;
        }
        self.meeting
            .lock()
            .ok()
            .map(|m| m.is_active_or_starting() && m.session_id.as_deref() == Some(id))
            .unwrap_or(false)
    }

    fn build_continuation_seed(&self, meeting_id: &str) -> Result<MeetingContinuationSeed> {
        let trimmed = meeting_id.trim();
        if trimmed.is_empty() {
            return Err(anyhow!("Meeting id is required"));
        }
        if self.is_meeting_recording_or_processing(trimmed) {
            return Err(anyhow!("That meeting is still finalizing. Try again in a moment."));
        }
        let rec = self
            .store
            .get_meeting(trimmed)?
            .ok_or_else(|| anyhow!("Meeting not found"))?;
        if rec.active_jsonl_path.is_some() {
            return Err(anyhow!("That meeting is still recording or finalizing."));
        }
        Ok(MeetingContinuationSeed::from_record(&rec))
    }

    fn make_retry_payload(
        job: &FinalizableMeetingJob,
        duration_secs: f64,
        mixed_16k: Vec<f32>,
        wav_path: Option<std::path::PathBuf>,
    ) -> PendingMeetingRetry {
        PendingMeetingRetry {
            session_id: job.id.clone(),
            title: job.title.clone(),
            app_name: job.app_name.clone(),
            started_at: job.started_at.clone(),
            ended_at: job.ended_at.clone(),
            duration_secs,
            user_notes: job.user_notes.clone(),
            bookmarks: job.bookmarks_vec.clone(),
            event_id: job.event_id.clone(),
            detect_url: job.detect_url.clone(),
            scheduled_start: job.scheduled_start.clone(),
            scheduled_end: job.scheduled_end.clone(),
            organizer: job.organizer.clone(),
            calendar_name: job.calendar_name.clone(),
            location: job.location.clone(),
            people: job.people.clone(),
            continuation_seed: job.continuation_seed.clone(),
            mixed_16k,
            wav_path,
            screen_scenes: job.screen_scenes.clone(),
        }
    }

    pub fn meetings_today_dto(&self) -> Value {
        let s = self.settings.snapshot();
        let now = Utc::now();
        let candidates = self.continuation_candidates();
        let interrupted_id = InterruptedMeetingMarkerStore::load_valid(
            &self.paths.interrupted_meeting_file(),
            now,
        )
        .map(|m| m.meeting_id);
        let last_auto_stopped = self
            .last_auto_stopped_meeting_id
            .lock()
            .ok()
            .and_then(|g| g.clone());

        let events: Vec<Value> = if s.meeting_use_calendar_hints {
            self.calendar
                .todays_events()
                .into_iter()
                .map(|ev| {
                    let recorded_meeting_id =
                        MeetingContinuationMatcher::recorded_meeting_id_for_event(
                            &ev.id,
                            parse_utc(&ev.start),
                            &candidates,
                        );
                    json!({
                        "id": ev.id,
                        "title": ev.title,
                        "start": ev.start,
                        "end": ev.end,
                        "url": ev.url,
                        "attendees": ev.attendees,
                        "recordedMeetingId": recorded_meeting_id,
                    })
                })
                .collect()
        } else {
            Vec::new()
        };

        let has_live_phase = self
            .meeting
            .lock()
            .ok()
            .and_then(|g| g.phase)
            .is_some();
        let mics: Vec<MicSummary> = if has_live_phase {
            enumerate_capture_devices()
                .into_iter()
                .filter(|d| d.is_available)
                .map(|d| MicSummary {
                    uid: d.id,
                    name: d.name,
                })
                .collect()
        } else {
            Vec::new()
        };

        let mut raw_audio_health: Option<crate::audio::MeetingAudioHealth> = None;
        let live = self
            .meeting
            .lock()
            .ok()
            .and_then(|g| g.snapshot(mics))
            .map(|mut snap| {
                if snap.phase == "recording" && !snap.paused {
                    raw_audio_health = self
                        .meeting_loopback
                        .lock()
                        .ok()
                        .and_then(|g| g.as_ref().map(|l| l.health()));
                    snap.audio_health = raw_audio_health.as_ref().and_then(|h| match h {
                        crate::audio::MeetingAudioHealth::DeviceLost(_)
                        | crate::audio::MeetingAudioHealth::BothSilent => h.as_status_string(),
                        _ => None,
                    });
                }
                snap
            })
            .or_else(|| {
                if !s.meeting_join_prompt_enabled {
                    return None;
                }
                let det = detect_running_meeting()?;
                let dismissed = self
                    .dismissed_meeting_keys
                    .lock()
                    .ok()
                    .map(|g| g.contains(&det.app_name))
                    .unwrap_or(false);
                if dismissed {
                    return None;
                }
                let cont_match = MeetingContinuationMatcher::match_target(
                    &ContinuationTarget {
                        calendar_event_id: None,
                        scheduled_start: None,
                        conferencing_url: det.conferencing_url.clone(),
                        detected_app_name: Some(det.app_name.clone()),
                        interrupted_meeting_id: interrupted_id.clone(),
                        last_auto_stopped_meeting_id: last_auto_stopped.clone(),
                        now,
                    },
                    &candidates,
                );
                Some(crate::meetings::LiveMeetingSnapshot {
                    phase: "detecting".to_string(),
                    meeting_id: None,
                    title: Some(det.window_title),
                    app_name: Some(det.app_name),
                    started_at: None,
                    status: None,
                    audio_health: None,
                    error: None,
                    mic_name: None,
                    system_audio: None,
                    notes: None,
                    processing: None,
                    paused: false,
                    active_seconds: None,
                    clock_started_at: None,
                    event_id: None,
                    can_start_room_mode: true,
                    mics: None,
                    mic_uid: None,
                    active_mic_uid: None,
                    detect_url: det.conferencing_url,
                    continuing_meeting_id: cont_match.as_ref().map(|m| m.entry_id.clone()),
                    continuing_meeting_title: cont_match.as_ref().map(|m| m.title.clone()),
                    auto_stop_at: None,
                    auto_stop_reason: None,
                    saved_meeting_id: None,
                    saved_folder_id: None,
                    saved_folder_name: None,
                    saved_filed_reason: None,
                    saved_folders: None,
                    saved_filing_dismissed: None,
                    ai_engine_id: None,
                    ai_engine_label: None,
                    screen_context_enabled: Some(s.meeting_screen_context_enabled),
                    screen_share_active: None,
                    screen_capture_paused: None,
                    screen_share_presenter: None,
                    screen_scene_count: None,
                    latest_screen_scene: None,
                })
            });

        if let Some(health) = raw_audio_health {
            let new_kind: Option<&'static str> = match health {
                crate::audio::MeetingAudioHealth::SystemSilent => Some("system_silent"),
                crate::audio::MeetingAudioHealth::BothSilent => Some("both_silent"),
                crate::audio::MeetingAudioHealth::DeviceLost(_) => Some("device_lost"),
                crate::audio::MeetingAudioHealth::Healthy
                | crate::audio::MeetingAudioHealth::MicSilent => None,
            };
            let transition = self.meeting.lock().ok().and_then(|mut m| {
                if !m.is_recording() || m.paused {
                    return None;
                }
                let prev = m.last_audio_health_alert.clone();
                let next_str = new_kind.map(str::to_string);
                if prev == next_str {
                    return None;
                }
                m.last_audio_health_alert = next_str;
                match (prev, new_kind) {
                    (_, Some(kind)) => Some(("meeting_system_audio_silent", kind.to_string())),
                    (Some(prev_kind), None) => Some(("meeting_system_audio_recovered", prev_kind)),
                    (None, None) => None,
                }
            });
            if let Some((ev, kind)) = transition {
                self.analytics
                    .capture(ev, build_props([("health_kind", json!(kind))]));
            }
        }

        let suppress_recent_continuable = self
            .meeting
            .lock()
            .ok()
            .map(|m| m.is_active_or_starting())
            .unwrap_or(false);
        let recent_continuable: Option<ContinuableMeetingDTO> = if !suppress_recent_continuable {
            MeetingContinuationMatcher::most_recent_continuable(
                &candidates,
                interrupted_id.as_deref(),
                now,
                RECENT_CONTINUABLE_MAX_AGE_SECS,
            )
            .map(|m| ContinuableMeetingDTO {
                id: m.entry_id,
                title: m.title,
                ended_at: m.ended_at.to_rfc3339(),
                interrupted: m.is_interrupted,
            })
        } else {
            None
        };

        json!({
            "calendarAccess": s.meeting_use_calendar_hints,
            "events": events,
            "live": live,
            "recentContinuable": recent_continuable,
        })
    }

    pub async fn live_ai_engine_summary(&self) -> (String, String) {
        let cfg = self.ai_config();
        let caps = AIEngineService::probe_capabilities_cached(&cfg).await;
        let res = AIEngineService::resolve(&cfg, &caps, AITaskKind::MeetingEnhancement);
        (res.engine_id, res.label)
    }

    pub fn start_meeting(
        self: Arc<Self>,
        event_id: Option<&str>,
        room_mode: bool,
        force_new: bool,
    ) -> Result<Value> {
        let s = self.settings.snapshot();
        let cal_ev = event_id.and_then(|eid| {
            self.calendar
                .todays_events()
                .into_iter()
                .find(|e| e.id == eid)
        });
        let detected = detect_running_meeting();

        let title = cal_ev
            .as_ref()
            .map(|e| e.title.clone())
            .or_else(|| detected.as_ref().map(|d| d.window_title.clone()))
            .unwrap_or_else(|| {
                if room_mode {
                    "Room Conversation".to_string()
                } else {
                    "Meeting".to_string()
                }
            });
        let app_name = detected.as_ref().map(|d| d.app_name.clone());
        let resumed_app_name = app_name.clone();
        let process_hint = detected.as_ref().map(|d| d.process_hint.clone());
        let detect_url = cal_ev
            .as_ref()
            .and_then(|e| e.url.clone())
            .or_else(|| detected.as_ref().and_then(|d| d.conferencing_url.clone()));

        if !force_new && !room_mode {
            let now = Utc::now();
            let candidates = self.continuation_candidates();
            let interrupted_id = InterruptedMeetingMarkerStore::load_valid(
                &self.paths.interrupted_meeting_file(),
                now,
            )
            .map(|m| m.meeting_id);
            let last_auto_stopped = self
                .last_auto_stopped_meeting_id
                .lock()
                .ok()
                .and_then(|g| g.clone());
            if let Some(matched) = MeetingContinuationMatcher::match_target(
                &ContinuationTarget {
                    calendar_event_id: event_id.map(String::from),
                    scheduled_start: cal_ev.as_ref().and_then(|e| parse_utc(&e.start)),
                    conferencing_url: detect_url.clone(),
                    detected_app_name: app_name.clone(),
                    interrupted_meeting_id: interrupted_id,
                    last_auto_stopped_meeting_id: last_auto_stopped,
                    now,
                },
                &candidates,
            ) {
                if matched.strength == MatchStrength::Strong
                    && !self.is_meeting_recording_or_processing(&matched.entry_id)
                {
                    return self.continue_meeting(&matched.entry_id, room_mode);
                }
            }
        }

        let (_, routing) = self.resolve_mic_routing();
        let mic_uid = routing.resolved_device.as_ref().map(|d| d.id.clone());
        let mic_name = routing.resolved_device_name.clone();
        let is_calendar_backed = cal_ev.is_some();
        let cal_people: Vec<Person> = cal_ev
            .as_ref()
            .map(|e| {
                e.attendee_names
                    .iter()
                    .filter_map(|raw| {
                        let t = raw.trim();
                        if t.is_empty() {
                            None
                        } else if t.contains('@') {
                            Some(Person {
                                name: None,
                                email: Some(t.to_string()),
                            })
                        } else {
                            Some(Person {
                                name: Some(t.to_string()),
                                email: None,
                            })
                        }
                    })
                    .collect()
            })
            .unwrap_or_default();

        let (session_id, prior_auto_stop) = {
            let mut m = self.meeting.lock().expect("meeting lock poisoned");
            if m.is_active_or_starting() {
                drop(m);
                return Ok(self.meetings_today_dto());
            }
            if m.phase == Some(MeetingPhase::Error) && m.pending_retry.is_some() {
                drop(m);
                return Err(anyhow!(
                    "Previous meeting failed to transcribe and has unsaved audio. Retry transcription or dismiss it before starting a new recording."
                ));
            }
            m.mic_uid = mic_uid.clone();
            m.mic_name = mic_name.clone();
            let sid = m.start_session(
                title,
                app_name.clone(),
                event_id.map(String::from),
                detect_url,
                room_mode,
            );
            if let Some(ref ev) = cal_ev {
                m.scheduled_start = Some(ev.start.clone());
                m.scheduled_end = Some(ev.end.clone());
                m.organizer = ev.organizer.clone();
                m.calendar_name = ev.calendar_name.clone();
                m.location = ev.location.clone();
                m.people = cal_people;
            }
            m.tracked_process_hint = process_hint;
            m.phase = Some(MeetingPhase::Starting);
            let prior_auto_stop = m.last_auto_stopped.take();
            (sid, prior_auto_stop)
        };
        if let Some((stopped_at, prior_reason, prior_app)) = prior_auto_stop {
            if stopped_at.elapsed().as_secs_f64() <= 300.0
                && (prior_app == "unknown" || resumed_app_name.as_deref().is_none_or(|a| a == prior_app))
            {
                self.analytics.capture(
                    "meeting_resumed_after_auto_stop",
                    build_props([
                        ("seconds_since_auto_stop", json!(stopped_at.elapsed().as_secs())),
                        ("prior_reason", json!(prior_reason)),
                        ("app_name", json!(prior_app)),
                        ("smart_auto_stop_enabled", json!(s.labs_smart_auto_stop_enabled)),
                        ("start_origin", json!(if room_mode { "room" } else { "manual" })),
                    ]),
                );
            }
        }
        if let Ok(mut sh) = self.auto_stop_shadow.lock() {
            sh.reset(room_mode);
        }

        let wav_path = if s.meeting_save_audio && !s.hipaa_mode {
            Some(self.paths.audio_dir.join(format!("meeting_{session_id}.wav")))
        } else {
            None
        };

        self.launch_meeting_capture(
            session_id,
            mic_uid,
            wav_path,
            room_mode,
            app_name,
            is_calendar_backed,
            false,
        )
    }

    pub fn continue_meeting(
        self: Arc<Self>,
        meeting_id: &str,
        room_mode: bool,
    ) -> Result<Value> {
        let s = self.settings.snapshot();
        {
            let m = self.meeting.lock().expect("meeting lock poisoned");
            if m.is_active_or_starting() {
                drop(m);
                return Ok(self.meetings_today_dto());
            }
            if m.phase == Some(MeetingPhase::Error) && m.pending_retry.is_some() {
                drop(m);
                return Err(anyhow!(
                    "Previous meeting failed to transcribe and has unsaved audio. Retry transcription or dismiss it before continuing."
                ));
            }
        }

        let seed = self.build_continuation_seed(meeting_id)?;
        let detected = detect_running_meeting();
        let override_app_name = detected.as_ref().and_then(|d| {
            let compatible = seed
                .prior_app_name
                .as_deref()
                .is_none_or(|p| p.eq_ignore_ascii_case(&d.app_name));
            if compatible {
                Some(d.app_name.clone())
            } else {
                None
            }
        });
        let override_detect_url = detected.as_ref().and_then(|d| {
            let compatible = override_app_name.is_some();
            if compatible {
                d.conferencing_url.clone()
            } else {
                None
            }
        });

        let is_calendar_backed = seed.prior_calendar_event_id.is_some();
        let effective_app_name = override_app_name
            .clone()
            .or_else(|| seed.prior_app_name.clone());
        let has_prior_audio = seed.prior_audio_path.is_some();

        let (_, routing) = self.resolve_mic_routing();
        let mic_uid = routing.resolved_device.as_ref().map(|d| d.id.clone());
        let mic_name = routing.resolved_device_name.clone();

        let session_id = {
            let mut m = self.meeting.lock().expect("meeting lock poisoned");
            if m.is_active_or_starting() {
                drop(m);
                return Ok(self.meetings_today_dto());
            }
            if m.phase == Some(MeetingPhase::Error) && m.pending_retry.is_some() {
                drop(m);
                return Err(anyhow!(
                    "Previous meeting failed to transcribe and has unsaved audio. Retry transcription or dismiss it before continuing."
                ));
            }
            m.mic_uid = mic_uid.clone();
            m.mic_name = mic_name.clone();
            let sid = m.start_continued_session(
                seed,
                override_app_name,
                override_detect_url,
                room_mode,
            );
            m.phase = Some(MeetingPhase::Starting);
            sid
        };

        let wav_path = if s.meeting_save_audio && !s.hipaa_mode {
            if has_prior_audio {
                Some(
                    self.paths
                        .audio_dir
                        .join(format!("meeting_{session_id}_seg_{}.wav", Uuid::new_v4().simple())),
                )
            } else {
                Some(self.paths.audio_dir.join(format!("meeting_{session_id}.wav")))
            }
        } else {
            None
        };

        self.launch_meeting_capture(
            session_id,
            mic_uid,
            wav_path,
            room_mode,
            effective_app_name,
            is_calendar_backed,
            true,
        )
    }

    fn launch_meeting_capture(
        self: Arc<Self>,
        session_id: String,
        mic_uid: Option<String>,
        wav_path: Option<std::path::PathBuf>,
        room_mode: bool,
        app_name: Option<String>,
        is_calendar_backed: bool,
        is_continuation: bool,
    ) -> Result<Value> {
        let s = self.settings.snapshot();
        let normalized_app =
            AnalyticsSanitizer::normalize_meeting_app_name(app_name.as_deref(), room_mode);
        let capture_mode = if room_mode { "room" } else { "meeting" };

        let paused_media = if s.pause_media_while_recording {
            toggle_media_play_pause().is_ok()
        } else {
            false
        };

        let lvl_state = Arc::clone(&self);
        let tick_ctr = Arc::new(AtomicU64::new(0));
        let on_levels = Arc::new(move |lv: MeetingLevels| {
            lvl_state.push(
                "meeting.level",
                json!({ "me": lv.me, "them": lv.them }),
            );
            let n = tick_ctr.fetch_add(1, Ordering::Relaxed);
            if n % 3 == 0 {
                let is_dict_busy = lvl_state
                    .dictation
                    .try_lock()
                    .map(|d| d.is_recording || d.phase != "idle")
                    .unwrap_or(false);
                if !is_dict_busy {
                    lvl_state.emit_meeting_indicator(lv.me.max(lv.them));
                }
            }
        });

        let loopback = match MeetingLoopbackSession::start(
            LoopbackConfig {
                mic_device_uid: mic_uid,
                capture_system_audio: !room_mode,
                save_stereo_wav_path: wav_path,
                level_push_hz: 15,
            },
            Some(on_levels),
        ) {
            Ok(lb) => lb,
            Err(err) => {
                if let Ok(mut m) = self.meeting.lock() {
                    if m.session_id.as_deref() == Some(&session_id) {
                        m.reset_to_idle();
                    }
                }
                if paused_media {
                    let _ = toggle_media_play_pause();
                }
                self.analytics.capture(
                    "meeting_recording_error",
                    build_props([
                        ("phase", json!("start")),
                        (
                            "error_kind",
                            json!(AnalyticsSanitizer::classify_meeting_error_kind(
                                &err.to_string()
                            )),
                        ),
                        ("backend", json!(s.meeting_transcription_backend)),
                    ]),
                );
                self.push("meeting.changed", Value::Null);
                return Err(err);
            }
        };

        // Atomically install the loopback session and transition to Recording under one
        // `meeting` -> `meeting_loopback` lock order. If cancelled/superseded during startup,
        // keep `Processing` ownership until `loopback.stop()` joins cleanly before emitting Idle.
        let cancelled_lb = {
            let mut m = self.meeting.lock().expect("meeting lock poisoned");
            if m.session_id.as_deref() == Some(&session_id)
                && m.phase == Some(MeetingPhase::Starting)
                && !m.cancel_requested
            {
                if let Ok(mut lb) = self.meeting_loopback.lock() {
                    if self.dictation.try_lock().map(|d| d.is_recording).unwrap_or(false) {
                        loopback.set_mic_muted(true);
                    }
                    *lb = Some(loopback);
                    m.phase = Some(MeetingPhase::Recording);
                    m.paused_media = paused_media;
                    m.screen_context_enabled = s.meeting_screen_context_enabled;
                    None
                } else {
                    m.phase = Some(MeetingPhase::Processing);
                    Some((true, loopback))
                }
            } else {
                let owned = m.session_id.as_deref() == Some(&session_id);
                if owned {
                    m.phase = Some(MeetingPhase::Processing);
                }
                Some((owned, loopback))
            }
        };

        if let Some((owned, lb)) = cancelled_lb {
            let _ = lb.stop();
            let emit_idle = if owned {
                let mut m = self.meeting.lock().expect("meeting lock poisoned");
                if m.session_id.as_deref() == Some(&session_id) {
                    m.reset_to_idle();
                    true
                } else {
                    false
                }
            } else {
                false
            };
            if paused_media {
                let _ = toggle_media_play_pause();
            }
            if emit_idle {
                self.emit_host(HostEvent::TrayState(TrayVisualState::Idle));
                self.hide_indicator();
                self.push("meeting.changed", Value::Null);
            }
            return Ok(self.meetings_today_dto());
        }

        self.persist_active_meeting_row();
        self.emit_host(HostEvent::TrayState(TrayVisualState::Meeting));
        self.emit_host(HostEvent::RefreshTrayMenu);
        if s.meeting_auto_open_floating_notes {
            if let Ok(mut c) = self.companion.lock() {
                c.set_mode("panel");
                c.dismissed_until_new_meeting = false;
            }
            self.emit_host(HostEvent::SetCompanionMode("panel".to_string()));
            self.push_to(Surface::Companion, "companion.mode", json!({ "mode": "panel" }));
            if s.meeting_indicator_style == "screenEdge" {
                self.hide_indicator();
            } else {
                self.emit_meeting_indicator(0.0);
            }
        } else if s.meeting_indicator_style == "screenEdge" {
            if let Ok(mut c) = self.companion.lock() {
                c.set_mode("dock");
                c.dismissed_until_new_meeting = false;
            }
            self.emit_host(HostEvent::SetCompanionMode("dock".to_string()));
            self.push_to(Surface::Companion, "companion.mode", json!({ "mode": "dock" }));
            self.hide_indicator();
        } else {
            self.emit_meeting_indicator(0.0);
        }
        self.push("meeting.changed", Value::Null);
        self.sync_meeting_screen_worker();
        self.analytics.capture(
            "meeting_recording_started",
            build_props([
                ("app_name", json!(normalized_app)),
                ("capture_mode", json!(capture_mode)),
                ("backend", json!(s.meeting_transcription_backend)),
                ("is_calendar_backed", json!(is_calendar_backed)),
                ("room_mode", json!(room_mode)),
                ("continued", json!(is_continuation)),
            ]),
        );
        Ok(self.meetings_today_dto())
    }

    pub fn toggle_meeting_pause(&self) -> bool {
        let paused_now = if let Ok(mut m) = self.meeting.lock() {
            m.toggle_pause();
            m.paused
        } else {
            false
        };
        if let Ok(lb) = self.meeting_loopback.lock() {
            if let Some(ref s) = *lb {
                s.set_paused(paused_now);
            }
        }
        self.emit_meeting_indicator(0.0);
        self.push("meeting.changed", Value::Null);
        paused_now
    }

    fn close_companion_immediately(&self) {
        if let Ok(mut c) = self.companion.lock() {
            c.set_mode("closed");
        }
        self.emit_host(HostEvent::SetCompanionMode("closed".to_string()));
    }

    pub fn is_app_terminating(&self) -> bool {
        self.app_terminating.load(Ordering::Acquire)
    }

    pub fn mark_app_terminating(&self) -> bool {
        self.app_terminating.swap(true, Ordering::SeqCst)
    }

    fn build_record_from_recorder_state(
        m: &MeetingRecorderState,
        wav_path: Option<std::path::PathBuf>,
        duration_seconds: f64,
        ended_at: Option<String>,
        active_jsonl_path: Option<String>,
    ) -> MeetingRecord {
        let id = m
            .session_id
            .clone()
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let title = m.title.clone().unwrap_or_else(|| "Meeting".to_string());
        let started_at = m
            .started_at_iso
            .clone()
            .unwrap_or_else(|| Utc::now().to_rfc3339());
        let bookmarks: Vec<Bookmark> = m
            .bookmarks
            .iter()
            .map(|b| Bookmark {
                label: b.label.clone(),
                seconds: b.seconds,
            })
            .collect();
        let user_notes = if m.notes.trim().is_empty() {
            None
        } else {
            Some(m.notes.clone())
        };

        if let Some(ref seed) = m.continuation_seed {
            let (_, _, prior_transcript_md, prior_word_count) = merge_continued_transcript(
                &seed.prior_transcript_lines,
                &seed.prior_speaker_aliases,
                &[],
                0.0,
            );
            let effective_audio = wav_path.or_else(|| seed.prior_audio_path.clone());
            MeetingRecord {
                id,
                title: if title.trim().is_empty() {
                    seed.prior_title.clone()
                } else {
                    title
                },
                started_at: seed.original_started_at.clone(),
                ended_at,
                scheduled_start: seed
                    .prior_scheduled_start
                    .clone()
                    .or_else(|| m.scheduled_start.clone()),
                scheduled_end: seed
                    .prior_scheduled_end
                    .clone()
                    .or_else(|| m.scheduled_end.clone()),
                duration_seconds: duration_seconds.max(seed.prior_recorded_seconds),
                word_count: prior_word_count,
                app_name: m.app_name.clone().or_else(|| seed.prior_app_name.clone()),
                conferencing_url: m
                    .detect_url
                    .clone()
                    .or_else(|| seed.prior_conferencing_url.clone()),
                organizer: seed.prior_organizer.clone().or_else(|| m.organizer.clone()),
                calendar_name: seed
                    .prior_calendar_name
                    .clone()
                    .or_else(|| m.calendar_name.clone()),
                location: seed.prior_location.clone().or_else(|| m.location.clone()),
                calendar_account: seed.prior_calendar_account.clone(),
                is_recurring: seed.prior_is_recurring,
                summary: seed.prior_summary.clone(),
                enhanced_notes: seed.prior_enhanced_notes.clone(),
                user_notes,
                post_meeting_notes: seed.prior_post_meeting_notes.clone(),
                action_items: seed.prior_action_items.clone(),
                bookmarks,
                people: if seed.prior_people.is_empty() {
                    m.people.clone()
                } else {
                    seed.prior_people.clone()
                },
                transcript_md: prior_transcript_md,
                refined_transcript_md: seed.prior_refined_transcript_md.clone(),
                speaker_aliases: seed.prior_speaker_aliases.clone(),
                has_audio: effective_audio.is_some(),
                audio_path: effective_audio.map(|p| p.to_string_lossy().to_string()),
                folder_id: seed.prior_folder_id.clone(),
                pinned: seed.prior_pinned,
                template_id: seed.prior_template_id.clone(),
                active_jsonl_path,
                tags: seed.prior_tags.clone(),
                enhanced_notes_engine: seed.prior_enhanced_notes_engine.clone(),
                calendar_event_id: m
                    .event_id
                    .clone()
                    .or_else(|| seed.prior_calendar_event_id.clone()),
                screen_scenes: seed.merged_screen_scenes(&m.screen_scenes),
            }
        } else {
            MeetingRecord {
                id,
                title,
                started_at,
                ended_at,
                scheduled_start: m.scheduled_start.clone(),
                scheduled_end: m.scheduled_end.clone(),
                duration_seconds,
                word_count: 0,
                app_name: m.app_name.clone(),
                conferencing_url: m.detect_url.clone(),
                organizer: m.organizer.clone(),
                calendar_name: m.calendar_name.clone(),
                location: m.location.clone(),
                calendar_account: None,
                is_recurring: false,
                summary: None,
                enhanced_notes: None,
                user_notes,
                post_meeting_notes: None,
                action_items: Vec::new(),
                bookmarks,
                people: m.people.clone(),
                transcript_md: None,
                refined_transcript_md: None,
                speaker_aliases: HashMap::new(),
                has_audio: wav_path.is_some(),
                audio_path: wav_path.map(|p| p.to_string_lossy().to_string()),
                folder_id: None,
                pinned: false,
                template_id: None,
                active_jsonl_path,
                tags: Vec::new(),
                enhanced_notes_engine: None,
                screen_scenes: m.screen_scenes.clone(),
                calendar_event_id: m.event_id.clone(),
            }
        }
    }

    pub fn persist_active_meeting_row(&self) {
        let draft = {
            let Ok(m) = self.meeting.lock() else {
                return;
            };
            if !m.is_recording() {
                return;
            }
            let active_secs = m.active_seconds();
            Self::build_record_from_recorder_state(
                &m,
                None,
                active_secs,
                None,
                Some("live".to_string()),
            )
        };
        if let Err(err) = self.store.insert_meeting(&draft) {
            warn!(error = %err, "Failed persisting active meeting row");
            return;
        }
        if let Ok(mut guard) = self.last_note_autosave_at.lock() {
            *guard = Some(Instant::now());
        }
    }

    pub fn autosave_active_meeting(&self) {
        let payload = {
            let Ok(m) = self.meeting.lock() else {
                return;
            };
            if !m.is_recording() {
                return;
            }
            let Some(id) = m.session_id.clone() else {
                return;
            };
            let notes = if m.notes.trim().is_empty() {
                None
            } else {
                Some(m.notes.clone())
            };
            let bookmarks: Vec<Bookmark> = m
                .bookmarks
                .iter()
                .map(|b| Bookmark {
                    label: b.label.clone(),
                    seconds: b.seconds,
                })
                .collect();
            (id, notes, bookmarks, m.active_seconds())
        };
        let (id, notes, bookmarks, active_secs) = payload;
        let now_iso = Utc::now().to_rfc3339();
        match self.store.autosave_meeting_notes(
            &id,
            notes.as_deref(),
            &bookmarks,
            active_secs,
            &now_iso,
        ) {
            Ok(true) => {
                if let Ok(mut guard) = self.last_note_autosave_at.lock() {
                    *guard = Some(Instant::now());
                }
            }
            Ok(false) => {
                self.persist_active_meeting_row();
            }
            Err(err) => {
                warn!(error = %err, meeting_id = %id, "Failed autosaving live meeting notes");
            }
        }
    }

    pub fn autosave_active_meeting_if_due(&self, interval: Duration) {
        let is_due = self
            .last_note_autosave_at
            .lock()
            .ok()
            .map(|g| g.is_none_or(|last| last.elapsed() >= interval))
            .unwrap_or(true);
        if is_due {
            self.autosave_active_meeting();
        }
    }

    pub fn recover_interrupted_meetings_on_startup(&self) {
        let active = match self.store.list_active_meetings() {
            Ok(rows) => rows,
            Err(err) => {
                warn!(error = %err, "Failed listing interrupted active meetings on startup");
                return;
            }
        };
        if active.is_empty() {
            return;
        }
        let now = Utc::now();
        let mut latest_marker: Option<(String, chrono::DateTime<Utc>)> = None;

        for mut rec in active {
            rec.active_jsonl_path = None;
            let ended_dt = rec
                .ended_at
                .as_deref()
                .and_then(parse_utc)
                .or_else(|| parse_utc(&rec.started_at))
                .unwrap_or(now);
            if rec.ended_at.is_none() {
                rec.ended_at = Some(ended_dt.to_rfc3339());
            }
            if let Err(err) = self.store.insert_meeting(&rec) {
                warn!(error = %err, meeting_id = %rec.id, "Failed finalizing recovered meeting");
                continue;
            }
            let _ = self.archive.write_meeting(&rec);

            let age = (now - ended_dt).num_seconds();
            if (-60..=INTERRUPTED_WINDOW_SECS).contains(&age) {
                let replace = latest_marker
                    .as_ref()
                    .is_none_or(|(_, prev_dt)| ended_dt > *prev_dt);
                if replace {
                    latest_marker = Some((rec.id.clone(), ended_dt));
                }
            }
        }

        if let Some((mid, ended_dt)) = latest_marker {
            let marker_path = self.paths.interrupted_meeting_file();
            if InterruptedMeetingMarkerStore::load_valid(&marker_path, now).is_none() {
                if let Err(err) = InterruptedMeetingMarkerStore::save(&marker_path, &mid, ended_dt) {
                    warn!(error = %err, meeting_id = %mid, "Failed saving interrupted meeting marker");
                }
            }
        }
    }

    pub fn prepare_for_shutdown(self: &Arc<Self>) {
        if self.mark_app_terminating() {
            return;
        }

        enum ShutdownAction {
            None,
            SaveRecording {
                draft: MeetingRecord,
                seed: Option<MeetingContinuationSeed>,
                seg_fallback_secs: f64,
                paused_media: bool,
                loopback: Option<MeetingLoopbackSession>,
            },
            SaveRetry(MeetingRecord),
        }

        let now = Utc::now();
        let now_iso = now.to_rfc3339();

        let action = {
            let mut m = self.meeting.lock().expect("meeting lock poisoned");
            if m.phase == Some(MeetingPhase::Starting) {
                m.cancel_requested = true;
                m.phase = None;
                let pm = std::mem::take(&mut m.paused_media);
                drop(m);
                let lb = self
                    .meeting_loopback
                    .lock()
                    .ok()
                    .and_then(|mut g| g.take());
                if let Some(lb_sess) = lb {
                    let _ = lb_sess.stop();
                }
                if pm {
                    let _ = toggle_media_play_pause();
                }
                return;
            } else if m.is_recording() {
                let total_active = m.active_seconds();
                let seed = m.continuation_seed.clone();
                let seg_fallback_secs = if let Some(ref s) = seed {
                    (total_active - s.prior_recorded_seconds.max(0.0)).max(0.0)
                } else {
                    total_active
                };
                let draft = Self::build_record_from_recorder_state(
                    &m,
                    None,
                    total_active,
                    Some(now_iso.clone()),
                    None,
                );
                let pm = std::mem::take(&mut m.paused_media);
                m.phase = None;
                m.session_id = None;
                m.continuation_seed = None;
                m.auto_stop_at = None;
                let lb = self
                    .meeting_loopback
                    .lock()
                    .ok()
                    .and_then(|mut g| g.take());
                ShutdownAction::SaveRecording {
                    draft,
                    seed,
                    seg_fallback_secs,
                    paused_media: pm,
                    loopback: lb,
                }
            } else if m.phase == Some(MeetingPhase::Error) {
                if let Some(retry) = m.pending_retry.take() {
                    m.phase = None;
                    m.error_message = None;
                    let bookmarks = retry
                        .bookmarks
                        .into_iter()
                        .map(|b| Bookmark {
                            label: b.label,
                            seconds: b.seconds,
                        })
                        .collect();
                    let rec = MeetingRecord {
                        id: retry.session_id,
                        title: retry.title,
                        started_at: retry.started_at,
                        ended_at: Some(retry.ended_at),
                        scheduled_start: retry.scheduled_start,
                        scheduled_end: retry.scheduled_end,
                        duration_seconds: retry.duration_secs,
                        word_count: 0,
                        app_name: retry.app_name,
                        conferencing_url: retry.detect_url,
                        organizer: retry.organizer,
                        calendar_name: retry.calendar_name,
                        location: retry.location,
                        calendar_account: None,
                        is_recurring: false,
                        summary: None,
                        enhanced_notes: None,
                        user_notes: if retry.user_notes.trim().is_empty() {
                            None
                        } else {
                            Some(retry.user_notes)
                        },
                        post_meeting_notes: None,
                        action_items: Vec::new(),
                        bookmarks,
                        people: retry.people,
                        transcript_md: None,
                        refined_transcript_md: None,
                        speaker_aliases: HashMap::new(),
                        has_audio: retry.wav_path.is_some(),
                        audio_path: retry.wav_path.map(|p| p.to_string_lossy().to_string()),
                        folder_id: None,
                        pinned: false,
                        template_id: None,
                        active_jsonl_path: None,
                        tags: Vec::new(),
                        enhanced_notes_engine: None,
                        calendar_event_id: retry.event_id,
                        screen_scenes: retry.screen_scenes,
                    };
                    ShutdownAction::SaveRetry(rec)
                } else {
                    ShutdownAction::None
                }
            } else {
                ShutdownAction::None
            }
        };

        let saved_rec = match action {
            ShutdownAction::None => None,
            ShutdownAction::SaveRetry(rec) => Some(rec),
            ShutdownAction::SaveRecording {
                mut draft,
                seed,
                seg_fallback_secs,
                paused_media,
                loopback,
            } => {
                if paused_media {
                    let _ = toggle_media_play_pause();
                }
                let (seg_dur, seg_wav) = if let Some(lb) = loopback {
                    match lb.stop() {
                        Ok(cap) => (cap.duration_secs.max(seg_fallback_secs), cap.wav_path),
                        Err(err) => {
                            warn!(error = %err, "Failed stopping meeting loopback cleanly on shutdown");
                            (seg_fallback_secs, None)
                        }
                    }
                } else {
                    (seg_fallback_secs, None)
                };

                if let Some(ref s) = seed {
                    draft.duration_seconds = s.prior_recorded_seconds + seg_dur;
                    let final_wav = match (&s.prior_audio_path, seg_wav) {
                        (Some(prior_wav), Some(new_wav)) if prior_wav != &new_wav => {
                            merge_stereo_wav_segments(prior_wav, &new_wav).ok().or_else(|| Some(prior_wav.clone()))
                        }
                        (Some(prior_wav), _) => Some(prior_wav.clone()),
                        (None, new_opt) => new_opt,
                    };
                    draft.has_audio = final_wav.is_some();
                    draft.audio_path = final_wav.map(|p| p.to_string_lossy().to_string());
                } else {
                    draft.duration_seconds = seg_dur;
                    if let Some(wav) = seg_wav {
                        draft.has_audio = true;
                        draft.audio_path = Some(wav.to_string_lossy().to_string());
                    }
                }
                Some(draft)
            }
        };

        if let Some(rec) = saved_rec {
            if let Err(err) = self.store.insert_meeting(&rec) {
                warn!(error = %err, meeting_id = %rec.id, "Failed flushing interrupted meeting on shutdown");
            } else {
                let _ = self.archive.write_meeting(&rec);
                self.memory.index_meeting(&rec);
                let _ = InterruptedMeetingMarkerStore::save(
                    &self.paths.interrupted_meeting_file(),
                    &rec.id,
                    now,
                );
            }
        }
    }

    fn transcribe_meeting_chunked(
        &self,
        model_id: &str,
        mixed: &[f32],
    ) -> Result<crate::models::TranscriptionOutput> {
        const CHUNK_SAMPLES: usize = 30 * 16_000;
        let s = self.settings.snapshot();
        let is_cohere2 = model_id.starts_with("cohere-transcribe-2");
        let lang = if is_cohere2
            && s.transcription_language != "auto"
            && !s.transcription_language.trim().is_empty()
        {
            Some(s.transcription_language.as_str())
        } else {
            None
        };
        if mixed.len() <= CHUNK_SAMPLES {
            let _lock = self.stt_lock.lock().expect("stt lock poisoned");
            return self.stt.transcribe_samples_with_options(
                model_id,
                mixed,
                lang,
                &s.primed_languages,
                crate::models::transcribe_ffi::TranscriptStyle::Verbatim,
            );
        }
        let mut texts = Vec::new();
        let mut tokens = Vec::new();
        let mut backend = String::new();
        let mut execution_backend = crate::models::ExecutionBackend::Cpu;
        let mut offset = 0usize;
        while offset < mixed.len() {
            if self.dictation_waiting_stt.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(25));
            }
            let end = (offset + CHUNK_SAMPLES).min(mixed.len());
            let chunk_offset_secs = offset as f32 / 16_000.0;
            let out = {
                let _lock = self.stt_lock.lock().expect("stt lock poisoned");
                self.stt.transcribe_samples_with_options(
                    model_id,
                    &mixed[offset..end],
                    lang,
                    &s.primed_languages,
                    crate::models::transcribe_ffi::TranscriptStyle::Verbatim,
                )?
            };
            backend = out.backend;
            execution_backend = out.execution_backend;
            let trimmed = out.text.trim();
            if !trimmed.is_empty() {
                texts.push(trimmed.to_string());
            }
            for mut tok in out.tokens {
                tok.start += chunk_offset_secs;
                tok.end += chunk_offset_secs;
                tokens.push(tok);
            }
            offset = end;
        }
        let joined = if is_cohere2 {
            crate::models::transcribe_ffi::join_chunk_texts(&texts)
        } else {
            texts.join(" ")
        };
        Ok(crate::models::TranscriptionOutput {
            text: joined,
            tokens,
            duration_seconds: mixed.len() as f64 / 16_000.0,
            backend,
            model_id: model_id.to_string(),
            execution_backend,
        })
    }

    pub fn stop_meeting(self: Arc<Self>) -> Result<Value> {
        self.stop_meeting_with_reason(false)
    }

    pub fn stop_meeting_with_reason(self: Arc<Self>, auto_stopped: bool) -> Result<Value> {
        let retry_payload = {
            let mut m = self.meeting.lock().expect("meeting lock poisoned");
            if m.phase == Some(MeetingPhase::Error) && m.pending_retry.is_some() {
                m.phase = Some(MeetingPhase::Processing);
                m.set_processing_stage(0);
                m.error_message = None;
                m.auto_stop_at = None;
                m.auto_stop_reason = None;
                m.paused = false;
                m.pending_retry.take()
            } else {
                None
            }
        };

        let s = self.settings.snapshot();
        let job = if let Some(retry) = retry_payload {
            self.stop_meeting_screen_worker();
            FinalizableMeetingJob {
                id: retry.session_id,
                screen_scenes: retry.screen_scenes,
                title: retry.title,
                app_name: retry.app_name,
                started_at: retry.started_at,
                ended_at: retry.ended_at,
                fallback_secs: retry.duration_secs,
                user_notes: retry.user_notes,
                bookmarks_vec: retry.bookmarks,
                event_id: retry.event_id,
                detect_url: retry.detect_url,
                scheduled_start: retry.scheduled_start,
                scheduled_end: retry.scheduled_end,
                organizer: retry.organizer,
                calendar_name: retry.calendar_name,
                location: retry.location,
                people: retry.people,
                continuation_seed: retry.continuation_seed,
                auto_stopped,
                retry_mixed: Some(retry.mixed_16k),
                retry_wav: retry.wav_path,
                loopback: None,
                room_mode: false,
            }
        } else {
            let (snapshot, loopback, paused_media, cancelled_starting) = {
                let mut m = self.meeting.lock().expect("meeting lock poisoned");
                if m.phase == Some(MeetingPhase::Starting) {
                    m.cancel_requested = true;
                    let pm = std::mem::take(&mut m.paused_media);
                    (None, None, pm, true)
                } else if !m.is_recording() {
                    let pm = std::mem::take(&mut m.paused_media);
                    drop(m);
                    if pm {
                        let _ = toggle_media_play_pause();
                    }
                    self.close_companion_immediately();
                    return Ok(self.meetings_today_dto());
                } else {
                    m.phase = Some(MeetingPhase::Processing);
                    m.set_processing_stage(0);
                    m.error_message = None;
                    m.auto_stop_at = None;
                    m.auto_stop_reason = None;
                    let pm = std::mem::take(&mut m.paused_media);
                    let total_active = m.active_seconds();
                    let continuation_seed = m.continuation_seed.take();
                    let seg_fallback_secs = if let Some(ref seed) = continuation_seed {
                        (total_active - seed.prior_recorded_seconds.max(0.0)).max(0.0)
                    } else {
                        total_active
                    };
                    let snap = (
                        m.session_id
                            .clone()
                            .unwrap_or_else(|| Uuid::new_v4().to_string()),
                        m.title.clone().unwrap_or_else(|| "Meeting".to_string()),
                        m.app_name.clone(),
                        m.started_at_iso
                            .clone()
                            .unwrap_or_else(|| Utc::now().to_rfc3339()),
                        seg_fallback_secs,
                        m.notes.clone(),
                        m.bookmarks.clone(),
                        m.event_id.clone(),
                        m.detect_url.clone(),
                        m.scheduled_start.clone(),
                        m.scheduled_end.clone(),
                        m.organizer.clone(),
                        m.calendar_name.clone(),
                        m.location.clone(),
                        m.people.clone(),
                        continuation_seed,
                        !m.system_audio_enabled,
                        {
                            let final_secs = m.active_seconds();
                            if let Some(last) = m.screen_scenes.last_mut() {
                                last.ended_at_seconds = last.ended_at_seconds.max(final_secs);
                                last.dwell_seconds =
                                    (last.ended_at_seconds - last.started_at_seconds).max(0.0);
                            }
                            std::mem::take(&mut m.screen_scenes)
                        },
                    );
                    let lb = self
                        .meeting_loopback
                        .lock()
                        .ok()
                        .and_then(|mut g| g.take());
                    (Some(snap), lb, pm, false)
                }
            };

            self.stop_meeting_screen_worker();
            if cancelled_starting {
                if paused_media {
                    let _ = toggle_media_play_pause();
                }
                self.close_companion_immediately();
                self.push("meeting.changed", Value::Null);
                return Ok(self.meetings_today_dto());
            }

            let (
                id,
                title,
                app_name,
                started_at,
                fallback_secs,
                user_notes,
                bookmarks_vec,
                event_id,
                detect_url,
                scheduled_start,
                scheduled_end,
                organizer,
                calendar_name,
                location,
                people,
                continuation_seed,
                room_mode,
                screen_scenes,
            ) = snapshot.expect("recording snapshot");
            if paused_media {
                let _ = toggle_media_play_pause();
            }
            if !s.labs_smart_auto_stop_enabled
                && s.meeting_auto_stop_enabled
                && self.analytics.is_extended_telemetry_allowed()
            {
                if let Ok(sh) = self.auto_stop_shadow.lock() {
                    let props = sh.finalize_props(
                        Instant::now(),
                        fallback_secs,
                        app_name.as_deref(),
                        auto_stopped,
                    );
                    drop(sh);
                    self.analytics.capture("meeting_auto_stop_shadow", props);
                }
            }
            FinalizableMeetingJob {
                id,
                screen_scenes,
                title,
                app_name,
                started_at,
                ended_at: Utc::now().to_rfc3339(),
                fallback_secs,
                user_notes,
                bookmarks_vec,
                event_id,
                detect_url,
                scheduled_start,
                scheduled_end,
                organizer,
                calendar_name,
                location,
                people,
                continuation_seed,
                auto_stopped,
                retry_mixed: None,
                retry_wav: None,
                loopback,
                room_mode,
            }
        };

        // Close floating companion immediately and clear live recording indicators.
        self.close_companion_immediately();
        if let Ok(mut dismissed) = self.dismissed_meeting_keys.lock() {
            dismissed.clear();
        }
        self.emit_host(HostEvent::TrayState(TrayVisualState::Idle));
        self.emit_host(HostEvent::RefreshTrayMenu);
        self.hide_indicator();

        // Persist provisional record immediately so Main App opens directly to this meeting
        // while transcription and AI enhancement finish inline in the background.
        let provisional_bookmarks: Vec<Bookmark> = job
            .bookmarks_vec
            .iter()
            .map(|b| Bookmark {
                label: b.label.clone(),
                seconds: b.seconds,
            })
            .collect();
        let provisional = if let Some(ref seed) = job.continuation_seed {
            let (_, _, prior_transcript_md, prior_word_count) = merge_continued_transcript(
                &seed.prior_transcript_lines,
                &seed.prior_speaker_aliases,
                &[],
                0.0,
            );
            let audio_ref = job.retry_wav.as_ref().or(seed.prior_audio_path.as_ref());
            MeetingRecord {
                id: job.id.clone(),
                title: job.title.clone(),
                started_at: seed.original_started_at.clone(),
                ended_at: Some(job.ended_at.clone()),
                scheduled_start: seed
                    .prior_scheduled_start
                    .clone()
                    .or_else(|| job.scheduled_start.clone()),
                scheduled_end: seed
                    .prior_scheduled_end
                    .clone()
                    .or_else(|| job.scheduled_end.clone()),
                duration_seconds: seed.prior_recorded_seconds + job.fallback_secs,
                word_count: prior_word_count,
                app_name: job.app_name.clone().or_else(|| seed.prior_app_name.clone()),
                conferencing_url: job
                    .detect_url
                    .clone()
                    .or_else(|| seed.prior_conferencing_url.clone()),
                organizer: seed.prior_organizer.clone().or_else(|| job.organizer.clone()),
                calendar_name: seed
                    .prior_calendar_name
                    .clone()
                    .or_else(|| job.calendar_name.clone()),
                location: seed.prior_location.clone().or_else(|| job.location.clone()),
                calendar_account: seed.prior_calendar_account.clone(),
                is_recurring: seed.prior_is_recurring,
                summary: seed.prior_summary.clone(),
                enhanced_notes: seed.prior_enhanced_notes.clone(),
                user_notes: if job.user_notes.trim().is_empty() {
                    None
                } else {
                    Some(job.user_notes.clone())
                },
                post_meeting_notes: seed.prior_post_meeting_notes.clone(),
                action_items: seed.prior_action_items.clone(),
                bookmarks: provisional_bookmarks,
                people: if seed.prior_people.is_empty() {
                    job.people.clone()
                } else {
                    seed.prior_people.clone()
                },
                transcript_md: prior_transcript_md,
                refined_transcript_md: seed.prior_refined_transcript_md.clone(),
                speaker_aliases: seed.prior_speaker_aliases.clone(),
                has_audio: audio_ref.is_some(),
                audio_path: audio_ref.map(|p| p.to_string_lossy().to_string()),
                folder_id: seed.prior_folder_id.clone(),
                pinned: seed.prior_pinned,
                template_id: seed.prior_template_id.clone(),
                active_jsonl_path: None,
                tags: seed.prior_tags.clone(),
                enhanced_notes_engine: seed.prior_enhanced_notes_engine.clone(),
                calendar_event_id: job
                    .event_id
                    .clone()
                    .or_else(|| seed.prior_calendar_event_id.clone()),
                screen_scenes: seed.merged_screen_scenes(&job.screen_scenes),
            }
        } else {
            MeetingRecord {
                id: job.id.clone(),
                title: job.title.clone(),
                started_at: job.started_at.clone(),
                ended_at: Some(job.ended_at.clone()),
                scheduled_start: job.scheduled_start.clone(),
                scheduled_end: job.scheduled_end.clone(),
                duration_seconds: job.fallback_secs,
                word_count: 0,
                app_name: job.app_name.clone(),
                conferencing_url: job.detect_url.clone(),
                organizer: job.organizer.clone(),
                calendar_name: job.calendar_name.clone(),
                location: job.location.clone(),
                calendar_account: None,
                is_recurring: false,
                summary: None,
                enhanced_notes: None,
                user_notes: if job.user_notes.trim().is_empty() {
                    None
                } else {
                    Some(job.user_notes.clone())
                },
                post_meeting_notes: None,
                action_items: Vec::new(),
                bookmarks: provisional_bookmarks,
                people: job.people.clone(),
                transcript_md: None,
                refined_transcript_md: None,
                speaker_aliases: HashMap::new(),
                has_audio: job.retry_wav.is_some(),
                audio_path: job
                    .retry_wav
                    .as_ref()
                    .map(|p| p.to_string_lossy().to_string()),
                folder_id: None,
                pinned: false,
                template_id: None,
                active_jsonl_path: None,
                tags: Vec::new(),
                enhanced_notes_engine: None,
                calendar_event_id: job.event_id.clone(),
                screen_scenes: job.screen_scenes.clone(),
            }
        };
        let _ = self.store.insert_meeting(&provisional);
        if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
            set.insert(job.id.clone());
        }
        self.push("feed.changed", Value::Null);
        self.push("meeting.changed", Value::Null);

        if s.meeting_auto_open_enhanced_notes {
            let route = json!({ "screen": "meetings", "itemId": job.id });
            if auto_stopped {
                self.emit_host(HostEvent::ShowMainBackground { route: Some(route) });
            } else {
                self.emit_host(HostEvent::ShowMain { route: Some(route) });
            }
        }

        let dto = self.meetings_today_dto();
        let st = Arc::clone(&self);
        self.tokio_rt.spawn_blocking(move || {
            st.finalize_meeting_in_background(job);
        });
        Ok(dto)
    }

    fn finalize_meeting_in_background(self: Arc<Self>, mut job: FinalizableMeetingJob) {
        let s = self.settings.snapshot();
        let id = job.id.clone();
        let room_mode = job.room_mode;

        let (mixed, duration_secs, wav_path_opt) = if let Some(pre_mixed) = job.retry_mixed.take() {
            (pre_mixed, job.fallback_secs, job.retry_wav.take())
        } else if let Some(lb) = job.loopback.take() {
            match lb.stop() {
                Ok(cap) => (
                    cap.mixed_16k,
                    cap.duration_secs.max(job.fallback_secs),
                    cap.wav_path,
                ),
                Err(err) => {
                    if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
                        set.remove(&id);
                    }
                    let err_msg = format!(
                        "Audio capture failed to finalize ({err}). Retry to save your notes and bookmarks, or dismiss."
                    );
                    let retry = Self::make_retry_payload(&job, job.fallback_secs, Vec::new(), None);
                    if let Ok(mut m) = self.meeting.lock() {
                        m.phase = Some(MeetingPhase::Error);
                        m.error_message = Some(err_msg);
                        m.notes = job.user_notes.clone();
                        m.bookmarks = job.bookmarks_vec.clone();
                        m.pending_retry = Some(retry);
                    }
                    self.analytics.capture(
                        "meeting_recording_error",
                        build_props([
                            ("phase", json!("finalize")),
                            (
                                "error_kind",
                                json!(AnalyticsSanitizer::classify_meeting_error_kind(
                                    &err.to_string()
                                )),
                            ),
                            ("backend", json!(s.meeting_transcription_backend)),
                        ]),
                    );
                    self.push("meeting.changed", Value::Null);
                    self.push("feed.changed", Value::Null);
                    return;
                }
            }
        } else {
            (Vec::new(), job.fallback_secs, None)
        };

        let model_id = meeting_backend_catalog()
            .into_iter()
            .find(|b| b.id == s.meeting_transcription_backend)
            .and_then(|b| b.shared_dictation_model_id)
            .unwrap_or(crate::models::DEFAULT_DICTATION_MODEL_ID)
            .to_string();

        let mut transcript_lines = Vec::new();
        let mut word_count: i64 = 0;
        let mut used_diarizer = false;
        let mut transcription_ms: u64 = 0;

        if !mixed.is_empty() {
            if let Ok(mut m) = self.meeting.lock() {
                m.set_processing_stage(1);
            }
            self.push("meeting.changed", Value::Null);
            if !is_dictation_model_downloaded(&self.paths.models_dir, &model_id) {
                if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
                    set.remove(&id);
                }
                let err_msg = format!(
                    "Meeting transcription model '{model_id}' is not downloaded yet. Download it in Settings -> Speech Models, then retry."
                );
                let retry = Self::make_retry_payload(&job, duration_secs, mixed, wav_path_opt);
                if let Ok(mut m) = self.meeting.lock() {
                    m.phase = Some(MeetingPhase::Error);
                    m.error_message = Some(err_msg);
                    m.pending_retry = Some(retry);
                }
                self.analytics.capture(
                    "meeting_recording_error",
                    build_props([
                        ("phase", json!("model_missing")),
                        ("error_kind", json!("model_unavailable")),
                        ("backend", json!(s.meeting_transcription_backend)),
                    ]),
                );
                self.push("meeting.changed", Value::Null);
                self.push("feed.changed", Value::Null);
                return;
            }
            let screen_ctx_packet =
                crate::meetings::screen_context::build_context_packet_from_scenes(
                    job.app_name.as_deref(),
                    &job.screen_scenes,
                );
            let tx_started = Instant::now();
            let stt_res = self.transcribe_meeting_chunked(&model_id, &mixed);
            match stt_res {
                Ok(stt_out) => {
                    self.mark_local_model_loaded();
                    if self.diarizer.is_model_available() && !stt_out.tokens.is_empty() {
                        if let Ok(diar) = self.diarizer.diarize_samples(
                            &mixed,
                            parakeet_rs::sortformer::StreamingProfile::offline(),
                        ) {
                            if !diar.turns.is_empty() {
                                used_diarizer = true;
                                for (spk, start, _end, txt) in
                                    assign_speakers_to_tokens(&stt_out.tokens, &diar.turns)
                                {
                                    let clean = self
                                        .run_post_processing_with_packet(
                                            &txt,
                                            &[],
                                            None,
                                            screen_ctx_packet.as_ref(),
                                            None,
                                        )
                                        .text;
                                    word_count += clean.split_whitespace().count() as i64;
                                    transcript_lines.push(MeetingTranscriptLine {
                                        speaker_label: spk,
                                        text: clean,
                                        offset_seconds: start,
                                    });
                                }
                            }
                        }
                    }
                    if !used_diarizer && !stt_out.text.trim().is_empty() {
                        let clean = self
                            .run_post_processing_with_packet(
                                &stt_out.text,
                                &[],
                                None,
                                screen_ctx_packet.as_ref(),
                                None,
                            )
                            .text;
                        word_count = clean.split_whitespace().count() as i64;
                        transcript_lines.push(MeetingTranscriptLine {
                            speaker_label: "Speaker 1".to_string(),
                            text: clean,
                            offset_seconds: 0.0,
                        });
                    }
                }
                Err(err) => {
                    if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
                        set.remove(&id);
                    }
                    let err_msg = format!(
                        "Meeting transcription failed ({err}). Retry or dismiss without losing notes."
                    );
                    let retry = Self::make_retry_payload(&job, duration_secs, mixed, wav_path_opt);
                    if let Ok(mut m) = self.meeting.lock() {
                        m.phase = Some(MeetingPhase::Error);
                        m.error_message = Some(err_msg);
                        m.pending_retry = Some(retry);
                    }
                    self.analytics.capture(
                        "meeting_recording_error",
                        build_props([
                            ("phase", json!("transcribe")),
                            (
                                "error_kind",
                                json!(AnalyticsSanitizer::classify_meeting_error_kind(
                                    &err.to_string()
                                )),
                            ),
                            ("backend", json!(s.meeting_transcription_backend)),
                        ]),
                    );
                    self.push("meeting.changed", Value::Null);
                    self.push("feed.changed", Value::Null);
                    return;
                }
            }
            transcription_ms = tx_started.elapsed().as_millis() as u64;
        }

        let has_new_lines = !transcript_lines.is_empty();
        let (final_wav_opt, total_duration_secs, final_lines, final_aliases, transcript_md, final_word_count) =
            if let Some(ref seed) = job.continuation_seed {
                let merged_wav = match (&seed.prior_audio_path, wav_path_opt.clone()) {
                    (Some(prior_wav), Some(new_wav)) if prior_wav != &new_wav => {
                        match merge_stereo_wav_segments(prior_wav, &new_wav) {
                            Ok(merged_path) => Some(merged_path),
                            Err(err) => {
                                warn!(
                                    error = %err,
                                    "failed to merge continued meeting WAV segments; preserving prior audio"
                                );
                                Some(prior_wav.clone())
                            }
                        }
                    }
                    (Some(prior_wav), Some(_)) => Some(prior_wav.clone()),
                    (Some(prior_wav), None) => Some(prior_wav.clone()),
                    (None, new_opt) => new_opt,
                };
                let (merged_lines, merged_aliases, merged_md, merged_words) =
                    merge_continued_transcript(
                        &seed.prior_transcript_lines,
                        &seed.prior_speaker_aliases,
                        &transcript_lines,
                        seed.effective_base_offset_seconds(),
                    );
                (
                    merged_wav,
                    seed.prior_recorded_seconds + duration_secs,
                    merged_lines,
                    merged_aliases,
                    merged_md,
                    merged_words,
                )
            } else {
                let md = if transcript_lines.is_empty() {
                    None
                } else {
                    Some(
                        transcript_lines
                            .iter()
                            .map(|l| {
                                format!(
                                    "**{}** ({})\n{}",
                                    l.speaker_label,
                                    crate::meetings::format_citation(l.offset_seconds),
                                    l.text
                                )
                            })
                            .collect::<Vec<_>>()
                            .join("\n\n"),
                    )
                };
                (
                    wav_path_opt.clone(),
                    duration_secs,
                    transcript_lines,
                    HashMap::new(),
                    md,
                    word_count,
                )
            };

        if let Ok(mut m) = self.meeting.lock() {
            m.set_processing_stage(2);
        }
        self.push("meeting.changed", Value::Null);

        let preferred_tpl_id = job
            .continuation_seed
            .as_ref()
            .and_then(|seed| seed.prior_template_id.as_deref())
            .unwrap_or(&s.meeting_default_template_id);
        let tpl = self
            .template_store
            .read()
            .map(|ts| ts.suggested_template(Some(&job.title), Some(preferred_tpl_id)))
            .unwrap_or_else(|_| crate::meetings::MeetingTemplate::built_in_templates().remove(0));

        let synth_started = Instant::now();
        let synth = self.synthesize_meeting_notes_sync_with_screens(
            &job.title,
            &final_lines,
            &job.user_notes,
            &tpl,
            MeetingSummaryStyle::from_wire(&s.meeting_summary_style),
            &job.screen_scenes,
        );
        let summary_ms = synth_started.elapsed().as_millis() as u64;
        let summary_length = synth.summary.chars().count() as u64;
        let action_item_count = synth.action_items.len() as u64;
        let summary_engine = synth.engine_name.clone();
        let has_notes = !job.user_notes.trim().is_empty();
        let utterance_count = final_lines.len() as u64;
        let speaker_count = final_lines
            .iter()
            .map(|l| l.speaker_label.as_str())
            .collect::<HashSet<_>>()
            .len() as u64;

        let bookmarks: Vec<Bookmark> = job
            .bookmarks_vec
            .iter()
            .map(|b| Bookmark {
                label: b.label.clone(),
                seconds: b.seconds,
            })
            .collect();
        let action_items: Vec<ActionItem> = synth
            .action_items
            .into_iter()
            .map(|a| ActionItem {
                id: Some(a.id),
                text: a.text,
                owner: a.owner,
                due: a.due,
                done: a.done,
                seconds: a.seconds,
            })
            .collect();

        let rec = if let Some(ref seed) = job.continuation_seed {
            MeetingRecord {
                id: id.clone(),
                title: job.title.clone(),
                started_at: seed.original_started_at.clone(),
                ended_at: Some(job.ended_at.clone()),
                scheduled_start: seed
                    .prior_scheduled_start
                    .clone()
                    .or_else(|| job.scheduled_start.clone()),
                scheduled_end: seed
                    .prior_scheduled_end
                    .clone()
                    .or_else(|| job.scheduled_end.clone()),
                duration_seconds: total_duration_secs,
                word_count: final_word_count,
                app_name: job.app_name.clone().or_else(|| seed.prior_app_name.clone()),
                conferencing_url: job
                    .detect_url
                    .clone()
                    .or_else(|| seed.prior_conferencing_url.clone()),
                organizer: seed.prior_organizer.clone().or_else(|| job.organizer.clone()),
                calendar_name: seed
                    .prior_calendar_name
                    .clone()
                    .or_else(|| job.calendar_name.clone()),
                location: seed.prior_location.clone().or_else(|| job.location.clone()),
                calendar_account: seed.prior_calendar_account.clone(),
                is_recurring: seed.prior_is_recurring,
                summary: Some(synth.summary),
                enhanced_notes: Some(synth.enhanced_notes),
                user_notes: if job.user_notes.trim().is_empty() {
                    None
                } else {
                    Some(job.user_notes.clone())
                },
                post_meeting_notes: seed.prior_post_meeting_notes.clone(),
                action_items,
                bookmarks,
                people: if seed.prior_people.is_empty() {
                    job.people.clone()
                } else {
                    seed.prior_people.clone()
                },
                transcript_md,
                refined_transcript_md: if has_new_lines {
                    None
                } else {
                    seed.prior_refined_transcript_md.clone()
                },
                speaker_aliases: final_aliases,
                has_audio: final_wav_opt.is_some(),
                audio_path: final_wav_opt
                    .as_ref()
                    .map(|p| p.to_string_lossy().to_string()),
                folder_id: seed.prior_folder_id.clone(),
                pinned: seed.prior_pinned,
                template_id: Some(tpl.id.clone()),
                active_jsonl_path: None,
                tags: seed.prior_tags.clone(),
                enhanced_notes_engine: synth.engine_name.clone(),
                calendar_event_id: job
                    .event_id
                    .clone()
                    .or_else(|| seed.prior_calendar_event_id.clone()),
                screen_scenes: seed.merged_screen_scenes(&job.screen_scenes),
            }
        } else {
            MeetingRecord {
                id: id.clone(),
                title: job.title.clone(),
                started_at: job.started_at.clone(),
                ended_at: Some(job.ended_at.clone()),
                scheduled_start: job.scheduled_start.clone(),
                scheduled_end: job.scheduled_end.clone(),
                duration_seconds: total_duration_secs,
                word_count: final_word_count,
                app_name: job.app_name.clone(),
                conferencing_url: job.detect_url.clone(),
                organizer: job.organizer.clone(),
                calendar_name: job.calendar_name.clone(),
                location: job.location.clone(),
                calendar_account: None,
                is_recurring: false,
                summary: Some(synth.summary),
                enhanced_notes: Some(synth.enhanced_notes),
                user_notes: if job.user_notes.trim().is_empty() {
                    None
                } else {
                    Some(job.user_notes.clone())
                },
                post_meeting_notes: None,
                action_items,
                bookmarks,
                people: job.people.clone(),
                transcript_md,
                refined_transcript_md: None,
                speaker_aliases: final_aliases,
                has_audio: final_wav_opt.is_some(),
                audio_path: final_wav_opt
                    .as_ref()
                    .map(|p| p.to_string_lossy().to_string()),
                folder_id: None,
                pinned: false,
                template_id: Some(tpl.id.clone()),
                active_jsonl_path: None,
                tags: Vec::new(),
                enhanced_notes_engine: synth.engine_name.clone(),
                calendar_event_id: job.event_id.clone(),
                screen_scenes: job.screen_scenes.clone(),
            }
        };

        if let Err(err) = self.store.insert_meeting(&rec) {
            if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
                set.remove(&id);
            }
            let err_msg = format!(
                "Failed saving meeting ({err}). Retry or dismiss without losing notes."
            );
            let retry = Self::make_retry_payload(&job, duration_secs, mixed, final_wav_opt);
            if let Ok(mut m) = self.meeting.lock() {
                m.phase = Some(MeetingPhase::Error);
                m.error_message = Some(err_msg);
                m.pending_retry = Some(retry);
            }
            self.analytics.capture(
                "meeting_recording_error",
                build_props([
                    ("phase", json!("save")),
                    (
                        "error_kind",
                        json!(AnalyticsSanitizer::classify_meeting_error_kind(
                            &err.to_string()
                        )),
                    ),
                    ("backend", json!(s.meeting_transcription_backend)),
                ]),
            );
            self.push("meeting.changed", Value::Null);
            self.push("feed.changed", Value::Null);
            return;
        }
        let _ = self.archive.write_meeting(&rec);
        self.memory.index_meeting(&rec);

        self.analytics.capture(
            "meeting_recording_completed",
            build_props([
                (
                    "app_name",
                    json!(AnalyticsSanitizer::normalize_meeting_app_name(
                        rec.app_name.as_deref(),
                        room_mode,
                    )),
                ),
                ("duration_seconds", json!(rec.duration_seconds)),
                ("word_count", json!(rec.word_count)),
                ("has_notes", json!(has_notes)),
                (
                    "summarization_enabled",
                    json!(s.meeting_summarization_enabled),
                ),
                ("backend", json!(s.meeting_transcription_backend)),
                ("speaker_count", json!(speaker_count)),
                ("utterance_count", json!(utterance_count)),
                ("used_diarizer", json!(used_diarizer)),
                ("transcription_ms", json!(transcription_ms)),
                ("summary_ms", json!(summary_ms)),
                ("has_audio", json!(rec.has_audio)),
                ("room_mode", json!(room_mode)),
            ]),
        );
        if s.meeting_summarization_enabled {
            self.analytics.capture(
                "meeting_summary_generated",
                build_props([
                    ("duration_seconds", json!(rec.duration_seconds)),
                    ("word_count", json!(rec.word_count)),
                    ("summary_length", json!(summary_length)),
                    (
                        "engine",
                        summary_engine
                            .as_deref()
                            .map(|e| json!(e))
                            .unwrap_or(Value::Null),
                    ),
                    ("latency_ms", json!(summary_ms)),
                    ("action_item_count", json!(action_item_count)),
                ]),
            );
        }

        let saved_id = rec.id.clone();
        let saved_title = rec.title.clone();
        if let Ok(mut last) = self.last_auto_stopped_meeting_id.lock() {
            *last = if job.auto_stopped {
                Some(saved_id.clone())
            } else {
                None
            };
        }
        InterruptedMeetingMarkerStore::clear_if_matching(
            &self.paths.interrupted_meeting_file(),
            &saved_id,
        );
        let live_s = self.settings.snapshot();
        if live_s.meeting_webhook_enabled
            && !live_s.meeting_webhook_url.trim().is_empty()
            && !live_s.hipaa_mode
        {
            let wh_state = Arc::clone(&self);
            let url = live_s.meeting_webhook_url.clone();
            let wh_meeting_id = saved_id.clone();
            let secret = self
                .settings
                .get_secret(SECRET_MEETING_WEBHOOK)
                .ok()
                .flatten()
                .unwrap_or_default();
            let mut detail = rec.to_detail();
            self.enrich_meeting_detail(&mut detail);
            let payload = json!({
                "event": "meeting.saved",
                "meeting": detail,
            });
            self.tokio_rt.spawn(async move {
                let fresh = wh_state.settings.snapshot();
                if fresh.hipaa_mode
                    || !fresh.meeting_webhook_enabled
                    || fresh.meeting_webhook_url.trim() != url.trim()
                {
                    return;
                }
                let d = wh_state
                    .webhooks
                    .deliver(&url, &secret, "meeting.saved", &payload)
                    .await;
                let _ = wh_state.store.upsert_webhook_delivery(&WebhookDeliveryDTO {
                    id: d.id,
                    meeting_id: Some(wh_meeting_id),
                    event: d.event,
                    webhook_url: d.webhook_url,
                    state: d.state,
                    attempts: d.attempts as i64,
                    last_error: d.last_error,
                    last_status_code: d.last_status_code.map(|c| c as i64),
                    created_at: d.created_at,
                    last_attempt_at: d.last_attempt_at,
                    next_attempt_at: d.next_attempt_at,
                });
            });
        }

        if let Ok(mut set) = self.enhancing_meeting_ids.lock() {
            set.remove(&saved_id);
        }
        let residual_paused_media = if let Ok(mut m) = self.meeting.lock() {
            let pm = std::mem::take(&mut m.paused_media);
            m.reset_to_idle();
            pm
        } else {
            false
        };
        if residual_paused_media {
            let _ = toggle_media_play_pause();
        }
        send_windows_toast(
            "Meeting saved",
            &format!("{}: notes and transcript are ready.", saved_title),
            None,
        );
        self.emit_host(HostEvent::RefreshTrayMenu);
        self.push("meeting.changed", Value::Null);
        self.push("feed.changed", Value::Null);
    }

    pub fn ask_meeting(
        &self,
        question: Option<&str>,
        recipe_raw: Option<&str>,
        meeting_id: Option<&str>,
    ) -> Result<AskResult> {
        let custom_tpl = recipe_raw.and_then(|id| {
            self.ask_template_store
                .read()
                .ok()
                .and_then(|s| s.template_for(id))
        });
        let recipe = recipe_raw.and_then(MeetingAskRecipe::from_wire);
        let display_title = question
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| custom_tpl.as_ref().map(|t| t.title.clone()))
            .or_else(|| recipe.map(|r| r.title().to_string()))
            .unwrap_or_else(|| "Summarize key points".to_string());
        let q = question
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| custom_tpl.as_ref().map(|t| t.prompt.clone()))
            .or_else(|| recipe.map(|r| r.prompt().to_string()))
            .unwrap_or_else(|| "Summarize key points".to_string());

        let ctx = if let Some(mid) = meeting_id.filter(|s| !s.trim().is_empty()) {
            let rec = self
                .store
                .get_meeting(mid)?
                .ok_or_else(|| anyhow!("Meeting not found"))?;
            let lines = rec
                .transcript_md
                .as_deref()
                .map(|md| parse_transcript_markdown(md, &rec.speaker_aliases))
                .unwrap_or_default();
            MeetingQAContext {
                title: rec.title,
                duration_seconds: rec.duration_seconds,
                attendees: rec.people.iter().map(|p| p.display_name()).collect(),
                human_notes: rec.user_notes.unwrap_or_default(),
                enhanced_notes: rec.enhanced_notes,
                transcript_lines: lines,
                bookmarks: rec
                    .bookmarks
                    .into_iter()
                    .map(|b| crate::meetings::MeetingBookmark {
                        label: b.label,
                        seconds: b.seconds,
                    })
                    .collect(),
                screen_scenes: rec.screen_scenes,
            }
        } else {
            let m = self.meeting.lock().expect("meeting lock poisoned");
            MeetingQAContext {
                title: m.title.clone().unwrap_or_else(|| "Live Meeting".to_string()),
                duration_seconds: m.active_seconds(),
                attendees: Vec::new(),
                human_notes: m.notes.clone(),
                enhanced_notes: None,
                transcript_lines: m
                    .utterances
                    .iter()
                    .map(|u| MeetingTranscriptLine {
                        speaker_label: u.speaker.clone(),
                        text: u.text.clone(),
                        offset_seconds: u.offset_seconds,
                    })
                    .collect(),
                bookmarks: m.bookmarks.clone(),
        screen_scenes: m.screen_scenes.clone(),
            }
        };

        let ai_cfg = self.ai_config();
        let caps = tokio::task::block_in_place(|| {
            self.tokio_rt
                .block_on(AIEngineService::probe_capabilities(&ai_cfg))
        });
        let res = AIEngineService::resolve(&ai_cfg, &caps, AITaskKind::MeetingAsk);
        if res.is_available && res.engine_id != "offline" {
            let timeline_preview = if ctx.screen_scenes.is_empty() {
                ctx.transcript_lines
                    .iter()
                    .take(80)
                    .map(|l| {
                        format!(
                            "[{}] {}: {}",
                            crate::meetings::format_citation(l.offset_seconds),
                            l.speaker_label,
                            l.text
                        )
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            } else {
                crate::meetings::screen_context::format_interleaved_context(
                    &ctx.transcript_lines,
                    &ctx.screen_scenes,
                    24_000,
                )
            };
            let user_prompt = format!(
                "Meeting: {}\n\nNotes:\n{}\n\nTranscript & Shared Screens:\n{}\n\nQuestion: {}",
                ctx.title, ctx.human_notes, timeline_preview, q
            );
            let sys = "Answer the question concisely using ONLY facts from this meeting transcript, notes, and shared screens. Cite timestamps as [M:SS].";
            if let Some((answer, engine)) = tokio::task::block_in_place(|| {
                self.tokio_rt.block_on(AIEngineService::complete(
                    sys,
                    &user_prompt,
                    AITaskKind::MeetingAsk,
                    &ai_cfg,
                    800,
                ))
            }) {
                let mut citations: Vec<AskCitation> = ctx
                    .transcript_lines
                    .iter()
                    .take(3)
                    .map(|l| AskCitation {
                        seconds: l.offset_seconds,
                        speaker: l.speaker_label.clone(),
                        excerpt: l.text.clone(),
                    })
                    .collect();
                for s in ctx.screen_scenes.iter().take(2) {
                    citations.push(AskCitation {
                        seconds: s.started_at_seconds,
                        speaker: format!(
                            "Screen · {}",
                            s.presenter.as_deref().unwrap_or(s.kind.display_label())
                        ),
                        excerpt: s
                            .visual_summary
                            .clone()
                            .unwrap_or_else(|| s.title.clone()),
                    });
                }
                return Ok(AskResult {
                    question: display_title,
                    answer,
                    citations,
                    engine,
                });
            }
        }

        let mut local = LocalMeetingQAEngine::answer(&q, recipe, &ctx);
        local.question = display_title;
        Ok(local)
    }

    pub fn import_audio_meeting_from_path(self: &Arc<Self>, path: &Path) -> Result<MeetingRecord> {
        let model_id = if self.settings.snapshot().selected_model_id.is_empty() {
            crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
        } else {
            self.settings.snapshot().selected_model_id
        };
        if !is_dictation_model_downloaded(&self.paths.models_dir, &model_id) {
            return Err(anyhow!("Download a speech model first to transcribe imported audio."));
        }

        let fmt = AudioFormat::from_path(path);
        let decoded = if matches!(fmt, Some(AudioFormat::Wav)) {
            crate::importers::decode_wav(path).map_err(|e| anyhow!("{e}"))?
        } else {
            return Err(anyhow!("Currently WAV files are natively decoded for meeting audio import."));
        };

        let s = self.settings.snapshot();
        let is_cohere2 = model_id.starts_with("cohere-transcribe-2");
        let lang = if is_cohere2
            && s.transcription_language != "auto"
            && !s.transcription_language.trim().is_empty()
        {
            Some(s.transcription_language.as_str())
        } else {
            None
        };
        let samples_16k =
            crate::importers::resample_mono(&decoded.samples_mono, decoded.sample_rate, 16_000);
        let stt_out = self.stt.transcribe_samples_with_options(
            &model_id,
            &samples_16k,
            lang,
            &s.primed_languages,
            crate::models::transcribe_ffi::TranscriptStyle::Verbatim,
        )?;
        self.mark_local_model_loaded();
        let title = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("Imported Audio")
            .to_string();

        let id = crate::importers::stable_import_uuid(&path.to_string_lossy()).to_string();
        let line = MeetingTranscriptLine {
            speaker_label: "Speaker 1".to_string(),
            text: self.run_post_processing(&stt_out.text, &[], None, None).text,
            offset_seconds: 0.0,
        };
        let tpl = self
            .template_store
            .read()
            .map(|ts| ts.suggested_template(Some(&title), Some(&s.meeting_default_template_id)))
            .unwrap_or_else(|_| crate::meetings::MeetingTemplate::built_in_templates().remove(0));
        let synth = self.synthesize_meeting_notes_sync(
            &title,
            std::slice::from_ref(&line),
            "",
            &tpl,
            MeetingSummaryStyle::from_wire(&s.meeting_summary_style),
        );
        let now = Utc::now().to_rfc3339();
        let word_count = line.text.split_whitespace().count() as i64;
        let rec = MeetingRecord {
            id,
            title,
            started_at: now.clone(),
            ended_at: Some(now),
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: decoded.duration_seconds,
            word_count,
            app_name: Some("Imported Audio".to_string()),
            conferencing_url: None,
            organizer: None,
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: Some(synth.summary),
            enhanced_notes: Some(synth.enhanced_notes),
            user_notes: None,
            post_meeting_notes: None,
            action_items: synth
                .action_items
                .into_iter()
                .map(|a| ActionItem {
                    id: Some(a.id),
                    text: a.text,
                    owner: a.owner,
                    due: a.due,
                    done: a.done,
                    seconds: a.seconds,
                })
                .collect(),
            bookmarks: Vec::new(),
            people: Vec::new(),
            transcript_md: Some(format!("**Speaker 1** (0:00)\n{}", line.text)),
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: true,
            audio_path: Some(path.to_string_lossy().to_string()),
            folder_id: None,
            pinned: false,
            template_id: Some(tpl.id),
            active_jsonl_path: None,
            tags: vec!["imported".to_string()],
            enhanced_notes_engine: synth.engine_name.clone(),
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        };
        self.store.insert_meeting(&rec)?;
        let _ = self.archive.write_meeting(&rec);
        self.memory.index_meeting(&rec);
        self.push("feed.changed", Value::Null);
        Ok(rec)
    }

    pub async fn synthesize_meeting_notes_async(
        &self,
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
    ) -> SynthesizedNotes {
        self.synthesize_meeting_notes_async_with_screens(
            title,
            lines,
            user_notes,
            template,
            style,
            &[],
        )
        .await
    }

    pub async fn synthesize_meeting_notes_async_with_screens(
        &self,
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
        screen_scenes: &[crate::meetings::screen_context::MeetingScreenScene],
    ) -> SynthesizedNotes {
        let mut synth = LocalMeetingNoteSynthesizer::synthesize_with_screens(
            title,
            lines,
            user_notes,
            template,
            style,
            screen_scenes,
        );
        let s = self.settings.snapshot();
        if (lines.is_empty() && screen_scenes.is_empty()) || !s.meeting_summarization_enabled {
            return synth;
        }
        let ai_cfg = self.ai_config();
        if ai_cfg.mode == AIProcessingMode::Offline {
            return synth;
        }

        let sections_spec = template.prompt_section_list();
        let heading_rule = template.prompt_heading_rule();
        let style_hint = match style {
            MeetingSummaryStyle::BriefBullets => "Keep bullets concise and scannable.",
            MeetingSummaryStyle::ExecutiveSummary => {
                "Focus on executive takeaways, key decisions, and owners."
            }
            MeetingSummaryStyle::DetailedNotes => {
                "Provide detailed, well-structured notes preserving important specifics and timestamps [M:SS]."
            }
        };
        let transcript_buf = if screen_scenes.is_empty() {
            let mut buf = String::new();
            for line in lines {
                let entry = format!(
                    "[{}] {}: {}\n",
                    crate::meetings::format_citation(line.offset_seconds),
                    line.speaker_label,
                    line.text
                );
                if buf.len() + entry.len() > 24_000 {
                    break;
                }
                buf.push_str(&entry);
            }
            buf
        } else {
            crate::meetings::screen_context::format_interleaved_context(
                lines,
                screen_scenes,
                24_000,
            )
        };

        let system = format!(
            "You write crisp, accurate, scannable meeting notes in Markdown.\n\
             Template: {}\n\
             Style: {}\n\
             Sections:\n{}\n\
             Rules:\n\
             - Output ONLY raw Markdown starting immediately with the first '##' heading; never add conversational preambles or closing follow-up questions.\n\
             - Use strictly '##' level-2 headings (never '#' or '###').\n\
             {}\n\
             - When the template starts with an Overview/Summary section, write 2-3 concise sentences (max ~60 words, no bullets).\n\
             - Start discussion bullets with a 1-4 word **bold lead-in:** followed by concise detail, with at most one nested sub-bullet level.\n\
             - Action items quality rules: extract ONLY genuine, concrete future commitments or tasks with an actual deliverable; ignore conversational pleasantries, hypotheticals, negated statements, and completed past updates. Start each task with a clear imperative verb, keep it self-contained (6-20 words), merge duplicate mentions across notes and transcript, and never add a bold topic lead-in on action items. Format strictly as `- [ ] Owner — Task (due timing) [M:SS]`, omitting `Owner — ` when unknown (never guess behind generic `Speaker N`) and omitting `(due ...)` when no deadline was stated. If no concrete action items were agreed, write `*No action items.*`.\n\
             - When shared screen context is included, synthesize visual details alongside spoken discussion.\n\
             - Do not invent facts, owners, dates, or timestamps absent from the transcript, shared screens, or user notes.",
            template.name, style_hint, sections_spec, heading_rule
        );
        let mut user = format!("Meeting title: {title}\n");
        if !user_notes.trim().is_empty() {
            user.push_str(&format!("\nUser notes:\n{}\n", user_notes.trim()));
        }
        user.push_str(&format!("\nTranscript & Shared Screens:\n{transcript_buf}"));

        if let Some((ai_md, engine)) = AIEngineService::complete(
            &system,
            &user,
            AITaskKind::MeetingEnhancement,
            &ai_cfg,
            1800,
        )
        .await
        {
            let trimmed = ai_md.trim();
            if !trimmed.is_empty() {
                if let Some(summary_line) = trimmed
                    .lines()
                    .map(str::trim)
                    .find(|l| !l.is_empty() && !l.starts_with('#') && !l.starts_with("- ["))
                {
                    let clean_summary = summary_line.trim_start_matches("- ").trim();
                    if !clean_summary.is_empty() {
                        synth.summary = clean_summary.chars().take(280).collect();
                    }
                }
                synth.enhanced_notes = trimmed.to_string();
                synth.engine_name = Some(engine);
                let parsed_actions = crate::meetings::action_items::extract_markdown_action_items_for_template(
                    trimmed,
                    Some(template),
                    lines,
                );
                let template_has_action_section = template
                    .sections
                    .iter()
                    .any(|sec| sec.kind == crate::meetings::templates::SectionKind::ActionItems);
                if !parsed_actions.is_empty() || template_has_action_section {
                    synth.action_items = parsed_actions;
                }
            }
        }
        synth
    }

    pub fn synthesize_meeting_notes_sync_with_screens(
        &self,
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
        screen_scenes: &[crate::meetings::screen_context::MeetingScreenScene],
    ) -> SynthesizedNotes {
        tokio::task::block_in_place(|| {
            self.tokio_rt.block_on(self.synthesize_meeting_notes_async_with_screens(
                title,
                lines,
                user_notes,
                template,
                style,
                screen_scenes,
            ))
        })
    }

    pub fn synthesize_meeting_notes_sync(
        &self,
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
    ) -> SynthesizedNotes {
        self.synthesize_meeting_notes_sync_with_screens(
            title,
            lines,
            user_notes,
            template,
            style,
            &[],
        )
    }

    fn stop_meeting_screen_worker(&self) {
        if let Ok(mut guard) = self.meeting_screen_stop.lock() {
            if let Some((_, flag, notify)) = guard.take() {
                flag.store(true, Ordering::SeqCst);
                notify.notify_waiters();
            }
        }
    }

    fn screen_worker_gate(
        &self,
        session_id: &str,
        stop_flag: &AtomicBool,
    ) -> ScreenWorkerGate {
        if stop_flag.load(Ordering::SeqCst) {
            return ScreenWorkerGate::Stop;
        }
        let s = self.settings.snapshot();
        if !s.meeting_screen_context_enabled {
            return ScreenWorkerGate::Stop;
        }
        let Ok(mut m) = self.meeting.lock() else {
            return ScreenWorkerGate::Stop;
        };
        if !m.is_recording() || m.session_id.as_deref() != Some(session_id) {
            return ScreenWorkerGate::Stop;
        }
        m.screen_context_enabled = true;
        if m.paused || m.screen_capture_paused {
            return ScreenWorkerGate::Paused;
        }
        ScreenWorkerGate::Active(s)
    }

    pub fn sync_meeting_screen_worker(self: &Arc<Self>) {
        let mut share_cleared = false;
        let mut spawn_slot: Option<(String, Arc<AtomicBool>, Arc<tokio::sync::Notify>)> = None;

        // Perform the settings read, session check, stale-worker cancellation, and
        // slot replacement under a single `meeting_screen_stop` lock so concurrent
        // callers cannot read a stale enabled flag, claim two slots, or re-arm a
        // stopped session.
        if let Ok(mut guard) = self.meeting_screen_stop.lock() {
            let enabled = self.settings.snapshot().meeting_screen_context_enabled;
            let active_session = if let Ok(mut m) = self.meeting.lock() {
                if m.is_recording() {
                    m.screen_context_enabled = enabled;
                    if enabled {
                        m.session_id.clone()
                    } else {
                        if m.screen_share_active || m.screen_share_presenter.is_some() {
                            m.screen_share_active = false;
                            m.screen_share_presenter = None;
                            share_cleared = true;
                        }
                        None
                    }
                } else {
                    None
                }
            } else {
                None
            };

            if let Some(session_id) = active_session {
                let already_running = guard.as_ref().is_some_and(|(sid, flag, _)| {
                    sid == &session_id && !flag.load(Ordering::SeqCst)
                });
                if !already_running {
                    if let Some((_, old_flag, old_notify)) = guard.take() {
                        old_flag.store(true, Ordering::SeqCst);
                        old_notify.notify_waiters();
                    }
                    let stop_flag = Arc::new(AtomicBool::new(false));
                    let stop_notify = Arc::new(tokio::sync::Notify::new());
                    *guard = Some((
                        session_id.clone(),
                        Arc::clone(&stop_flag),
                        Arc::clone(&stop_notify),
                    ));
                    spawn_slot = Some((session_id, stop_flag, stop_notify));
                }
            } else if let Some((_, old_flag, old_notify)) = guard.take() {
                old_flag.store(true, Ordering::SeqCst);
                old_notify.notify_waiters();
            }
        }

        if share_cleared {
            self.push("meeting.changed", Value::Null);
        }
        if let Some((session_id, stop_flag, stop_notify)) = spawn_slot {
            self.spawn_meeting_screen_worker(session_id, stop_flag, stop_notify);
        }
    }

    fn spawn_meeting_screen_worker(
        self: &Arc<Self>,
        session_id: String,
        stop_flag: Arc<AtomicBool>,
        stop_notify: Arc<tokio::sync::Notify>,
    ) {
        let state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            use crate::meetings::screen_context::{
                capture_window_rgba, detect_active_screen_share, ScreenCaptureSource,
                ScreenSceneTracker, TrackerStepOutcome,
            };

            let mut tracker = ScreenSceneTracker::default();
            loop {
                if stop_flag.load(Ordering::SeqCst) {
                    break;
                }
                tokio::select! {
                    _ = tokio::time::sleep(std::time::Duration::from_millis(1200)) => {}
                    _ = stop_notify.notified() => {
                        break;
                    }
                }
                match state.screen_worker_gate(&session_id, &stop_flag) {
                    ScreenWorkerGate::Active(_) => {}
                    ScreenWorkerGate::Paused => continue,
                    ScreenWorkerGate::Stop => break,
                }
                let (app_name, hint) = {
                    let Ok(m) = state.meeting.lock() else {
                        break;
                    };
                    if !m.is_recording() || m.session_id.as_deref() != Some(&session_id) {
                        break;
                    }
                    if m.paused || m.screen_capture_paused {
                        continue;
                    }
                    (m.app_name.clone(), m.tracked_process_hint.clone())
                };

                let detected = tokio::task::spawn_blocking(move || {
                    detect_active_screen_share(app_name.as_deref(), hint.as_deref())
                })
                .await
                .ok()
                .flatten();

                // Recheck cancellation/settings/session after `detect_active_screen_share`.
                let s = match state.screen_worker_gate(&session_id, &stop_flag) {
                    ScreenWorkerGate::Active(s) => s,
                    ScreenWorkerGate::Paused => continue,
                    ScreenWorkerGate::Stop => break,
                };

                let Some((hwnd_raw, window_title, cue)) = detected else {
                    let mut changed = false;
                    if let Ok(mut m) = state.meeting.lock() {
                        if !stop_flag.load(Ordering::SeqCst)
                            && state.settings.snapshot().meeting_screen_context_enabled
                            && m.is_recording()
                            && m.session_id.as_deref() == Some(&session_id)
                            && (m.screen_share_active || m.screen_share_presenter.is_some())
                        {
                            m.screen_share_active = false;
                            m.screen_share_presenter = None;
                            changed = true;
                        }
                    }
                    if changed {
                        state.push("meeting.changed", Value::Null);
                    }
                    continue;
                };

                {
                    let mut changed = false;
                    let mut still_active = false;
                    if let Ok(mut m) = state.meeting.lock() {
                        still_active = !stop_flag.load(Ordering::SeqCst)
                            && state.settings.snapshot().meeting_screen_context_enabled
                            && m.is_recording()
                            && m.session_id.as_deref() == Some(&session_id)
                            && !m.paused
                            && !m.screen_capture_paused;
                        if still_active
                            && (m.screen_share_active != cue.is_sharing
                                || m.screen_share_presenter != cue.presenter)
                        {
                            m.screen_share_active = cue.is_sharing;
                            m.screen_share_presenter = cue.presenter.clone();
                            changed = true;
                        }
                    }
                    if !still_active {
                        continue;
                    }
                    if changed {
                        state.push("meeting.changed", Value::Null);
                    }
                }

                if !mode_allows_screen_capture(&s.meeting_screen_context_mode, &cue) {
                    continue;
                }

                let capture_source = if cue.is_sharing {
                    if cue.is_local_share {
                        ScreenCaptureSource::LocalShare
                    } else {
                        ScreenCaptureSource::RemoteShare
                    }
                } else {
                    ScreenCaptureSource::WindowCapture
                };

                let Some(frame) = tokio::task::spawn_blocking(move || capture_window_rgba(hwnd_raw))
                    .await
                    .ok()
                    .flatten()
                else {
                    continue;
                };

                // Recheck cancellation/settings/session after window capture before
                // running OCR/visual analysis.
                let s = match state.screen_worker_gate(&session_id, &stop_flag) {
                    ScreenWorkerGate::Active(s) => s,
                    ScreenWorkerGate::Paused => continue,
                    ScreenWorkerGate::Stop => break,
                };
                if !mode_allows_screen_capture(&s.meeting_screen_context_mode, &cue) {
                    continue;
                }
                let Some(offset_secs) = state.meeting.lock().ok().and_then(|m| {
                    if m.is_recording()
                        && m.session_id.as_deref() == Some(&session_id)
                        && !m.paused
                        && !m.screen_capture_paused
                    {
                        Some(m.active_seconds())
                    } else {
                        None
                    }
                }) else {
                    continue;
                };

                let cue_for_check = cue.clone();
                match tracker.observe_frame(
                    frame,
                    offset_secs,
                    cue,
                    capture_source,
                    window_title,
                    false,
                ) {
                    TrackerStepOutcome::UnchangedExtended => {
                        if let Some(active) = tracker.scenes.last() {
                            let fresh_s = state.settings.snapshot();
                            if let Ok(mut m) = state.meeting.lock() {
                                if !stop_flag.load(Ordering::SeqCst)
                                    && fresh_s.meeting_screen_context_enabled
                                    && mode_allows_screen_capture(
                                        &fresh_s.meeting_screen_context_mode,
                                        &cue_for_check,
                                    )
                                    && m.is_recording()
                                    && m.session_id.as_deref() == Some(&session_id)
                                    && !m.paused
                                    && !m.screen_capture_paused
                                {
                                    if let Some(last) =
                                        m.screen_scenes.iter_mut().find(|s| s.id == active.id)
                                    {
                                        last.ended_at_seconds = active.ended_at_seconds;
                                        last.dwell_seconds = active.dwell_seconds;
                                    }
                                }
                            }
                        }
                    }
                    TrackerStepOutcome::PendingStabilize => {}
                    TrackerStepOutcome::ReadyToAnalyze(candidate) => {
                        let guard = ScreenCaptureGuard::Auto {
                            session_id: &session_id,
                            stop_flag: &stop_flag,
                        };
                        let Some(prepared) =
                            state.prepare_screen_candidate(&candidate, guard, false).await
                        else {
                            match state.screen_worker_gate(&session_id, &stop_flag) {
                                ScreenWorkerGate::Stop => break,
                                _ => continue,
                            }
                        };
                        if state.commit_and_publish_auto_screen_scene(
                            &mut tracker,
                            &session_id,
                            &stop_flag,
                            &candidate,
                            prepared,
                        ) {
                            state.push("meeting.changed", Value::Null);
                        } else {
                            match state.screen_worker_gate(&session_id, &stop_flag) {
                                ScreenWorkerGate::Stop => break,
                                _ => continue,
                            }
                        }
                    }
                }
            }
        });
    }

    pub async fn capture_meeting_screen_now(
        self: Arc<Self>,
        label: Option<String>,
    ) -> Result<Value> {
        use crate::meetings::screen_context::{
            capture_window_rgba, detect_active_screen_share_manual, ScreenCaptureSource,
            ScreenSceneTracker, TrackerStepOutcome, MAX_SCENES_PER_MEETING,
        };

        let (session_id, offset_secs, app_name, hint) = {
            let m = self.meeting.lock().expect("meeting lock poisoned");
            if !m.is_recording() {
                return Ok(json!({
                    "ok": false,
                    "scene": Value::Null,
                    "error": "Start recording a meeting first to capture its screen."
                }));
            }
            let Some(id) = m.session_id.clone() else {
                return Ok(json!({
                    "ok": false,
                    "scene": Value::Null,
                    "error": "No active meeting session."
                }));
            };
            (id, m.active_seconds(), m.app_name.clone(), m.tracked_process_hint.clone())
        };

        let detected = tokio::task::spawn_blocking(move || {
            detect_active_screen_share_manual(app_name.as_deref(), hint.as_deref())
        })
        .await
        .ok()
        .flatten();

        let Some((hwnd_raw, window_title, cue)) = detected else {
            return Ok(json!({
                "ok": false,
                "scene": Value::Null,
                "error": "No active meeting window detected on screen."
            }));
        };

        let Some(frame) = tokio::task::spawn_blocking(move || capture_window_rgba(hwnd_raw))
            .await
            .ok()
            .flatten()
        else {
            return Ok(json!({
                "ok": false,
                "scene": Value::Null,
                "error": "Unable to capture pixels from the meeting window."
            }));
        };

        let mut tracker = ScreenSceneTracker::default();
        let TrackerStepOutcome::ReadyToAnalyze(candidate) = tracker.observe_frame(
            frame,
            offset_secs,
            cue,
            ScreenCaptureSource::Manual,
            window_title,
            true,
        ) else {
            return Ok(json!({
                "ok": false,
                "scene": Value::Null,
                "error": "Capture did not yield a visual frame."
            }));
        };

        let Some(mut prepared) = self
            .prepare_screen_candidate(
                &candidate,
                ScreenCaptureGuard::Manual {
                    session_id: &session_id,
                },
                true,
            )
            .await
        else {
            return Ok(json!({
                "ok": false,
                "scene": Value::Null,
                "error": "Meeting recording stopped before screen capture finished."
            }));
        };
        if let Some(custom) = label.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
            prepared.analysis.title = custom.to_string();
        }

        let (mut scene, _) = tracker.commit_analyzed(
            candidate.captured_at_seconds,
            &candidate.cue,
            ScreenCaptureSource::Manual,
            prepared.analysis,
            1.0,
            prepared.thumb_bytes.is_some(),
        );
        scene.visual_summary = prepared.visual_summary;

        let published_scene = {
            let Ok(mut m) = self.meeting.lock() else {
                return Ok(json!({
                    "ok": false,
                    "scene": Value::Null,
                    "error": "Meeting state unavailable."
                }));
            };
            if !m.is_recording() || m.session_id.as_deref() != Some(&session_id) {
                None
            } else {
                let fresh_s = self.settings.snapshot();
                let allow_thumb = fresh_s.meeting_screen_context_save_thumbnails && !fresh_s.hipaa_mode;
                scene.has_thumbnail = if allow_thumb {
                    prepared
                        .thumb_bytes
                        .as_deref()
                        .is_some_and(|bytes| self.save_screen_thumbnail(&session_id, &scene.id, bytes))
                } else {
                    false
                };
                if m.screen_scenes.len() < MAX_SCENES_PER_MEETING {
                    m.screen_scenes.push(scene.clone());
                }
                if candidate.cue.is_sharing {
                    m.screen_share_active = true;
                    m.screen_share_presenter = candidate.cue.presenter.clone();
                }
                Some(scene)
            }
        };

        let Some(scene) = published_scene else {
            return Ok(json!({
                "ok": false,
                "scene": Value::Null,
                "error": "Meeting recording stopped before screen capture finished."
            }));
        };

        self.push("meeting.changed", Value::Null);
        Ok(json!({ "ok": true, "scene": scene }))
    }

    fn screen_capture_settings_if_active(
        &self,
        guard: ScreenCaptureGuard<'_>,
        cue: &crate::meetings::screen_context::ScreenShareCue,
    ) -> Option<crate::settings::PersistedSettings> {
        match guard {
            ScreenCaptureGuard::Auto {
                session_id,
                stop_flag,
            } => match self.screen_worker_gate(session_id, stop_flag) {
                ScreenWorkerGate::Active(s)
                    if mode_allows_screen_capture(&s.meeting_screen_context_mode, cue) =>
                {
                    Some(s)
                }
                _ => None,
            },
            ScreenCaptureGuard::Manual { session_id } => {
                let Ok(m) = self.meeting.lock() else {
                    return None;
                };
                if !m.is_recording() || m.session_id.as_deref() != Some(session_id) {
                    return None;
                }
                Some(self.settings.snapshot())
            }
        }
    }

    fn evaluate_screen_visual_ai_gate(
        &self,
        guard: ScreenCaptureGuard<'_>,
        analysis: &crate::meetings::screen_context::ScreenFrameAnalysis,
        cue: &crate::meetings::screen_context::ScreenShareCue,
        force_visual_when_enabled: bool,
    ) -> Option<Option<AIEngineConfig>> {
        use crate::meetings::screen_context::{should_request_visual_ai, ScreenContextVisualAIMode};

        let fresh_s = self.screen_capture_settings_if_active(guard, cue)?;
        let visual_mode = ScreenContextVisualAIMode::from_wire(&fresh_s.meeting_screen_context_visual_ai);
        let ai_cfg = self.ai_config_from_settings(&fresh_s);
        let want_vision = ai_cfg.mode != AIProcessingMode::Offline
            && !ai_cfg.hipaa_mode
            && if force_visual_when_enabled {
                visual_mode != ScreenContextVisualAIMode::Off
            } else {
                should_request_visual_ai(analysis, visual_mode)
            };
        Some(want_vision.then_some(ai_cfg))
    }

    fn commit_and_publish_auto_screen_scene(
        &self,
        tracker: &mut crate::meetings::screen_context::ScreenSceneTracker,
        session_id: &str,
        stop_flag: &AtomicBool,
        candidate: &crate::meetings::screen_context::PendingSceneCandidate,
        mut prepared: PreparedScreenCandidate,
    ) -> bool {
        let mut staged = tracker.clone();
        let (mut scene, _is_new) = staged.commit_analyzed(
            candidate.captured_at_seconds,
            &candidate.cue,
            candidate.capture_source,
            prepared.analysis,
            candidate.change_score,
            prepared.thumb_bytes.is_some(),
        );
        if prepared.visual_summary.is_some() {
            scene.visual_summary = prepared.visual_summary.take();
            if let Some(last) = staged.scenes.iter_mut().find(|s| s.id == scene.id) {
                last.visual_summary = scene.visual_summary.clone();
                last.kind = scene.kind;
                last.key_points = scene.key_points.clone();
            }
        }
        let scene_id = scene.id.clone();
        let Some(final_has_thumb) = self.publish_auto_screen_scene(
            session_id,
            stop_flag,
            &candidate.cue,
            scene,
            prepared.thumb_bytes.as_deref(),
        ) else {
            return false;
        };
        if let Some(last) = staged.scenes.iter_mut().find(|s| s.id == scene_id) {
            last.has_thumbnail = final_has_thumb;
        }
        *tracker = staged;
        true
    }

    fn publish_auto_screen_scene(
        &self,
        session_id: &str,
        stop_flag: &AtomicBool,
        cue: &crate::meetings::screen_context::ScreenShareCue,
        mut scene: crate::meetings::screen_context::MeetingScreenScene,
        thumb_bytes: Option<&[u8]>,
    ) -> Option<bool> {
        use crate::meetings::screen_context::MAX_SCENES_PER_MEETING;

        if stop_flag.load(Ordering::SeqCst) {
            return None;
        }
        let Ok(mut m) = self.meeting.lock() else {
            return None;
        };
        if stop_flag.load(Ordering::SeqCst) {
            return None;
        }
        let fresh_s = self.settings.snapshot();
        if !fresh_s.meeting_screen_context_enabled
            || !mode_allows_screen_capture(&fresh_s.meeting_screen_context_mode, cue)
            || !m.is_recording()
            || m.session_id.as_deref() != Some(session_id)
            || m.paused
            || m.screen_capture_paused
        {
            return None;
        }

        let existing_idx = m.screen_scenes.iter().position(|sc| sc.id == scene.id);
        if existing_idx.is_none() && m.screen_scenes.len() >= MAX_SCENES_PER_MEETING {
            return None;
        }

        let allow_thumb = fresh_s.meeting_screen_context_save_thumbnails && !fresh_s.hipaa_mode;
        scene.has_thumbnail = if allow_thumb {
            thumb_bytes.is_some_and(|bytes| self.save_screen_thumbnail(session_id, &scene.id, bytes))
        } else {
            false
        };
        let final_has_thumb = scene.has_thumbnail;

        if let Some(idx) = existing_idx {
            m.screen_scenes[idx] = scene;
        } else {
            m.screen_scenes.push(scene);
        }
        Some(final_has_thumb)
    }

    async fn prepare_screen_candidate(
        &self,
        candidate: &crate::meetings::screen_context::PendingSceneCandidate,
        guard: ScreenCaptureGuard<'_>,
        force_visual_when_enabled: bool,
    ) -> Option<PreparedScreenCandidate> {
        use crate::meetings::screen_context::{
            analyze_screen_lines, encode_frame_png_base64, parse_vision_ai_response,
            recognize_text_winrt, resize_and_encode_png,
        };

        let ocr_frame = candidate.frame.clone();
        let ocr_lines = tokio::task::spawn_blocking(move || recognize_text_winrt(&ocr_frame))
            .await
            .unwrap_or_default();
        let mut analysis = analyze_screen_lines(
            &ocr_lines,
            &candidate.window_title,
            candidate.fingerprint.visual_complexity,
        );

        let initial_vision = self.evaluate_screen_visual_ai_gate(
            guard,
            &analysis,
            &candidate.cue,
            force_visual_when_enabled,
        )?;

        let mut visual_summary: Option<String> = None;
        if initial_vision.is_some() {
            if let Some(b64) = encode_frame_png_base64(&candidate.frame, 1024) {
                let (sys, prompt) = vision_prompt_for_scene(
                    &candidate.window_title,
                    candidate.cue.presenter.as_deref(),
                    analysis.kind,
                    &analysis.ocr_text,
                );
                if let Some((raw_vis, _engine)) = AIEngineService::complete_with_image_guarded(
                    &sys,
                    &prompt,
                    &b64,
                    "image/png",
                    450,
                    || {
                        self.evaluate_screen_visual_ai_gate(
                            guard,
                            &analysis,
                            &candidate.cue,
                            force_visual_when_enabled,
                        )
                        .flatten()
                    },
                )
                .await
                {
                    if let Some((vis_sum, vis_kind, vis_points)) = parse_vision_ai_response(&raw_vis)
                    {
                        if !vis_sum.is_empty() {
                            visual_summary = Some(vis_sum);
                        }
                        if let Some(k) = vis_kind {
                            analysis.kind = k;
                        }
                        for p in vis_points.into_iter().take(4) {
                            if !analysis.key_points.iter().any(|existing| existing == &p) {
                                analysis.key_points.push(p);
                            }
                        }
                    }
                }
            }
        }

        let post_s = self.screen_capture_settings_if_active(guard, &candidate.cue)?;
        let save_thumb = post_s.meeting_screen_context_save_thumbnails && !post_s.hipaa_mode;
        let thumb_bytes = if save_thumb {
            resize_and_encode_png(&candidate.frame, 1280)
        } else {
            None
        };

        Some(PreparedScreenCandidate {
            analysis,
            visual_summary,
            thumb_bytes,
        })
    }

    fn save_screen_thumbnail(&self, session_id: &str, scene_id: &str, bytes: &[u8]) -> bool {
        let Ok(path) = self.paths.meeting_screen_scene_file(session_id, scene_id) else {
            return false;
        };
        if let Some(parent) = path.parent() {
            if std::fs::create_dir_all(parent).is_err() {
                return false;
            }
        }
        std::fs::write(&path, bytes).is_ok()
    }

    /// Starts global WH_KEYBOARD_LL hotkey listener, meeting detector, and optional ambient sampler.
    pub fn start_background_monitors(self: &Arc<Self>) {
        let cfg = self.capture_trigger_config();
        match HotkeyListenerHandle::start(cfg) {
            Ok((handle, mut rx)) => {
                if let Ok(mut g) = self.hotkey_handle.lock() {
                    *g = Some(handle);
                }
                let state = Arc::clone(self);
                self.tokio_rt.spawn(async move {
                    while let Some(act) = rx.recv().await {
                        let s = Arc::clone(&state);
                        match act {
                            CaptureTriggerAction::StartDictation => {
                                tokio::task::spawn_blocking(move || {
                                    if let Err(err) = s.clone().start_dictation("dictation") {
                                        warn!(error = %err, "Failed starting dictation");
                                        s.show_dictation_error(err.to_string());
                                    }
                                });
                            }
                            CaptureTriggerAction::StartMemo => {
                                tokio::task::spawn_blocking(move || {
                                    if let Err(err) = s.clone().start_dictation("memo") {
                                        warn!(error = %err, "Failed starting voice memo");
                                        s.show_dictation_error(err.to_string());
                                    }
                                });
                            }
                            CaptureTriggerAction::StartOrToggleCommand => {
                                tokio::task::spawn_blocking(move || {
                                    if let Err(err) = s.clone().start_dictation("command") {
                                        warn!(error = %err, "Failed starting voice command");
                                        s.show_dictation_error(err.to_string());
                                    }
                                });
                            }
                            CaptureTriggerAction::StopDictation
                            | CaptureTriggerAction::StopMemo
                            | CaptureTriggerAction::EndCommand => {
                                tokio::task::spawn_blocking(move || {
                                    if let Err(err) = s.stop_dictation() {
                                        warn!(error = %err, "Failed stopping dictation");
                                    }
                                });
                            }
                            CaptureTriggerAction::LockHandsFree => {
                                info!("Hands-free dictation locked");
                                tokio::task::spawn_blocking(move || {
                                    let is_idle = s
                                        .dictation
                                        .lock()
                                        .map(|d| !d.is_recording && d.phase == "idle")
                                        .unwrap_or(false);
                                    if is_idle {
                                        if let Err(err) = s.clone().start_dictation("dictation") {
                                            warn!(error = %err, "Failed starting locked dictation");
                                            s.show_dictation_error(err.to_string());
                                            return;
                                        }
                                    }
                                    s.lock_dictation_hands_free();
                                });
                            }
                            CaptureTriggerAction::CloseIndicatorMenu => {
                                s.emit_host(HostEvent::CloseIndicatorMenu);
                            }
                            CaptureTriggerAction::CancelDictation => {
                                tokio::task::spawn_blocking(move || {
                                    s.cancel_dictation();
                                });
                            }
                        }
                    }
                });
            }
            Err(err) => {
                warn!(error = %err, "Could not start Windows global hotkey hook");
            }
        }

        // Background meeting app detector + join prompt + auto-start / auto-stop loop.
        let meet_state = Arc::clone(self);
        self.tokio_rt.spawn(async move {
            let win_event_wakeup = WinEventWakeup::start();
            let win_event_notify = win_event_wakeup.notify_handle();
            let network_drop_monitor =
                WindowsNetworkDropMonitor::start(Some(Arc::clone(&win_event_notify)));
            let mut last_prompted_key: Option<String> = None;
            let mut last_auto_started_key: Option<String> = None;
            let mut auto_stopped_rejoin_key: Option<String> = None;
            let mut active_call_key: Option<String> = None;
            let mut active_event_id: Option<String> = None;
            let mut completed_calendar_event_ids: HashSet<String> = HashSet::new();
            let mut pending_handoff: Option<(String, Option<String>)> = None;
            let mut mic_veto_first_seen: Option<(String, Instant)> = None;
            let mut next_poll_interval: Duration = MEETING_POLL_IDLE;
            let mut pending_auto_stop_source: Option<WindowsAutoStopSource> = None;
            let mut pending_auto_stop_started_at: Option<(Instant, chrono::DateTime<Utc>)> = None;
            let mut applied_glitch_hold_for_pending = false;
            let mut last_endpoint_fingerprint: Option<crate::audio::cues::AudioEndpointFingerprint> =
                None;
            let mut last_endpoint_change_at: Option<Instant> = None;
            let mut notified_cal_ids: std::collections::HashSet<String> =
                std::collections::HashSet::new();
            loop {
                let _keep_wakeup_alive = &win_event_wakeup;
                let _keep_network_alive = &network_drop_monitor;
                tokio::select! {
                    _ = tokio::time::sleep(next_poll_interval) => {}
                    _ = win_event_notify.notified() => {}
                }
                let s = meet_state.settings.snapshot();
                let todays_events = if s.meeting_use_calendar_hints
                    && (s.meeting_recording_enabled || s.meeting_join_prompt_enabled)
                {
                    meet_state.calendar.todays_events()
                } else {
                    Vec::new()
                };
                if s.meeting_use_calendar_hints && s.meeting_join_prompt_enabled {
                    let now_utc = Utc::now();
                    for ev in &todays_events {
                        if notified_cal_ids.contains(&ev.id) {
                            continue;
                        }
                        if let Ok(start_dt) = chrono::DateTime::parse_from_rfc3339(&ev.start) {
                            let secs = (start_dt.with_timezone(&Utc) - now_utc).num_seconds();
                            if (0..=120).contains(&secs) {
                                notified_cal_ids.insert(ev.id.clone());
                                send_windows_toast(
                                    &ev.title,
                                    "Starts soon. Open Resonant to join and record it.",
                                    None,
                                );
                            }
                        }
                    }
                }
                if !s.meeting_recording_enabled {
                    last_prompted_key = None;
                    last_auto_started_key = None;
                    auto_stopped_rejoin_key = None;
                    active_call_key = None;
                    active_event_id = None;
                    pending_handoff = None;
                    mic_veto_first_seen = None;
                    next_poll_interval = MEETING_POLL_IDLE;
                    continue;
                }

                let (
                    mut is_active,
                    is_recording,
                    is_processing,
                    mut has_app_name,
                    mut tracked_hint,
                    mut tracked_app_name,
                    mut observed_app_audio,
                    room_mode,
                    paused,
                    suppress_auto_stop,
                    mut auto_stop_at,
                    elapsed_secs,
                    mut recorded_event_id,
                ) = meet_state
                    .meeting
                    .lock()
                    .map(|m| {
                        (
                            m.is_active_or_starting() || m.phase == Some(MeetingPhase::Error),
                            m.is_recording(),
                            matches!(m.phase, Some(MeetingPhase::Processing)),
                            m.app_name.is_some(),
                            m.tracked_process_hint.clone().or_else(|| m.app_name.clone()),
                            m.app_name.clone(),
                            m.observed_tracked_app_audio,
                            !m.system_audio_enabled,
                            m.paused,
                            m.suppress_auto_stop,
                            m.auto_stop_at,
                            m.active_seconds(),
                            m.event_id.clone(),
                        )
                    })
                    .unwrap_or((
                        false, false, false, false, None, None, false, false, false, false, None,
                        0.0, None,
                    ));

                let should_detect_window =
                    is_recording || s.meeting_auto_start_enabled || s.meeting_join_prompt_enabled;
                let detected = if should_detect_window {
                    tokio::task::spawn_blocking(detect_running_meeting)
                        .await
                        .ok()
                        .flatten()
                } else {
                    None
                };

                if is_recording {
                    auto_stopped_rejoin_key = None;
                    mic_veto_first_seen = None;
                }
                let mut waiting_for_mic_settle = false;
                let mut awaiting_auto_start_mic = false;
                let mut just_triggered_auto_stop = false;

                if !is_recording {
                    if let Some(prev_id) = active_event_id.take() {
                        completed_calendar_event_ids.insert(prev_id);
                    }
                    active_call_key = None;
                } else if active_event_id.is_none() {
                    active_event_id = recorded_event_id.clone();
                }

                let detected_meta = detected.as_ref().map(|det| {
                    let matched_ev = if s.meeting_use_calendar_hints {
                        match_calendar_event(
                            det,
                            &todays_events,
                            Utc::now(),
                            &completed_calendar_event_ids,
                        )
                    } else {
                        None
                    };
                    let key = call_identity_key(det, matched_ev);
                    let ev_id = matched_ev.map(|ev| ev.id.clone());
                    (key, ev_id)
                });

                let mut app_detected_for_stop = false;

                if let (Some(det), Some((detected_key, matched_event_id))) =
                    (detected.as_ref(), detected_meta.as_ref())
                {
                    if is_recording {
                        // Lazy lifecycle attachment for manually started calls.
                        if !has_app_name || tracked_hint.is_none() || (recorded_event_id.is_none() && matched_event_id.is_some()) {
                            let mut changed = false;
                            if let Ok(mut m) = meet_state.meeting.lock() {
                                if m.app_name.is_none() {
                                    m.app_name = Some(det.app_name.clone());
                                    has_app_name = true;
                                    tracked_app_name = Some(det.app_name.clone());
                                    changed = true;
                                }
                                if m.tracked_process_hint.is_none() {
                                    m.tracked_process_hint = Some(det.process_hint.clone());
                                    tracked_hint = Some(det.process_hint.clone());
                                    changed = true;
                                }
                                if m.event_id.is_none() {
                                    if let Some(ev_id) = matched_event_id {
                                        m.event_id = Some(ev_id.clone());
                                        recorded_event_id = Some(ev_id.clone());
                                        changed = true;
                                    }
                                }
                            }
                            if changed {
                                meet_state.push("meeting.changed", Value::Null);
                            }
                        }
                        if active_call_key.is_none() {
                            active_call_key = Some(detected_key.clone());
                        }
                        if active_event_id.is_none() {
                            active_event_id = matched_event_id.clone().or(recorded_event_id.clone());
                        }
                        let same_call = active_call_key.as_deref() == Some(detected_key.as_str());
                        if !same_call {
                            let incoming_hint = det.process_hint.clone();
                            let prev_hint = tracked_hint.clone();
                            let (incoming_mic_active, active_mic_active) =
                                tokio::task::spawn_blocking(move || {
                                    inspect_two_apps_mic_activity(
                                        &incoming_hint,
                                        prev_hint.as_deref(),
                                    )
                                })
                                .await
                                .unwrap_or_default();
                            if should_handoff_windows_call(
                                s.meeting_auto_stop_enabled,
                                s.meeting_auto_start_enabled,
                                room_mode,
                                paused,
                                suppress_auto_stop,
                                active_call_key.as_deref().unwrap_or(""),
                                tracked_app_name.as_deref(),
                                active_mic_active,
                                pending_auto_stop_source.is_some(),
                                det,
                                detected_key,
                                incoming_mic_active,
                            ) {
                                if let Some(prev_id) = active_event_id.take() {
                                    completed_calendar_event_ids.insert(prev_id);
                                }
                                active_call_key = None;
                                auto_stopped_rejoin_key = None;
                                mic_veto_first_seen = None;
                                pending_handoff =
                                    Some((detected_key.clone(), matched_event_id.clone()));
                                pending_auto_stop_source = None;
                                pending_auto_stop_started_at = None;
                                applied_glitch_hold_for_pending = false;
                                if let Ok(mut m) = meet_state.meeting.lock() {
                                    m.auto_stop_at = None;
                                    m.auto_stop_reason = None;
                                    m.last_auto_stopped = Some((
                                        Instant::now(),
                                        "back_to_back_handoff".to_string(),
                                        tracked_app_name
                                            .clone()
                                            .unwrap_or_else(|| "unknown".to_string()),
                                    ));
                                }
                                let stop_props = build_props([
                                    (
                                        "app_name",
                                        json!(tracked_app_name.as_deref().unwrap_or("unknown")),
                                    ),
                                    ("reason", json!("back_to_back_handoff")),
                                    (
                                        "smart_auto_stop_enabled",
                                        json!(s.labs_smart_auto_stop_enabled),
                                    ),
                                ]);
                                meet_state
                                    .analytics
                                    .capture("meeting_auto_stopped", stop_props);
                                let st = Arc::clone(&meet_state);
                                tokio::task::spawn_blocking(move || {
                                    let _ = st.stop_meeting_with_reason(true);
                                });
                                next_poll_interval = MEETING_POLL_FAST;
                                continue;
                            }
                            let is_lobby =
                                crate::meetings::detector::is_likely_lobby_title(&det.window_title);
                            app_detected_for_stop =
                                is_lobby || active_mic_active == Some(true);
                        } else {
                            app_detected_for_stop = true;
                        }
                    } else if !is_active {
                        is_active = false;
                        let has_handoff = pending_handoff.is_some();
                        let is_dismissed = if has_handoff {
                            false
                        } else {
                            meet_state
                                .dismissed_meeting_keys
                                .lock()
                                .map(|g| g.contains(&det.app_name))
                                .unwrap_or(false)
                        };
                        if !is_dismissed {
                            let already_auto_started =
                                last_auto_started_key.as_deref() == Some(detected_key.as_str());
                            let allow_auto_rejoin =
                                auto_stopped_rejoin_key.as_deref() == Some(detected_key.as_str());
                            let already_prompted =
                                last_prompted_key.as_deref() == Some(detected_key.as_str());
                            let is_lobby =
                                crate::meetings::detector::is_likely_lobby_title(&det.window_title);
                            let should_probe_mic = s.meeting_auto_start_enabled
                                && !is_lobby
                                && (has_handoff || !already_auto_started || allow_auto_rejoin);
                            let mic_active = if should_probe_mic {
                                let hint = det.process_hint.clone();
                                tokio::task::spawn_blocking(move || {
                                    inspect_tracked_app_mic_activity(&hint)
                                })
                                .await
                                .ok()
                                .flatten()
                            } else {
                                None
                            };
                            let mic_veto_elapsed = if should_probe_mic && mic_active == Some(false)
                            {
                                let started = match &mic_veto_first_seen {
                                    Some((prev_key, inst)) if prev_key == detected_key => *inst,
                                    _ => {
                                        let now = Instant::now();
                                        mic_veto_first_seen = Some((detected_key.clone(), now));
                                        now
                                    }
                                };
                                started.elapsed()
                            } else {
                                mic_veto_first_seen = None;
                                Duration::ZERO
                            };

                            match decide_windows_meeting_entry(WindowsMeetingEntryInput {
                                window_title: &det.window_title,
                                auto_start_enabled: s.meeting_auto_start_enabled,
                                join_prompt_enabled: s.meeting_join_prompt_enabled,
                                is_dismissed: false,
                                has_handoff,
                                already_auto_started,
                                allow_auto_rejoin,
                                already_prompted,
                                mic_active,
                                mic_veto_elapsed,
                            }) {
                                WindowsMeetingEntryAction::AutoStart => {
                                    let event_id_to_start =
                                        matched_event_id.clone().or_else(|| {
                                            pending_handoff
                                                .as_ref()
                                                .filter(|(k, _)| k == detected_key)
                                                .and_then(|(_, ev)| ev.clone())
                                        });
                                    last_auto_started_key = Some(detected_key.clone());
                                    active_call_key = Some(detected_key.clone());
                                    active_event_id = event_id_to_start.clone();
                                    pending_handoff = None;
                                    auto_stopped_rejoin_key = None;
                                    last_prompted_key = None;
                                    mic_veto_first_seen = None;
                                    let st = Arc::clone(&meet_state);
                                    tokio::task::spawn_blocking(move || {
                                        if st
                                            .clone()
                                            .start_meeting(event_id_to_start.as_deref(), false, false)
                                            .is_ok()
                                        {
                                            if let Ok(mut m) = st.meeting.lock() {
                                                m.auto_started = true;
                                            }
                                        }
                                    });
                                }
                                WindowsMeetingEntryAction::WaitForMicSettle => {
                                    waiting_for_mic_settle = true;
                                }
                                WindowsMeetingEntryAction::ShowJoinPrompt => {
                                    last_prompted_key = Some(detected_key.clone());
                                    if s.meeting_auto_start_enabled && mic_active == Some(false) {
                                        awaiting_auto_start_mic = true;
                                    }
                                    if let Ok(mut c) = meet_state.companion.lock() {
                                        if matches!(c.mode, CompanionMode::Closed) {
                                            c.set_mode("detect");
                                        }
                                    }
                                    // Mirrors macOS `MeetingPromptNotifier` wording.
                                    let calendar_title = matched_event_id
                                        .as_deref()
                                        .and_then(|id| todays_events.iter().find(|ev| ev.id == id))
                                        .map(|ev| ev.title.trim().to_string())
                                        .filter(|t| !t.is_empty());
                                    let subject = match calendar_title {
                                        Some(t) => format!("\u{201C}{t}\u{201D}"),
                                        None => det.app_name.clone(),
                                    };
                                    send_windows_toast(
                                        "Record this meeting?",
                                        &format!(
                                            "{subject} looks active. Press Record in Resonant to capture notes and transcript."
                                        ),
                                        None,
                                    );
                                    meet_state.emit_host(HostEvent::SetCompanionMode(
                                        "detect".to_string(),
                                    ));
                                    meet_state.push_to(
                                        Surface::Companion,
                                        "companion.mode",
                                        json!({ "mode": "detect" }),
                                    );
                                    meet_state.push("meeting.changed", Value::Null);
                                }
                                WindowsMeetingEntryAction::None => {
                                    if s.meeting_auto_start_enabled
                                        && (has_handoff
                                            || !already_auto_started
                                            || allow_auto_rejoin)
                                        && (is_lobby || mic_active == Some(false))
                                    {
                                        awaiting_auto_start_mic = true;
                                    }
                                }
                            }
                        } else {
                            mic_veto_first_seen = None;
                        }
                    }
                }

                if is_recording {
                    meet_state.autosave_active_meeting_if_due(Duration::from_secs(15));
                    let (sys_silent_secs, mic_silent_secs, any_audio_silent_secs) = meet_state
                        .meeting_loopback
                        .lock()
                        .ok()
                        .and_then(|lb| {
                            lb.as_ref().map(|sess| {
                                (
                                    sess.seconds_since_system_audible(),
                                    sess.seconds_since_mic_audible(),
                                    sess.seconds_since_last_audible(),
                                )
                            })
                        })
                        .unwrap_or((0.0, 0.0, 0.0));
                    let (
                        effective_mic_active,
                        effective_output_active,
                        recent_audio_device_switch,
                        recent_network_drop,
                        closure,
                    ) = if s.meeting_auto_stop_enabled && !room_mode {
                        let hint_opt = tracked_hint.clone().filter(|_| has_app_name);
                        let net_poller = network_drop_monitor.poller();
                        let (app_audio, endpoint_fp) = tokio::task::spawn_blocking(move || {
                            let res =
                                inspect_tracked_app_audio_and_endpoints(hint_opt.as_deref(), true);
                            net_poller.observe_interface_and_fallback_poll(Instant::now());
                            res
                        })
                        .await
                        .unwrap_or_default();
                        let post_probe_inst = Instant::now();
                        if (app_audio.mic_active == Some(true)
                            || app_audio.output_active == Some(true))
                            && !observed_app_audio
                        {
                            observed_app_audio = true;
                            if let Ok(mut m) = meet_state.meeting.lock() {
                                m.observed_tracked_app_audio = true;
                            }
                        }
                        let (eff_mic, eff_out) = if observed_app_audio {
                            (app_audio.mic_active, app_audio.output_active)
                        } else {
                            (
                                app_audio.mic_active.filter(|&v| v),
                                app_audio.output_active.filter(|&v| v),
                            )
                        };
                        if let Some(fp) = endpoint_fp {
                            if let Some(ref prev) = last_endpoint_fingerprint {
                                if prev != &fp {
                                    last_endpoint_change_at = Some(post_probe_inst);
                                }
                            }
                            last_endpoint_fingerprint = Some(fp);
                        }
                        let recent_switch = last_endpoint_change_at
                            .is_some_and(|t| t.elapsed() <= Duration::from_secs(8));
                        let had_drop_at_pending_start = pending_auto_stop_started_at.is_some_and(
                            |(started_inst, _)| {
                                network_drop_monitor.had_recent_network_drop(
                                    NETWORK_DROP_HOLD_WINDOW,
                                    started_inst,
                                )
                            },
                        );
                        let recent_net = network_drop_monitor
                            .had_recent_network_drop(NETWORK_DROP_HOLD_WINDOW, post_probe_inst)
                            || had_drop_at_pending_start;
                        let recent_utterances: Vec<crate::meetings::MeetingUtterance> = meet_state
                            .meeting
                            .lock()
                            .map(|m| {
                                let len = m.utterances.len();
                                m.utterances[len.saturating_sub(24)..].to_vec()
                            })
                            .unwrap_or_default();
                        let cl = assess_transcript_closure(&recent_utterances, elapsed_secs);
                        (eff_mic, eff_out, recent_switch, recent_net, cl)
                    } else {
                        last_endpoint_fingerprint = None;
                        network_drop_monitor.clear_interface_baseline();
                        last_endpoint_change_at = None;
                        (
                            None,
                            None,
                            false,
                            false,
                            crate::meetings::TranscriptClosureAssessment::default(),
                        )
                    };

                    let mut pending_src = if auto_stop_at.is_some() {
                        if pending_auto_stop_started_at.is_none() {
                            pending_auto_stop_started_at = Some((Instant::now(), Utc::now()));
                        }
                        Some(pending_auto_stop_source.unwrap_or(WindowsAutoStopSource::WindowGone))
                    } else {
                        pending_auto_stop_source = None;
                        pending_auto_stop_started_at = None;
                        applied_glitch_hold_for_pending = false;
                        None
                    };
                    if let (Some(src), Some(existing_deadline), Some((_, started_utc))) =
                        (pending_src, auto_stop_at, pending_auto_stop_started_at)
                    {
                        if let Some((new_src, held_deadline)) = reconnecting_hold_upgrade(
                            src,
                            started_utc,
                            existing_deadline,
                            s.labs_smart_auto_stop_enabled,
                            closure.has_glitch_veto,
                            recent_network_drop,
                            applied_glitch_hold_for_pending,
                        ) {
                            pending_src = Some(new_src);
                            pending_auto_stop_source = Some(new_src);
                            auto_stop_at = Some(held_deadline);
                            applied_glitch_hold_for_pending = true;
                            if let Ok(mut m) = meet_state.meeting.lock() {
                                m.auto_stop_at = Some(held_deadline);
                                m.auto_stop_reason = Some(new_src.reason_str().to_string());
                            }
                            meet_state.push("meeting.changed", Value::Null);
                        }
                    }
                    let deadline_reached = auto_stop_at.is_some_and(|d| Utc::now() >= d);
                    let input = WindowsAutoStopInput {
                        auto_stop_enabled: s.meeting_auto_stop_enabled,
                        is_paused: paused,
                        suppress_auto_stop,
                        room_mode,
                        smart_auto_stop_enabled: s.labs_smart_auto_stop_enabled,
                        has_tracked_app: has_app_name,
                        app_detected: app_detected_for_stop,
                        tracked_app_mic_active: effective_mic_active,
                        tracked_app_output_active: effective_output_active,
                        pending_deadline_reached: deadline_reached,
                        pending_source: pending_src,
                        system_silent_secs: sys_silent_secs,
                        mic_silent_secs,
                        any_audio_silent_secs,
                        elapsed_secs,
                        recent_audio_device_switch,
                        recent_network_drop,
                        has_mutual_farewell: closure.has_mutual_farewell,
                        has_glitch_veto: closure.has_glitch_veto,
                    };
                    if !s.labs_smart_auto_stop_enabled && s.meeting_auto_stop_enabled {
                        if let Ok(mut sh) = meet_state.auto_stop_shadow.lock() {
                            sh.evaluate(input, tracked_app_name.as_deref());
                        }
                    }
                    let mut arm_pending = |src: WindowsAutoStopSource| {
                        let now_arm_inst = Instant::now();
                        let now_arm_utc = Utc::now();
                        let countdown = src.effective_countdown_secs(
                            input.smart_auto_stop_enabled,
                            input.has_glitch_veto,
                            input.recent_network_drop,
                        );
                        pending_auto_stop_source = Some(src);
                        pending_auto_stop_started_at = Some((now_arm_inst, now_arm_utc));
                        applied_glitch_hold_for_pending = input.smart_auto_stop_enabled
                            && (input.has_glitch_veto || input.recent_network_drop);
                        if let Ok(mut m) = meet_state.meeting.lock() {
                            m.auto_stop_at =
                                Some(now_arm_utc + chrono::Duration::seconds(countdown));
                            m.auto_stop_reason = Some(src.reason_str().to_string());
                        }
                        meet_state.push("meeting.changed", Value::Null);
                    };
                    match evaluate_windows_auto_stop_v2(input) {
                        WindowsAutoStopDecision::ClearPending => {
                            pending_auto_stop_source = None;
                            pending_auto_stop_started_at = None;
                            applied_glitch_hold_for_pending = false;
                            if let Ok(mut m) = meet_state.meeting.lock() {
                                m.auto_stop_at = None;
                                m.auto_stop_reason = None;
                            }
                            meet_state.push("meeting.changed", Value::Null);
                        }
                        WindowsAutoStopDecision::ArmWindowGone => {
                            arm_pending(WindowsAutoStopSource::WindowGone);
                        }
                        WindowsAutoStopDecision::ArmWindowGoneFarewell => {
                            arm_pending(WindowsAutoStopSource::WindowGoneFarewell);
                        }
                        WindowsAutoStopDecision::ArmTrackedAppAudioEnded => {
                            arm_pending(WindowsAutoStopSource::TrackedAppAudioEnded);
                        }
                        WindowsAutoStopDecision::ArmTrackedAppAudioEndedFarewell => {
                            arm_pending(WindowsAutoStopSource::TrackedAppAudioEndedFarewell);
                        }
                        WindowsAutoStopDecision::ArmExtendedSilence => {
                            arm_pending(WindowsAutoStopSource::ExtendedSilence);
                        }
                        WindowsAutoStopDecision::TriggerStop => {
                            let trigger_reason = pending_src
                                .map(|p| p.reason_str())
                                .unwrap_or("unknown");
                            pending_auto_stop_source = None;
                            pending_auto_stop_started_at = None;
                            applied_glitch_hold_for_pending = false;
                            if let Some(prev_id) = active_event_id.take() {
                                completed_calendar_event_ids.insert(prev_id);
                            }
                            let stopped_key = active_call_key.take();
                            // An extended-silence stop can fire while the call app still
                            // holds the mic in the same window; allowing a mic-driven rejoin
                            // there would restart a fresh empty meeting every 15 minutes.
                            auto_stopped_rejoin_key = stopped_key
                                .clone()
                                .filter(|_| pending_src != Some(WindowsAutoStopSource::ExtendedSilence));
                            if let Some(k) = stopped_key {
                                // Also covers manually started calls, which never set
                                // `last_auto_started_key`, so only the rejoin gate can restart.
                                last_auto_started_key = Some(k.clone());
                                last_prompted_key = Some(k);
                            }
                            just_triggered_auto_stop = true;
                            if let Ok(mut m) = meet_state.meeting.lock() {
                                m.auto_stop_at = None;
                                m.auto_stop_reason = None;
                                m.last_auto_stopped = Some((
                                    Instant::now(),
                                    trigger_reason.to_string(),
                                    tracked_app_name.clone().unwrap_or_else(|| "unknown".to_string()),
                                ));
                            }
                            let mut stop_props = build_props([
                                (
                                    "app_name",
                                    json!(tracked_app_name.as_deref().unwrap_or("unknown")),
                                ),
                                ("reason", json!(trigger_reason)),
                                (
                                    "smart_auto_stop_enabled",
                                    json!(s.labs_smart_auto_stop_enabled),
                                ),
                                ("system_audio_silent", json!(sys_silent_secs >= 15.0)),
                            ]);
                            if let Some(mic_active) = effective_mic_active {
                                stop_props
                                    .insert("tracked_app_mic_active".to_string(), json!(mic_active));
                            }
                            if let Some(output_active) = effective_output_active {
                                stop_props.insert(
                                    "tracked_app_output_active".to_string(),
                                    json!(output_active),
                                );
                            }
                            meet_state
                                .analytics
                                .capture("meeting_auto_stopped", stop_props);
                            let st = Arc::clone(&meet_state);
                            tokio::task::spawn_blocking(move || {
                                let _ = st.stop_meeting_with_reason(true);
                            });
                        }
                        WindowsAutoStopDecision::NoChange => {}
                    }
                } else {
                    pending_auto_stop_source = None;
                    pending_auto_stop_started_at = None;
                    applied_glitch_hold_for_pending = false;
                    last_endpoint_fingerprint = None;
                    network_drop_monitor.clear_interface_baseline();
                    last_endpoint_change_at = None;
                    if !is_active && detected.is_none() {
                        last_prompted_key = None;
                        last_auto_started_key = None;
                        auto_stopped_rejoin_key = None;
                        pending_handoff = None;
                        mic_veto_first_seen = None;
                        let had_dismissed = meet_state
                            .dismissed_meeting_keys
                            .lock()
                            .map(|mut d| {
                                let had = !d.is_empty();
                                d.clear();
                                had
                            })
                            .unwrap_or(false);
                        let was_detect = meet_state
                            .companion
                            .lock()
                            .map(|mut c| {
                                if c.mode == CompanionMode::Detect {
                                    c.set_mode("closed");
                                    true
                                } else {
                                    false
                                }
                            })
                            .unwrap_or(false);
                        if was_detect {
                            meet_state.emit_host(HostEvent::SetCompanionMode("closed".to_string()));
                        }
                        if had_dismissed || was_detect {
                            meet_state.push("meeting.changed", Value::Null);
                        }
                    }
                }
                let awaiting_processing_rejoin = (is_processing || just_triggered_auto_stop)
                    && (pending_handoff.is_some()
                        || (detected.is_some() && auto_stopped_rejoin_key.is_some()));
                next_poll_interval = windows_meeting_poll_interval(
                    pending_auto_stop_source.is_some(),
                    pending_handoff.is_some(),
                    awaiting_processing_rejoin,
                    waiting_for_mic_settle,
                    awaiting_auto_start_mic,
                );
            }
        });

        let amb_state = Arc::clone(self);
        let amb = AmbientCollectorHandle::start(60, move |sample| {
            let s = amb_state.settings.snapshot();
            if !s.ambient_context_enabled || s.hipaa_mode {
                return;
            }
            let lower_bundle = sample.bundle_id.to_ascii_lowercase();
            let lower_app = sample.app_name.to_ascii_lowercase();
            if s.ambient_excluded_bundle_ids.iter().any(|ex| {
                let le = ex.to_ascii_lowercase();
                lower_bundle.contains(&le) || lower_app.contains(&le)
            }) {
                return;
            }
            let _ = amb_state.store.insert_ambient_snapshot(&AmbientSnapshotRecord {
                id: Uuid::new_v4().to_string(),
                captured_at: sample.captured_at,
                app_name: sample.app_name,
                process_name: sample.bundle_id,
                window_title: if sample.window_title.is_empty() {
                    None
                } else {
                    Some(sample.window_title)
                },
                url: sample.url,
                text_snippet: sample.text_snippet,
                duration_seconds: 60.0,
            });
        });
        if let Ok(mut g) = self.ambient_handle.lock() {
            *g = Some(amb);
        }
    }

    pub fn capture_trigger_config(&self) -> CaptureTriggerConfig {
        let s = self.settings.snapshot();
        CaptureTriggerConfig {
            primary: HotkeyTrigger::from_wire(&s.hotkey_trigger),
            alternates: s
                .hotkey_alternate_triggers
                .iter()
                .map(|x| HotkeyTrigger::from_wire(x))
                .collect(),
            mode: if s.hotkey_mode == "toggle" {
                HotkeyMode::Toggle
            } else {
                HotkeyMode::Hold
            },
            hold_lock_enabled: s.hotkey_hold_lock_enabled,
            double_tap_lock_enabled: s.hotkey_double_tap_lock_enabled,
            has_command_shortcut: s.ai_commands_enabled && s.command_shortcut_enabled,
            has_memo_shortcut: true,
        }
    }

    pub async fn run_ai_command(
        self: &Arc<Self>,
        prompt: &str,
        bot_id: Option<&str>,
        folder_path: Option<&str>,
        duration_secs: f64,
        ctx: Option<CommandExecutionContext>,
        show_overlay: bool,
    ) -> CommandLaunchOutcome {
        let s = self.settings.snapshot();
        let route = resolve_command_route(
            prompt,
            bot_id,
            folder_path,
            &s.ai_command_default_folder,
            &s.ai_command_folder_bindings,
            &s.ai_command_default_bot_id,
            &s.ai_command_webhooks,
        );

        if route.effective_prompt.is_empty() {
            return CommandLaunchOutcome {
                opened: false,
                client_id: route.bot_id.clone(),
                client_name: route
                    .matched_webhook
                    .map(|w| w.name.clone())
                    .unwrap_or(route.bot_id),
                method: "empty".to_string(),
                copied_to_clipboard: false,
                message: Some("No command text provided.".to_string()),
                reply_text: None,
                steps: None,
                item_id: None,
                delivered_prompt: false,
            };
        }

        let item_id = Uuid::new_v4().to_string();
        let mut async_callback_watch: Option<(
            String,
            String,
            String,
            tokio::sync::mpsc::UnboundedReceiver<CommandStreamEvent>,
            tokio::sync::watch::Receiver<bool>,
        )> = None;

        let outcome = if let Some(webhook) = route
            .matched_webhook
            .or_else(|| {
                s.ai_command_webhooks
                    .iter()
                    .find(|w| is_valid_webhook_id(&w.id) && w.id == route.bot_id)
            })
            .filter(|w| is_valid_webhook_id(&w.id))
        {
            if !webhook.enabled {
                let copied = copy_to_clipboard(&route.effective_prompt).is_ok();
                CommandLaunchOutcome {
                    opened: false,
                    client_id: webhook.id.clone(),
                    client_name: webhook.name.clone(),
                    method: "webhook".to_string(),
                    copied_to_clipboard: copied,
                    message: Some(if copied {
                        format!("{} is disabled. Copied command to clipboard.", webhook.name)
                    } else {
                        format!("{} is disabled.", webhook.name)
                    }),
                    reply_text: None,
                    steps: None,
                    item_id: Some(item_id.clone()),
                    delivered_prompt: false,
                }
            } else {
                let secret = self
                    .settings
                    .get_secret(&command_webhook_secret_name(&webhook.id))
                    .ok()
                    .flatten();
                let extra_headers_res: Result<HashMap<String, String>, String> = match self
                    .settings
                    .get_secret(&command_webhook_headers_secret_name(&webhook.id))
                {
                    Ok(Some(raw)) => serde_json::from_str(&raw)
                        .map_err(|_| format!("Could not read saved headers for {}.", webhook.name)),
                    Ok(None) if webhook.extra_header_names.is_empty() => Ok(HashMap::new()),
                    Ok(None) => Err(format!("Saved headers for {} are missing.", webhook.name)),
                    Err(_) if webhook.extra_header_names.is_empty() => Ok(HashMap::new()),
                    Err(_) => Err(format!("Could not read saved headers for {}.", webhook.name)),
                };
                match extra_headers_res {
                    Err(err_msg) => {
                        let copied = copy_to_clipboard(&route.effective_prompt).is_ok();
                        CommandLaunchOutcome {
                            opened: false,
                            client_id: webhook.id.clone(),
                            client_name: webhook.name.clone(),
                            method: "webhook".to_string(),
                            copied_to_clipboard: copied,
                            message: Some(if copied {
                                format!("{err_msg} Copied to clipboard.")
                            } else {
                                err_msg
                            }),
                            reply_text: None,
                            steps: None,
                            item_id: Some(item_id.clone()),
                            delivered_prompt: false,
                        }
                    }
                    Ok(extra_headers) => {
                        let mut effective_ctx = ctx.unwrap_or_default();
                        if effective_ctx.folder_path.is_none() {
                            effective_ctx.folder_path = route.folder_path.clone();
                        }

                        let delivery_id = Uuid::new_v4().to_string();
                        let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
                        if let Ok(mut guard) = self.active_command_run.lock() {
                            if let Some(prev) = guard.take().filter(|run| !run.awaiting_callback) {
                                let _ = prev.cancel_tx.send(true);
                            }
                            *guard = Some(ActiveCommandRunState {
                                run_id: delivery_id.clone(),
                                cancel_tx,
                                awaiting_callback: false,
                            });
                        }

                        let callback_cancel = cancel_rx.clone();
                        let is_local = validate_webhook_url(&webhook.url)
                            .map(|(_, _, local)| local)
                            .unwrap_or(false);
                        let mut callback_pair: Option<(String, String)> = None;
                        let mut callback_rx: Option<
                            tokio::sync::mpsc::UnboundedReceiver<CommandStreamEvent>,
                        > = None;
                        if is_local {
                            let mut secrets_for_scrub: Vec<String> = Vec::new();
                            if let Some(ref sec) = secret {
                                if !sec.trim().is_empty() {
                                    secrets_for_scrub.push(sec.clone());
                                }
                            }
                            for v in extra_headers.values() {
                                if !v.trim().is_empty() {
                                    secrets_for_scrub.push(v.clone());
                                }
                            }
                            if let Ok((cb_url, cb_tok, rx)) = self
                                .command_pairing
                                .register_run_callback(&delivery_id, secrets_for_scrub, &self.tokio_rt)
                                .await
                            {
                                callback_pair = Some((cb_url, cb_tok));
                                callback_rx = Some(rx);
                            }
                        }

                        let agent_name = webhook.name.clone();
                        let preset_wire = webhook.preset.wire().to_string();
                        if show_overlay {
                            let initial_note = format!("Sending to {}…", agent_name);
                            self.show_command_thinking(
                                &agent_name,
                                Some(&preset_wire),
                                &initial_note,
                                0,
                                &delivery_id,
                            );
                        }

                        let cb_ref = callback_pair
                            .as_ref()
                            .map(|(u, t)| (u.as_str(), t.as_str()));
                        let st_progress = Arc::clone(self);
                        let agent_prog = agent_name.clone();
                        let preset_prog = preset_wire.clone();
                        let del_prog = delivery_id.clone();
                        let mut prog_step_count = 0usize;

                        let res = self
                            .command_webhooks
                            .send_streaming(
                                webhook,
                                &route.effective_prompt,
                                secret.as_deref(),
                                &extra_headers,
                                s.hipaa_mode,
                                Some(&effective_ctx),
                                &delivery_id,
                                cb_ref,
                                Some(cancel_rx),
                                |ev| {
                                    if let CommandStreamEvent::Step(note) = ev {
                                        prog_step_count += 1;
                                        if show_overlay {
                                            st_progress.show_command_thinking(
                                                &agent_prog,
                                                Some(&preset_prog),
                                                &note,
                                                prog_step_count,
                                                &del_prog,
                                            );
                                        }
                                    }
                                },
                            )
                            .await;

                        let waits_for_callback =
                            res.ok && res.is_async_ack && callback_rx.is_some();
                        let was_cancelled = *callback_cancel.borrow();
                        if let Ok(mut guard) = self.active_command_run.lock() {
                            if let Some(run) = guard.as_mut().filter(|r| r.run_id == delivery_id) {
                                if waits_for_callback {
                                    run.awaiting_callback = true;
                                } else {
                                    *guard = None;
                                }
                            }
                        }

                        if res.ok && res.is_async_ack {
                            if let Some(rx) = callback_rx {
                                async_callback_watch = Some((
                                    delivery_id.clone(),
                                    agent_name.clone(),
                                    preset_wire.clone(),
                                    rx,
                                    callback_cancel,
                                ));
                            } else {
                                self.command_pairing.unregister_run_callback(&delivery_id);
                            }
                        } else {
                            self.command_pairing.unregister_run_callback(&delivery_id);
                        }

                        if res.ok {
                            CommandLaunchOutcome {
                                opened: true,
                                client_id: webhook.id.clone(),
                                client_name: webhook.name.clone(),
                                method: "webhook".to_string(),
                                copied_to_clipboard: false,
                                message: Some(if res.reply_text.is_some() {
                                    format!("{} replied.", webhook.name)
                                } else {
                                    format!("Sent to {}.", webhook.name)
                                }),
                                reply_text: res.reply_text,
                                steps: if res.steps.is_empty() {
                                    None
                                } else {
                                    Some(res.steps)
                                },
                                item_id: Some(item_id.clone()),
                                delivered_prompt: true,
                            }
                        } else {
                            // The clipboard is a fallback for failures, not for a cancel.
                            let copied =
                                !was_cancelled && copy_to_clipboard(&route.effective_prompt).is_ok();
                            CommandLaunchOutcome {
                                opened: false,
                                client_id: webhook.id.clone(),
                                client_name: webhook.name.clone(),
                                method: "webhook".to_string(),
                                copied_to_clipboard: copied,
                                message: Some(if was_cancelled {
                                    "Command cancelled.".to_string()
                                } else if copied {
                                    format!("{} Copied to clipboard.", res.message)
                                } else {
                                    res.message
                                }),
                                reply_text: None,
                                steps: if res.steps.is_empty() {
                                    None
                                } else {
                                    Some(res.steps)
                                },
                                item_id: Some(item_id.clone()),
                                delivered_prompt: false,
                            }
                        }
                    }
                }
            }
        } else {
            let copied = copy_to_clipboard(&route.effective_prompt).is_ok();
            let clis = AIEngineService::detect_subscription_clis();
            let name = clis
                .iter()
                .find(|c| c.id == route.bot_id)
                .map(|c| c.name.clone())
                .unwrap_or_else(|| match route.bot_id.as_str() {
                    "claude-code" => "Claude Code".to_string(),
                    "codex" => "OpenAI Codex CLI".to_string(),
                    "gemini" => "Gemini CLI".to_string(),
                    other => other.to_string(),
                });
            CommandLaunchOutcome {
                opened: copied,
                client_id: route.bot_id.clone(),
                client_name: name,
                method: "clipboard".to_string(),
                copied_to_clipboard: copied,
                message: Some("Command copied to clipboard for your CLI.".to_string()),
                reply_text: None,
                steps: None,
                item_id: Some(item_id.clone()),
                delivered_prompt: copied,
            }
        };

        let context_json = build_command_context_json(
            outcome.reply_text.as_deref(),
            outcome.steps.as_deref(),
        );

        let word_count = route.effective_prompt.split_whitespace().count() as i64;
        let rec = DictationRecord {
            id: item_id.clone(),
            title: make_short_title(&route.effective_prompt, "Voice Command"),
            text: route.effective_prompt.clone(),
            raw_text: None,
            created_at: Utc::now().to_rfc3339(),
            app_name: Some(outcome.client_name.clone()),
            bundle_id: Some(outcome.client_id.clone()),
            url: None,
            duration_seconds: duration_secs,
            word_count,
            folder_path: route.folder_path.clone(),
            audio_path: None,
            tags: Vec::new(),
            context_json,
            mode: "command".to_string(),
            external_id: None,
        };
        if self.store.insert_dictation(&rec).is_ok() {
            self.has_any_dictation.store(true, Ordering::Relaxed);
            let _ = self.archive.write_dictation(&rec);
            self.push("feed.changed", Value::Null);
        }

        if let Some((delivery_id, agent_name, preset_wire, mut rx, mut cancel)) =
            async_callback_watch
        {
            let st_cb = Arc::clone(self);
            let item_id_cb = item_id;
            self.tokio_rt.spawn(async move {
                let mut steps: Vec<String> = Vec::new();
                let mut delta_acc = String::new();
                let mut explicit_reply: Option<String> = None;
                let mut err_msg: Option<String> = None;
                let mut was_cancelled = false;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(120);

                loop {
                    let now = tokio::time::Instant::now();
                    if now >= deadline {
                        break;
                    }
                    let wait = (deadline - now).min(Duration::from_secs(60));
                    let next = tokio::select! {
                        biased;
                        _ = command_cancelled(&mut cancel) => {
                            was_cancelled = true;
                            break;
                        }
                        next = tokio::time::timeout(wait, rx.recv()) => next,
                    };
                    match next {
                        Ok(Some(ev)) => match ev {
                            CommandStreamEvent::Step(note) => {
                                if let Some(norm) = normalize_step_note(&note) {
                                    if steps.last().map(String::as_str) != Some(norm.as_str())
                                        && steps.len() < 24
                                    {
                                        steps.push(norm.clone());
                                    }
                                    if show_overlay {
                                        st_cb.show_command_thinking(
                                            &agent_name,
                                            Some(&preset_wire),
                                            &norm,
                                            steps.len(),
                                            &delivery_id,
                                        );
                                    }
                                }
                            }
                            CommandStreamEvent::Delta(chunk) => {
                                delta_acc.push_str(&chunk);
                                if show_overlay {
                                    if let Some(norm) = normalize_step_note(&delta_acc) {
                                        st_cb.show_command_thinking(
                                            &agent_name,
                                            Some(&preset_wire),
                                            &norm,
                                            steps.len(),
                                            &delivery_id,
                                        );
                                    }
                                }
                            }
                            CommandStreamEvent::Reply(reply) => {
                                if !reply.trim().is_empty() {
                                    explicit_reply = Some(reply);
                                }
                                break;
                            }
                            CommandStreamEvent::Error(err) => {
                                err_msg = Some(err);
                                break;
                            }
                            CommandStreamEvent::Done => break,
                        },
                        Ok(None) | Err(_) => break,
                    }
                }

                st_cb.command_pairing.unregister_run_callback(&delivery_id);
                if was_cancelled {
                    return;
                }
                if let Ok(mut guard) = st_cb.active_command_run.lock() {
                    if guard.as_ref().is_some_and(|r| r.run_id == delivery_id) {
                        *guard = None;
                    }
                }
                let final_reply = explicit_reply.or_else(|| {
                    let trimmed = delta_acc.trim();
                    if trimmed.is_empty() {
                        None
                    } else {
                        Some(trimmed.to_string())
                    }
                });
                let updated_ctx = build_command_context_json(
                    final_reply.as_deref(),
                    if steps.is_empty() { None } else { Some(&steps) },
                );
                if updated_ctx.is_some() {
                    let _ = st_cb
                        .store
                        .update_dictation_context_json(&item_id_cb, updated_ctx.as_deref());
                    st_cb.push("feed.changed", Value::Null);
                }
                if show_overlay {
                    if let Some(reply) = final_reply {
                        st_cb.show_command_reply(
                            &agent_name,
                            Some(&preset_wire),
                            &reply,
                            &item_id_cb,
                            true,
                        );
                    } else if let Some(err) = err_msg {
                        st_cb.show_command_reply(
                            &agent_name,
                            Some(&preset_wire),
                            &err,
                            &item_id_cb,
                            false,
                        );
                    }
                }
            });
        }

        outcome
    }

    pub fn sync_hotkey_config(&self) {
        if let Ok(g) = self.hotkey_handle.lock() {
            if let Some(ref h) = *g {
                h.update_config(self.capture_trigger_config());
            }
        }
    }

    pub fn start_mic_test(self: &Arc<Self>) -> Result<()> {
        let (_, routing) = self.resolve_mic_routing();
        let uid = routing.resolved_device.map(|d| d.id);
        let st = Arc::clone(self);
        let cb = Arc::new(move |lv: crate::audio::MicTestLevel| {
            st.push_to(
                Surface::Main,
                "mic.testLevel",
                json!({ "level": lv.level, "status": lv.status }),
            );
        });
        if let Ok(mut guard) = self.mic_monitor.lock() {
            guard.start(uid, Some(cb));
        }
        Ok(())
    }

    pub fn stop_mic_test(&self) {
        if let Ok(mut guard) = self.mic_monitor.lock() {
            guard.stop();
        }
    }
}

fn build_command_context_json(
    reply_text: Option<&str>,
    steps: Option<&[String]>,
) -> Option<String> {
    let reply = reply_text.map(str::trim).filter(|s| !s.is_empty());
    let clean_steps: Vec<&str> = steps
        .unwrap_or(&[])
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if reply.is_none() && clean_steps.is_empty() {
        return None;
    }
    let mut obj = serde_json::Map::new();
    if let Some(r) = reply {
        obj.insert("commandReply".to_string(), Value::String(r.to_string()));
    }
    if !clean_steps.is_empty() {
        obj.insert(
            "commandSteps".to_string(),
            Value::Array(
                clean_steps
                    .into_iter()
                    .map(|s| Value::String(s.to_string()))
                    .collect(),
            ),
        );
    }
    serde_json::to_string(&Value::Object(obj)).ok()
}

pub fn extract_markdown_action_items(md: &str) -> Vec<ExtractedActionItem> {
    crate::meetings::action_items::extract_markdown_action_items_for_template(md, None, &[])
}

pub fn set_markdown_checklist_state(
    md: &str,
    text: &str,
    owner: Option<&str>,
    done: bool,
) -> Option<String> {
    crate::meetings::action_items::set_markdown_checklist_state(md, text, owner, done)
}

pub fn merge_action_items_preserving_completion(
    existing: &[crate::db::ActionItem],
    incoming: Vec<ExtractedActionItem>,
    enhanced_notes: &str,
) -> (Vec<ExtractedActionItem>, String) {
    crate::meetings::action_items::merge_action_items_preserving_completion(
        existing,
        incoming,
        enhanced_notes,
    )
}

pub fn make_short_title(text: &str, fallback: &str) -> String {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return fallback.to_string();
    }
    let first_line = trimmed.lines().next().unwrap_or(trimmed).trim();
    let chars: Vec<char> = first_line.chars().collect();
    if chars.len() <= 56 {
        first_line.to_string()
    } else {
        let prefix: String = chars[..55].iter().collect();
        format!("{prefix}…")
    }
}

pub fn play_wav_file_background(wav_path: &Path) {
    if !wav_path.exists() {
        return;
    }
    let path_str = wav_path.to_string_lossy().to_string();
    std::thread::spawn(move || {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let _ = std::process::Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle",
                "Hidden",
                "-Command",
                "$p = $env:RESONANT_PLAY_WAV; if ($p) { (New-Object Media.SoundPlayer $p).PlaySync() }",
            ])
            .env("RESONANT_PLAY_WAV", path_str)
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    });
}

#[cfg(test)]
mod tests {
    #[test]
    fn instant_trigger_overlay_skips_caret_anchored_styles() {
        use super::indicator_policy::shows_instant_trigger_overlay as f;
        assert!(f("bottomPill"));
        assert!(f("notch"));
        assert!(f("glassOrb"));
        assert!(f("bezelSlit"));
        assert!(!f("caretDot"));
        assert!(!f("windowCornerPip"));
    }

    use super::*;

    #[test]
    fn parses_markdown_action_items_with_owners() {
        let md = "## Discussion\n- Discussed DirectML.\n\n## Next Steps\n- [ ] **Maya Patel**: Ship the ZIP bundle\n- [x] Alex: Verify ITN rules\n";
        let items = extract_markdown_action_items(md);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].owner.as_deref(), Some("Maya Patel"));
        assert_eq!(items[0].text, "Ship the ZIP bundle");
        assert!(!items[0].done);
        assert_eq!(items[1].owner.as_deref(), Some("Alex"));
        assert_eq!(items[1].text, "Verify ITN rules");
        assert!(items[1].done);
    }

    #[test]
    fn parses_rich_markdown_action_items_syncs_checkboxes_and_preserves_completion() {
        let transcript = vec![MeetingTranscriptLine {
            speaker_label: "Maya".into(),
            text: "I'll send the pricing sheet.".into(),
            offset_seconds: 95.0,
        }];
        let md = "## Overview\nQuick review.\n\n## Next Steps\n- [ ] **Maya** — Send pricing sheet (due Friday) [1:35]\n- [ ] **Pricing:** Send updated sheet *(Bob · EOD)* [99:00]\n- [ ] Fix auth bug (iOS) - Owner: Unassigned - Due: Not stated\n- Draft onboarding guide (tomorrow)\n";
        let tpl = crate::meetings::MeetingTemplate::built_in_templates().remove(0);
        let items = crate::meetings::action_items::extract_markdown_action_items_for_template(
            md,
            Some(&tpl),
            &transcript,
        );
        assert_eq!(items.len(), 4);
        assert_eq!(items[0].owner.as_deref(), Some("Maya"));
        assert_eq!(items[0].text, "Send pricing sheet");
        assert_eq!(items[0].due.as_deref(), Some("Friday"));
        assert_eq!(items[0].seconds, Some(95.0));

        // Topic lead-in **Pricing:** is not treated as an owner; out-of-range [99:00] dropped.
        assert_eq!(items[1].owner.as_deref(), Some("Bob"));
        assert_eq!(items[1].due.as_deref(), Some("EOD"));
        assert_eq!(items[1].seconds, None);
        assert_eq!(items[1].text, "Pricing: Send updated sheet");

        // Non-due trailing paren `(iOS)` stays intact; Unassigned/Not stated ignored.
        assert_eq!(items[2].text, "Fix auth bug (iOS)");
        assert_eq!(items[2].owner, None);
        assert_eq!(items[2].due, None);

        // Plain bullet inside ## Next Steps parsed with normalized due date.
        assert_eq!(items[3].text, "Draft onboarding guide");
        assert_eq!(items[3].due.as_deref(), Some("tomorrow"));

        // Placeholder *No action items.* yields empty list.
        let empty_md = "## Next Steps\n*No action items.*\n";
        assert!(crate::meetings::action_items::extract_markdown_action_items_for_template(empty_md, Some(&tpl), &transcript).is_empty());

        // Toggle state sync handles AI format and irregular spacing.
        let spaced = "## Next Steps\n- [ ] **Maya** — Send pricing sheet (due Friday) [1:35]\n-  [ ]\tFix auth bug (iOS)";
        let toggled = set_markdown_checklist_state(spaced, "Send pricing sheet", Some("Maya"), true).unwrap();
        assert!(toggled.contains("- [x] **Maya** — Send pricing sheet (due Friday) [1:35]"));
        let toggled2 = set_markdown_checklist_state(&toggled, "Fix auth bug (iOS)", None, true).unwrap();
        assert!(toggled2.contains("- [x] Fix auth bug (iOS)"));

        // Preserving completion across regeneration syncs done state into incoming items and notes.
        let existing = vec![crate::db::ActionItem {
            id: Some("old-1".into()),
            text: "Send pricing sheet".into(),
            owner: Some("Maya".into()),
            due: Some("Friday".into()),
            done: true,
            seconds: Some(95.0),
        }];
        let (merged, synced_md) = merge_action_items_preserving_completion(
            &existing,
            vec![items[0].clone()],
            "## Next Steps\n- [ ] **Maya** — Send pricing sheet (due Friday) [1:35]",
        );
        assert!(merged[0].done);
        assert!(synced_md.contains("- [x] **Maya** — Send pricing sheet (due Friday) [1:35]"));
    }

    use super::onboarding_gate as gate;

    #[test]
    fn onboarding_gate_continue_and_picker_follow_outcome() {
        assert!(!gate::can_continue_practice(None));
        assert!(gate::can_continue_practice(Some("transcribed")));
        assert!(gate::can_continue_practice(Some("already_activated")));
        assert!(gate::can_continue_practice(Some("skipped")));
        assert!(gate::shows_microphone_picker(None));
        assert!(!gate::shows_microphone_picker(Some("transcribed")));
    }

    #[test]
    fn onboarding_gate_skip_reason_precedence() {
        assert_eq!(gate::skip_reason(None, false, 0, false), None);
        assert_eq!(gate::skip_reason(None, false, 1, false), None);
        assert_eq!(gate::skip_reason(None, false, 0, true), Some("timeout"));
        assert_eq!(gate::skip_reason(None, false, 2, true), Some("attempt_failed"));
        assert_eq!(gate::skip_reason(None, true, 2, true), Some("model_error"));
        assert_eq!(gate::skip_reason(Some("transcribed"), true, 5, true), None);
    }

    #[test]
    fn onboarding_gate_model_ready_only_when_idle_and_clean() {
        assert!(gate::model_ready(true, false, None, None));
        assert!(!gate::model_ready(false, false, None, None));
        assert!(!gate::model_ready(true, true, None, None));
        assert!(!gate::model_ready(true, false, Some(gate::LOADING_MODEL_STATUS), None));
        assert!(!gate::model_ready(true, false, None, Some("preload failed")));
    }

    #[test]
    fn onboarding_gate_selected_mic_matches_select_options() {
        assert_eq!(gate::selected_mic(None, false, "automatic"), "automatic");
        assert_eq!(gate::selected_mic(None, false, ""), "automatic");
        assert_eq!(gate::selected_mic(None, true, "automatic"), "systemDefault");
        assert_eq!(gate::selected_mic(Some("uid-7"), true, "systemDefault"), "uid-7");
        assert_eq!(gate::selected_mic(Some(""), false, "systemDefault"), "systemDefault");
    }

    #[test]
    fn onboarding_gate_step_index_and_agent_default() {
        assert_eq!(gate::step_index("welcome"), 0);
        assert_eq!(gate::step_index("permissions"), 1);
        assert_eq!(gate::step_index("practice"), 2);
        assert_eq!(gate::step_index("done"), 3);
        assert_eq!(gate::step_index("nonsense"), 0);
        assert!(gate::agent_access_default(None));
        assert!(!gate::agent_access_default(Some(false)));
    }

    use super::indicator_policy as ind;

    #[test]
    fn a_finished_recording_never_depends_on_a_model_picked_while_it_ran() {
        let pick = |selected, started, loaded, on_disk: &[&str]| {
            ind::models_for_finished_recording(selected, started, loaded, |id| on_disk.contains(&id))
        };
        // Nothing changed.
        assert_eq!(pick("a", Some("a"), true, &["a"]), ["a"]);
        // A new pick is used once it is ready; until then the original goes first.
        assert_eq!(pick("b", Some("a"), true, &["a", "b"]), ["b", "a"]);
        assert_eq!(pick("b", Some("a"), false, &["a", "b"]), ["a", "b"]);
        // A pick that was never downloaded, and an original that has since been deleted.
        assert_eq!(pick("b", Some("a"), false, &["a"]), ["a"]);
        assert_eq!(pick("b", Some("a"), false, &["b"]), ["b"]);
        assert!(pick("b", None, false, &[]).is_empty());
    }

    #[test]
    fn microphones_with_the_same_name_are_told_apart_by_id() {
        let usb = Some("USB Audio");
        assert!(is_other_microphone((Some("a"), usb), (Some("b"), usb)));
        assert!(!is_other_microphone((Some("a"), usb), (Some("a"), Some("Renamed"))));
        assert!(!is_other_microphone((Some(""), usb), (Some("b"), usb)));
        assert!(is_other_microphone((None, usb), (None, Some("Realtek"))));
    }

    #[test]
    fn only_an_abandoned_load_is_forgotten() {
        let failed = || DownloadStatus {
            progress: 1.0,
            status_text: None,
            error: Some("took too long".into()),
            phase: DownloadPhase::Finalizing,
        };
        let source = indicator_policy::ModelPreparationSource::Settings;
        let mut dl = DownloadTrackingState::default();

        // Still listed as loading, but nobody waits for that attempt any more.
        dl.dictation_loading = Some(("m".into(), source));
        dl.dictation_loading_attempt = Some(7);
        assert!(dl.forget_abandoned_load("m", |_| false));
        assert!(dl.dictation_loading.is_none() && dl.dictation_loading_attempt.is_none());

        // The failure was already written down.
        dl.dictation_status.insert("m".into(), failed());
        assert!(dl.forget_abandoned_load("m", |_| false));
        assert!(dl.dictation_status["m"].error.is_none());
        assert!(!dl.forget_abandoned_load("m", |_| false));

        // A newer load of the same model, and another model's trouble, are left alone.
        dl.dictation_loading = Some(("m".into(), source));
        dl.dictation_loading_attempt = Some(8);
        dl.dictation_status.insert("other".into(), failed());
        assert!(!dl.forget_abandoned_load("m", |attempt| attempt == 8));
        assert_eq!(dl.dictation_loading_attempt, Some(8));
        assert!(dl.dictation_status["other"].error.is_some());
    }

    #[tokio::test]
    async fn waiting_for_a_command_cancel_survives_a_dropped_sender() {
        let (tx, mut rx) = tokio::sync::watch::channel(false);
        tx.send(true).unwrap();
        command_cancelled(&mut rx).await;

        // A newer command replaces the run without cancelling it: keep listening for the reply.
        let (tx, mut rx) = tokio::sync::watch::channel(false);
        drop(tx);
        let waited =
            tokio::time::timeout(Duration::from_millis(20), command_cancelled(&mut rx)).await;
        assert!(waited.is_err());
    }

    #[test]
    fn a_microphone_picked_mid_recording_waits_for_the_next_one() {
        let routing = |name: &str| crate::audio::MicrophoneRoutingResult {
            candidates: Vec::new(),
            resolved_device: None,
            resolved_device_name: Some(name.to_string()),
            input_routing_message: None,
            is_fallback: false,
            unavailable_name: None,
        };
        let mut d = DictationRuntimeState {
            is_recording: true,
            active_mic_name: Some("Shure".to_string()),
            ..Default::default()
        };
        d.apply_microphone_pick(routing("Realtek"), Vec::new());
        assert_eq!(d.active_mic_name.as_deref(), Some("Shure"));
        assert!(d.mic_pending);
        d.apply_microphone_pick(routing("Shure"), Vec::new());
        assert!(!d.mic_pending, "picking the live one again is no change");

        d.is_recording = false;
        d.apply_microphone_pick(routing("Realtek"), Vec::new());
        assert_eq!(d.active_mic_name.as_deref(), Some("Realtek"));
        assert!(!d.mic_pending);
    }

    #[test]
    fn indicator_policy_overlay_readiness_matches_mac_rules() {
        assert!(!ind::is_overlay_ready(false, false, false));
        assert!(ind::is_overlay_ready(true, false, false));
        assert!(ind::is_overlay_ready(false, true, false));
        assert!(ind::is_overlay_ready(false, false, true));
    }

    #[test]
    fn indicator_policy_should_show_hides_idle_before_ready_unless_transfer_or_active() {
        // Before launch readiness: idle glassOrb and idle bottomPill stay hidden.
        assert!(!ind::should_show_indicator("dictation", "idle", "glassOrb", false, true, false, false));
        assert!(!ind::should_show_indicator("dictation", "idle", "bottomPill", false, true, false, false));

        // Once ready (and not notchHidden), idle glassOrb and idle bottomPill (when notchIdleVisible) show.
        assert!(ind::should_show_indicator("dictation", "idle", "glassOrb", false, false, true, false));
        assert!(ind::should_show_indicator("dictation", "idle", "bottomPill", false, true, true, false));
        assert!(!ind::should_show_indicator("dictation", "idle", "bottomPill", false, false, true, false));
        assert!(!ind::should_show_indicator("dictation", "idle", "glassOrb", true, true, true, false));

        // Active dictation states and other overlay kinds always show even before launch readiness.
        for st in ["recording", "transcribing", "processing", "done", "error"] {
            assert!(ind::should_show_indicator("dictation", st, "bottomPill", true, false, false, false));
        }
        for kind in ["meeting", "wordLearn", "pasteHint", "commandReply"] {
            assert!(ind::should_show_indicator(kind, "active", "bottomPill", true, false, false, false));
        }
        assert!(!ind::should_show_indicator("hidden", "recording", "bottomPill", false, true, true, true));

        // Active model transfer forces idle indicators to show even before overlay_ready or notchIdleVisible.
        assert!(ind::should_show_indicator("dictation", "idle", "bottomPill", false, false, false, true));
        assert!(ind::should_show_indicator("dictation", "idle", "glassOrb", false, false, false, true));
        assert!(ind::should_show_indicator("dictation", "idle", "notch", false, false, false, true));
        assert!(!ind::should_show_indicator("dictation", "idle", "notch", true, false, false, true));
    }

    #[test]
    fn indicator_policy_glass_circle_idle_and_transfer_visibility() {
        // Glass Circle enabled shows while idle once ready unless hide_when_idle or notch_hidden is true.
        assert!(!ind::should_show_indicator_with_options(
            "dictation", "idle", "bottomPill", false, false, false, false, true, false
        ));
        assert!(ind::should_show_indicator_with_options(
            "dictation", "idle", "bottomPill", false, false, true, false, true, false
        ));
        assert!(!ind::should_show_indicator_with_options(
            "dictation", "idle", "bottomPill", false, false, true, false, true, true
        ));
        assert!(!ind::should_show_indicator_with_options(
            "dictation", "idle", "bottomPill", true, false, true, false, true, false
        ));
        // Active transfer shows Glass Circle even if hidden when idle.
        assert!(ind::should_show_indicator_with_options(
            "dictation", "idle", "bottomPill", false, false, false, true, true, true
        ));
        // Active recording always shows Glass Circle even if notch_hidden.
        assert!(ind::should_show_indicator_with_options(
            "dictation", "recording", "bottomPill", true, false, false, false, true, true
        ));
    }

    #[test]
    fn paste_recovery_snippet_stt_token_strip_and_model_status() {
        assert_eq!(
            AppState::format_recovery_snippet("  hello   world\nfrom\twindows  "),
            "hello world from windows"
        );
        let long = "a ".repeat(60);
        let snippet = AppState::format_recovery_snippet(&long);
        assert!(snippet.ends_with('…'));
        assert!(snippet.chars().count() <= 72);

        assert_eq!(
            AppState::strip_stt_special_tokens("<|startoftranscript|><|en|> hello   world <|endoftext|>"),
            "hello world"
        );

        let rt = tokio::runtime::Runtime::new().unwrap();
        let tmp = tempfile::TempDir::new().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), rt.handle().clone()).unwrap();

        assert!(state.current_model_status("idle").is_none());
        let st = state.current_model_status("recording");
        assert!(st.is_some());
        let st = st.unwrap();
        assert_eq!(st.kind, "warmingWhileListening");

        let stop_st = state.current_model_status("transcribing").unwrap();
        assert_eq!(stop_st.kind, "bufferingAtStop");

        state.show_paste_recovery("pasteFailed", "Recover this dictated sentence".to_string(), false);
        assert_eq!(
            state.paste_recovery.lock().unwrap().as_ref().map(|r| r.reason.as_str()),
            Some("pasteFailed")
        );
        state.dismiss_paste_recovery();
        assert!(state.paste_recovery.lock().unwrap().is_none());

        let mut cfg = crate::settings::PersistedSettings::default();
        assert_eq!(
            AppState::dictation_transcript_style(&cfg),
            crate::models::transcribe_ffi::TranscriptStyle::Clean
        );
        cfg.remove_fillers_enabled = false;
        assert_eq!(
            AppState::dictation_transcript_style(&cfg),
            crate::models::transcribe_ffi::TranscriptStyle::Verbatim
        );

        let ctx = ActiveWindowContext {
            hwnd: 0,
            pid: 0,
            app_name: "Slack".to_string(),
            bundle_id: "slack.exe".to_string(),
            exe_path: None,
            window_title: "ProjectApollo — Channel".to_string(),
            selected_text: None,
            surrounding_text: None,
            url_hint: Some("https://secretportal.internal.org/chat".to_string()),
            caret_rect: None,
            is_excluded: false,
            focused_control: None,
            selected_text_unsafe_for_replacement: false,
        };
        let forbidden = AppState::collect_forbidden_context_terms(Some(&ctx));
        assert!(forbidden.iter().any(|t| t.eq_ignore_ascii_case("ProjectApollo")));
        assert!(forbidden.iter().any(|t| t.eq_ignore_ascii_case("secretportal")));
    }

    #[test]
    fn indicator_policy_clean_model_name_and_resolver_match_mac_cases() {
        assert_eq!(ind::clean_model_name(None), None);
        assert_eq!(ind::clean_model_name(Some("   ")), None);
        assert_eq!(ind::clean_model_name(Some("Cohere Transcribe (Beta)")), Some("Cohere Transcribe".to_string()));
        assert_eq!(ind::clean_model_name(Some("Nemotron 3.5 Lite (beta) ")), Some("Nemotron 3.5 Lite".to_string()));
        assert_eq!(ind::clean_model_name(Some("(Beta)")), None);

        // Active model downloading with Preparing / Downloading / Finalizing phases.
        let prep = ind::resolve_model_transfer(
            true,
            Some("Cohere Transcribe (Beta)"),
            ind::ModelPreparationState::Downloading(0.15),
            true,
            0.10,
            DownloadPhase::Preparing,
            Some(ind::ModelPreparationSource::Settings),
            None,
            0.0,
        )
        .unwrap();
        assert_eq!(prep.model_name, "Cohere Transcribe");
        assert_eq!(prep.status_text, "Downloading Cohere Transcribe…");
        assert_eq!(prep.detail_text.as_deref(), Some("Connecting…"));
        assert_eq!(prep.progress, Some(0.15));
        assert!(!prep.is_loading);

        let dl = ind::resolve_model_transfer(
            true,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Downloading(0.45),
            true,
            0.55,
            DownloadPhase::Downloading,
            Some(ind::ModelPreparationSource::Settings),
            None,
            0.0,
        )
        .unwrap();
        assert_eq!(dl.detail_text, None);
        assert_eq!(dl.progress, Some(0.55));

        let fin = ind::resolve_model_transfer(
            true,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Downloading(1.2),
            true,
            0.99,
            DownloadPhase::Finalizing,
            Some(ind::ModelPreparationSource::Settings),
            None,
            0.0,
        )
        .unwrap();
        assert_eq!(fin.detail_text.as_deref(), Some("Preparing files…"));
        assert_eq!(fin.progress, Some(1.0));

        // Loading shows for Settings, suppressed for AppLaunch and OnboardingPrefetch.
        let loading = ind::resolve_model_transfer(
            true,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Loading,
            false,
            1.0,
            DownloadPhase::Finalizing,
            Some(ind::ModelPreparationSource::Settings),
            None,
            0.0,
        )
        .unwrap();
        assert_eq!(loading.status_text, "Loading Parakeet Ultra…");
        assert!(loading.is_loading);
        assert_eq!(loading.progress, None);

        assert!(ind::resolve_model_transfer(
            true,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Loading,
            false,
            1.0,
            DownloadPhase::Finalizing,
            Some(ind::ModelPreparationSource::AppLaunch),
            None,
            0.0,
        )
        .is_none());
        assert!(ind::resolve_model_transfer(
            true,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Loading,
            false,
            1.0,
            DownloadPhase::Finalizing,
            Some(ind::ModelPreparationSource::OnboardingPrefetch),
            None,
            0.0,
        )
        .is_none());

        // Meeting backend download shows when dictation is ready/idle, even during onboarding.
        let meeting = ind::resolve_model_transfer(
            true,
            Some("Parakeet v3"),
            ind::ModelPreparationState::Ready,
            false,
            1.0,
            DownloadPhase::Downloading,
            None,
            Some("Qwen3 ASR"),
            0.65,
        )
        .unwrap();
        assert_eq!(meeting.status_text, "Downloading Qwen3 ASR…");
        assert_eq!(meeting.progress, Some(0.65));

        // Onboarding incomplete hides active dictation model transfer.
        assert!(ind::resolve_model_transfer(
            false,
            Some("Parakeet Ultra"),
            ind::ModelPreparationState::Downloading(0.5),
            true,
            0.5,
            DownloadPhase::Downloading,
            Some(ind::ModelPreparationSource::OnboardingDownload),
            None,
            0.0,
        )
        .is_none());
    }

    #[test]
    fn indicator_policy_throttle_and_transient_epoch_guards() {
        let t0 = Instant::now();
        let interval = Duration::from_millis(200);
        assert!(ind::should_emit_transfer_refresh(None, None, t0, DownloadPhase::Preparing, 0.0, interval));
        assert!(!ind::should_emit_transfer_refresh(
            Some(t0),
            Some(DownloadPhase::Downloading),
            t0 + Duration::from_millis(50),
            DownloadPhase::Downloading,
            0.25,
            interval
        ));
        assert!(ind::should_emit_transfer_refresh(
            Some(t0),
            Some(DownloadPhase::Preparing),
            t0 + Duration::from_millis(10),
            DownloadPhase::Downloading,
            0.05,
            interval
        ));
        assert!(ind::should_emit_transfer_refresh(
            Some(t0),
            Some(DownloadPhase::Downloading),
            t0 + Duration::from_millis(20),
            DownloadPhase::Downloading,
            1.0,
            interval
        ));
        assert!(ind::should_emit_transfer_refresh(
            Some(t0),
            Some(DownloadPhase::Downloading),
            t0 + Duration::from_millis(210),
            DownloadPhase::Downloading,
            0.5,
            interval
        ));

        assert!(ind::should_auto_dismiss_transient(5, 5, "idle"));
        assert!(!ind::should_auto_dismiss_transient(6, 5, "idle"));
        assert!(!ind::should_auto_dismiss_transient(5, 5, "recording"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn app_state_immediate_recording_pill_and_model_readiness_refresh() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        state
            .settings
            .update(|s| {
                s.sounds_enabled = false;
                s.context_metadata_enabled = false;
                s.duck_system_audio_while_recording = false;
                s.save_audio_enabled = false;
            })
            .unwrap();

        let emitted: Arc<Mutex<Vec<IndicatorVisualState>>> = Arc::new(Mutex::new(Vec::new()));
        let sink_buf = Arc::clone(&emitted);
        state.set_host_sink(Some(Arc::new(move |ev| {
            if let HostEvent::IndicatorUpdate(vis) = ev {
                sink_buf.lock().unwrap().push(vis);
            }
        })));

        assert!(!state.is_overlay_ready());
        state.mark_local_model_loaded();
        assert!(state.is_overlay_ready());
        {
            let events = emitted.lock().unwrap();
            assert_eq!(events.len(), 1);
            assert_eq!(events[0].state, "idle");
        }

        // Simulate showing an error, then immediately starting dictation.
        emitted.lock().unwrap().clear();
        state.show_dictation_error("Microphone error".to_string());
        let epoch_after_err = state.indicator_epoch.load(Ordering::SeqCst);

        let st_clone = Arc::clone(&state);
        let res = tokio::task::spawn_blocking(move || st_clone.start_dictation("dictation"))
            .await
            .unwrap();

        assert!(state.indicator_epoch.load(Ordering::SeqCst) > epoch_after_err);
        {
            let events = emitted.lock().unwrap();
            assert!(events.len() >= 2, "expected error then immediate recording");
            assert_eq!(events[0].state, "error");
            assert_eq!(events[1].state, "recording");
            assert_eq!(events[1].level, 0.0);
            if res.is_err() {
                // A failed start goes recording -> error with no idle (hidden) frame between.
                assert_eq!(events.last().unwrap().state, "error");
                assert!(events[1..].iter().all(|e| e.state != "idle"));
            }
        }
        if res.is_ok() {
            state.cancel_dictation();
        }
    }

    #[test]
    fn windows_auto_stop_guards_against_tab_switch_and_supports_silence_failsafe() {
        // Tab switched away from Google Meet while call audio is still flowing: do NOT auto-stop.
        assert_eq!(
            evaluate_windows_auto_stop(true, false, false, true, false, false, None, 2.0, 2.0, 120.0),
            WindowsAutoStopDecision::NoChange
        );
        // Presenter talking in another tab while others listen quietly keeps recording even after 20s system silence.
        assert_eq!(
            evaluate_windows_auto_stop(true, false, false, true, false, false, None, 25.0, 1.0, 120.0),
            WindowsAutoStopDecision::NoChange
        );
        // Active audio clears an existing WindowGone countdown even if window is hidden.
        assert_eq!(
            evaluate_windows_auto_stop(
                true,
                false,
                false,
                true,
                false,
                false,
                Some(WindowsAutoStopSource::WindowGone),
                1.5,
                1.5,
                120.0
            ),
            WindowsAutoStopDecision::ClearPending
        );
        // Window gone + 20s both-channel silence arms WindowGone countdown.
        assert_eq!(
            evaluate_windows_auto_stop(true, false, false, true, false, false, None, 20.0, 20.0, 120.0),
            WindowsAutoStopDecision::ArmWindowGone
        );
        // Deadline reached while still silent triggers stop.
        assert_eq!(
            evaluate_windows_auto_stop(
                true,
                false,
                false,
                true,
                false,
                true,
                Some(WindowsAutoStopSource::WindowGone),
                35.0,
                35.0,
                135.0
            ),
            WindowsAutoStopDecision::TriggerStop
        );
        // 4-minute waiting room silence does NOT trip the 15-minute silence failsafe.
        assert_eq!(
            evaluate_windows_auto_stop(true, false, false, false, false, false, None, 240.0, 240.0, 245.0),
            WindowsAutoStopDecision::NoChange
        );
        // Manual recording without tracked app stops after 15 min (900s) continuous silence failsafe.
        assert_eq!(
            evaluate_windows_auto_stop(
                true,
                false,
                false,
                false,
                false,
                false,
                None,
                WINDOWS_EXTENDED_SILENCE_SECS,
                WINDOWS_EXTENDED_SILENCE_SECS,
                WINDOWS_EXTENDED_SILENCE_SECS + 5.0
            ),
            WindowsAutoStopDecision::ArmExtendedSilence
        );
        // Speech cancels ExtendedSilence countdown even if window is still open.
        assert_eq!(
            evaluate_windows_auto_stop(
                true,
                false,
                false,
                true,
                true,
                false,
                Some(WindowsAutoStopSource::ExtendedSilence),
                910.0,
                1.0,
                915.0
            ),
            WindowsAutoStopDecision::ClearPending
        );
        // Pause clears pending countdown.
        assert_eq!(
            evaluate_windows_auto_stop(
                true,
                true,
                false,
                true,
                false,
                false,
                Some(WindowsAutoStopSource::WindowGone),
                20.0,
                20.0,
                140.0
            ),
            WindowsAutoStopDecision::ClearPending
        );
    }

    #[test]
    fn windows_smart_auto_stop_isolates_app_audio_and_tracks_shadow() {
        let base_input = WindowsAutoStopInput {
            auto_stop_enabled: true,
            is_paused: false,
            suppress_auto_stop: false,
            room_mode: false,
            smart_auto_stop_enabled: true,
            has_tracked_app: true,
            app_detected: false,
            tracked_app_mic_active: Some(false),
            tracked_app_output_active: Some(false),
            pending_deadline_reached: false,
            pending_source: None,
            // Spotify playing loudly on global loopback while tracked meeting app ended:
            system_silent_secs: 0.5,
            mic_silent_secs: 35.0,
            any_audio_silent_secs: 0.5,
            elapsed_secs: 300.0,
            recent_audio_device_switch: false,
            recent_network_drop: false,
            has_mutual_farewell: false,
            has_glitch_veto: false,
        };
        assert_eq!(
            evaluate_windows_auto_stop_v2(base_input),
            WindowsAutoStopDecision::ArmTrackedAppAudioEnded
        );

        // If the tracked app still holds the mic, never arm WindowGone even when hidden.
        let mut mic_held = base_input;
        mic_held.tracked_app_mic_active = Some(true);
        mic_held.system_silent_secs = 30.0;
        mic_held.any_audio_silent_secs = 30.0;
        assert_eq!(
            evaluate_windows_auto_stop_v2(mic_held),
            WindowsAutoStopDecision::NoChange
        );

        // Resuming tracked app output cancels TrackedAppAudioEnded countdown.
        let mut resumed = base_input;
        resumed.pending_source = Some(WindowsAutoStopSource::TrackedAppAudioEnded);
        resumed.tracked_app_output_active = Some(true);
        assert_eq!(
            evaluate_windows_auto_stop_v2(resumed),
            WindowsAutoStopDecision::ClearPending
        );

        // Visibly open call window / waiting room keeps recording even without app audio or speech,
        // and clears any pending TrackedAppAudioEnded countdown if the window returns.
        let mut open_window = base_input;
        open_window.app_detected = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(open_window),
            WindowsAutoStopDecision::NoChange
        );
        open_window.pending_source = Some(WindowsAutoStopSource::TrackedAppAudioEnded);
        assert_eq!(
            evaluate_windows_auto_stop_v2(open_window),
            WindowsAutoStopDecision::ClearPending
        );

        // Room mode ignores app audio and only uses 15m ExtendedSilence.
        let mut room = base_input;
        room.room_mode = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(room),
            WindowsAutoStopDecision::NoChange
        );
        room.elapsed_secs = WINDOWS_EXTENDED_SILENCE_SECS + 10.0;
        room.any_audio_silent_secs = WINDOWS_EXTENDED_SILENCE_SECS;
        assert_eq!(
            evaluate_windows_auto_stop_v2(room),
            WindowsAutoStopDecision::ArmExtendedSilence
        );

        // Mutual farewell accelerates both audio-drop (5s) and window-gone (2s) stops.
        let mut farewell_audio = base_input;
        farewell_audio.has_mutual_farewell = true;
        farewell_audio.mic_silent_secs = 3.5;
        assert_eq!(
            evaluate_windows_auto_stop_v2(farewell_audio),
            WindowsAutoStopDecision::ArmTrackedAppAudioEndedFarewell
        );
        assert_eq!(WindowsAutoStopSource::TrackedAppAudioEndedFarewell.countdown_secs(), 5);

        let mut farewell_window = base_input;
        farewell_window.has_mutual_farewell = true;
        farewell_window.tracked_app_mic_active = None;
        farewell_window.tracked_app_output_active = None;
        farewell_window.system_silent_secs = 2.5;
        farewell_window.any_audio_silent_secs = 2.5;
        farewell_window.mic_silent_secs = 2.5;
        assert_eq!(
            evaluate_windows_auto_stop_v2(farewell_window),
            WindowsAutoStopDecision::ArmWindowGoneFarewell
        );
        assert_eq!(WindowsAutoStopSource::WindowGoneFarewell.countdown_secs(), 2);

        // Hardware/Bluetooth endpoint switch vetoes new stops and clears pending audio drops.
        let mut device_switch = farewell_audio;
        device_switch.recent_audio_device_switch = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(device_switch),
            WindowsAutoStopDecision::NoChange
        );
        device_switch.pending_source = Some(WindowsAutoStopSource::TrackedAppAudioEnded);
        assert_eq!(
            evaluate_windows_auto_stop_v2(device_switch),
            WindowsAutoStopDecision::ClearPending
        );

        // Glitch veto and recent network drop block farewell fast-path and extend countdown to 60s.
        assert_eq!(
            WindowsAutoStopSource::WindowGone.effective_countdown_secs(true, true, false),
            60
        );
        assert_eq!(
            WindowsAutoStopSource::WindowGoneFarewell.effective_countdown_secs(true, false, true),
            60
        );
        assert_eq!(
            WindowsAutoStopSource::WindowGoneFarewell.effective_countdown_secs(false, true, true),
            2
        );
        let mut glitch_input = farewell_audio;
        glitch_input.has_glitch_veto = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(glitch_input),
            WindowsAutoStopDecision::NoChange
        );

        // Recent network drop also blocks farewell fast-path, falls back to standard audio-ended
        // once mic silence reaches 30s, and extends pending countdowns to 60s.
        let mut net_drop_farewell = farewell_audio;
        net_drop_farewell.recent_network_drop = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(net_drop_farewell),
            WindowsAutoStopDecision::NoChange
        );
        let mut net_drop_window_farewell = farewell_window;
        net_drop_window_farewell.recent_network_drop = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(net_drop_window_farewell),
            WindowsAutoStopDecision::NoChange
        );
        net_drop_window_farewell.any_audio_silent_secs = 21.0;
        assert_eq!(
            evaluate_windows_auto_stop_v2(net_drop_window_farewell),
            WindowsAutoStopDecision::ArmWindowGone
        );
        let mut net_drop_30s = base_input;
        net_drop_30s.recent_network_drop = true;
        assert_eq!(
            evaluate_windows_auto_stop_v2(net_drop_30s),
            WindowsAutoStopDecision::ArmTrackedAppAudioEnded
        );

        let started_utc = Utc::now();
        let short_deadline = started_utc + chrono::Duration::seconds(2);
        assert_eq!(
            reconnecting_hold_upgrade(
                WindowsAutoStopSource::WindowGoneFarewell,
                started_utc,
                short_deadline,
                true,
                false,
                true,
                false,
            ),
            Some((
                WindowsAutoStopSource::WindowGone,
                started_utc + chrono::Duration::seconds(60)
            ))
        );
        assert_eq!(
            reconnecting_hold_upgrade(
                WindowsAutoStopSource::TrackedAppAudioEndedFarewell,
                started_utc,
                short_deadline,
                true,
                true,
                false,
                false,
            ),
            Some((
                WindowsAutoStopSource::TrackedAppAudioEnded,
                started_utc + chrono::Duration::seconds(60)
            ))
        );
        assert_eq!(
            reconnecting_hold_upgrade(
                WindowsAutoStopSource::WindowGone,
                started_utc,
                short_deadline,
                true,
                false,
                true,
                true,
            ),
            None
        );

        // Shadow tracker captures hypothetical stop and flags post-stop speech as false positive.
        let mut shadow = WindowsAutoStopShadowTracker::default();
        shadow.reset(false);
        let t0_inst = Instant::now();
        let t0_utc = Utc::now();
        shadow.evaluate_at(base_input, Some("Zoom"), t0_inst, t0_utc);
        shadow.evaluate_at(
            base_input,
            Some("Zoom"),
            t0_inst + Duration::from_secs(31),
            t0_utc + chrono::Duration::seconds(31),
        );
        let mut spoke_after = base_input;
        spoke_after.mic_silent_secs = 1.0;
        shadow.evaluate_at(
            spoke_after,
            Some("Zoom"),
            t0_inst + Duration::from_secs(45),
            t0_utc + chrono::Duration::seconds(45),
        );
        let props = shadow.finalize_props(
            t0_inst + Duration::from_secs(90),
            390.0,
            Some("Zoom"),
            false,
        );
        assert_eq!(props.get("would_have_stopped"), Some(&json!(true)));
        assert_eq!(
            props.get("would_stop_reason"),
            Some(&json!("tracked_app_audio_ended"))
        );
        assert_eq!(props.get("speech_after_would_stop"), Some(&json!(true)));
        assert_eq!(props.get("lead_time_seconds"), Some(&json!(59)));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn app_state_analytics_session_and_hipaa_gate() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();

        state.begin_gui_analytics_session();
        // Unit tests disable live PostHog transport via cfg!(test).
        assert!(!state.analytics.is_configured());
        assert!(!state.analytics.is_telemetry_allowed());
        assert!(state.analytics.distinct_id().is_none());

        let state_file = state.paths.data_root.join("analytics_state.json");
        let after_start: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).unwrap()).unwrap();
        assert_eq!(after_start["launchCount"], 1);
        assert_eq!(after_start["lastSessionCleanExit"], false);

        state
            .settings
            .update(|s| {
                s.hipaa_mode = true;
            })
            .unwrap();
        state.analytics.sync_hipaa_mode(true);
        assert!(!state.analytics.is_telemetry_allowed());

        state.finish_gui_analytics_session();
        let after_finish: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_file).unwrap()).unwrap();
        assert_eq!(after_finish["lastSessionCleanExit"], true);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn live_meeting_notes_autosave_startup_recovery_and_shutdown_durability() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state =
            AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();

        // 1. Live meeting autosaves notes & bookmarks into SQLite while recording.
        let sid = {
            let mut m = state.meeting.lock().unwrap();
            let id = m.start_session(
                "Quarterly Architecture Review".into(),
                Some("Zoom".into()),
                None,
                None,
                false,
            );
            m.notes = "Initial live note".into();
            m.add_bookmark(Some("Key decision".into()));
            id
        };
        state.persist_active_meeting_row();
        let live_row = state.store.get_meeting(&sid).unwrap().unwrap();
        assert_eq!(live_row.active_jsonl_path.as_deref(), Some("live"));
        assert_eq!(live_row.user_notes.as_deref(), Some("Initial live note"));
        assert_eq!(live_row.bookmarks.len(), 1);

        {
            let mut m = state.meeting.lock().unwrap();
            m.notes = "Updated live note with action item".into();
        }
        state.autosave_active_meeting();
        let updated_row = state.store.get_meeting(&sid).unwrap().unwrap();
        assert_eq!(
            updated_row.user_notes.as_deref(),
            Some("Updated live note with action item")
        );

        // 2. Shutdown flushes live meeting, clears `active_jsonl_path`, writes marker, and is idempotent.
        state.prepare_for_shutdown();
        assert!(state.is_app_terminating());
        state.prepare_for_shutdown();
        let flushed = state.store.get_meeting(&sid).unwrap().unwrap();
        assert!(flushed.active_jsonl_path.is_none());
        assert!(flushed.ended_at.is_some());
        assert_eq!(
            flushed.user_notes.as_deref(),
            Some("Updated live note with action item")
        );
        let marker = InterruptedMeetingMarkerStore::load_valid(
            &paths.interrupted_meeting_file(),
            Utc::now(),
        )
        .expect("interrupted marker saved on shutdown");
        assert_eq!(marker.meeting_id, sid);

        // 3. Startup recovery finalizes lingering `active_jsonl_path` rows after an ungraceful crash.
        let tmp2 = tempfile::tempdir().unwrap();
        let paths2 = AppPaths::from_root(tmp2.path());
        {
            let pre_crash =
                AppState::new(paths2.clone(), tokio::runtime::Handle::current()).unwrap();
            let crash_sid = {
                let mut m = pre_crash.meeting.lock().unwrap();
                let id = m.start_session("Crashed Sync".into(), Some("Zoom".into()), None, None, false);
                m.notes = "Survived crash".into();
                id
            };
            pre_crash.persist_active_meeting_row();
            let active = pre_crash.store.list_active_meetings().unwrap();
            assert_eq!(active.len(), 1);
            assert_eq!(active[0].id, crash_sid);
        }
        let relaunched =
            AppState::new(paths2.clone(), tokio::runtime::Handle::current()).unwrap();
        assert!(relaunched.store.list_active_meetings().unwrap().is_empty());
        let rec_marker = InterruptedMeetingMarkerStore::load_valid(
            &paths2.interrupted_meeting_file(),
            Utc::now(),
        )
        .expect("startup recovery records interrupted meeting marker");
        let recovered = relaunched
            .store
            .get_meeting(&rec_marker.meeting_id)
            .unwrap()
            .unwrap();
        assert_eq!(recovered.user_notes.as_deref(), Some("Survived crash"));
        assert!(recovered.ended_at.is_some());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn preload_model_with_timeout_reports_load_timed_out_and_success() {
        let timed_out = onboarding_gate::preload_model_with_timeout(
            Duration::from_millis(25),
            "Cohere Transcribe 2 Nano",
            || {
                std::thread::sleep(Duration::from_millis(200));
                Ok(ExecutionBackend::Cpu)
            },
        )
        .await;
        assert!(matches!(
            timed_out,
            Err(("load_timed_out", ref msg)) if msg.contains("Cohere Transcribe 2 Nano")
        ));

        let succeeded = onboarding_gate::preload_model_with_timeout(
            Duration::from_millis(250),
            "Cohere Transcribe 2 Nano",
            || Ok(ExecutionBackend::Cpu),
        )
        .await;
        assert!(matches!(succeeded, Ok(ExecutionBackend::Cpu)));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn models_snapshot_marks_loading_model_as_downloading_with_loading_status() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let model_id = "parakeet-tdt-0.6b-v3";
        let spec = dictation_model_spec(model_id).unwrap();
        let model_dir = crate::models::model_dir_for(&state.paths.models_dir, model_id);
        for f in &spec.files {
            let p = model_dir.join(&f.relative_path);
            if let Some(parent) = p.parent() {
                std::fs::create_dir_all(parent).unwrap();
            }
            std::fs::write(&p, b"stub").unwrap();
        }
        state.settings.update(|s| {
            s.selected_model_id = model_id.to_string();
        }).unwrap();
        {
            let mut dl = state.downloads.lock().unwrap();
            dl.dictation_loading = Some((
                model_id.to_string(),
                indicator_policy::ModelPreparationSource::Settings,
            ));
        }

        let snap = state.models_snapshot();
        let row = snap.dictation.iter().find(|m| m.id == model_id).unwrap();
        assert!(row.is_active);
        assert!(row.is_downloaded);
        assert!(!row.is_loaded);
        assert!(row.is_downloading);
        assert_eq!(row.status_text.as_deref(), Some(onboarding_gate::LOADING_MODEL_STATUS));

        let onb = state.onboarding_snapshot_dto();
        assert!(!onb.model.ready);
        assert!(onb.model.is_downloading);
        assert_eq!(onb.model.status_text.as_deref(), Some(onboarding_gate::LOADING_MODEL_STATUS));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn older_download_completion_does_not_steal_slot_from_newer_selection() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let old_id = "cohere-transcribe-2-nano-q8";
        let new_id = "parakeet-tdt-0.6b-v3";
        let cancel_old = DownloadCancelToken::new();
        {
            let mut dl = state.downloads.lock().unwrap();
            dl.dictation_active.insert(old_id.to_string(), cancel_old.clone());
            dl.dictation_source.insert(
                old_id.to_string(),
                indicator_policy::ModelPreparationSource::Settings,
            );
        }
        state
            .settings
            .update(|s| {
                s.selected_model_id = new_id.to_string();
            })
            .unwrap();
        let PreloadReservation::Start {
            attempt_id: new_attempt,
            ..
        } = state.stt.reserve_or_join_preload(new_id).unwrap()
        else {
            panic!("expected Start reservation for newer model");
        };
        {
            let mut dl = state.downloads.lock().unwrap();
            dl.set_dictation_loading_state(
                new_id,
                indicator_policy::ModelPreparationSource::Settings,
                new_attempt,
            );
        }

        let plan = state.prepare_preload_after_download(
            old_id,
            indicator_policy::ModelPreparationSource::Settings,
            &cancel_old,
        );
        assert_eq!(plan, DownloadPreloadPlan::Skip);

        let dl = state.downloads.lock().unwrap();
        assert!(!dl.dictation_active.contains_key(old_id));
        assert!(!dl.dictation_source.contains_key(old_id));
        assert_eq!(
            dl.dictation_loading.as_ref().map(|(id, _)| id.as_str()),
            Some(new_id)
        );
        assert_eq!(dl.dictation_loading_attempt, Some(new_attempt));
        assert!(matches!(
            state.stt.reserve_or_join_preload(new_id).unwrap(),
            PreloadReservation::Join { attempt_id } if attempt_id == new_attempt
        ));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn select_dictation_model_publishes_preparing_onboarding_snapshot_first() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let model_id = "parakeet-tdt-0.6b-v3";
        let spec = dictation_model_spec(model_id).unwrap();
        let model_dir = crate::models::model_dir_for(&state.paths.models_dir, model_id);
        for f in &spec.files {
            let p = model_dir.join(&f.relative_path);
            if let Some(parent) = p.parent() {
                std::fs::create_dir_all(parent).unwrap();
            }
            std::fs::write(&p, b"stub").unwrap();
        }

        let events = Arc::new(Mutex::new(Vec::<(String, serde_json::Value)>::new()));
        let recorded = Arc::clone(&events);
        state.set_host_sink(Some(Arc::new(move |ev| {
            if let HostEvent::Push { name, payload, .. } = ev {
                recorded.lock().unwrap().push((name, payload));
            }
        })));

        state.select_dictation_model(model_id).unwrap();

        let captured = events.lock().unwrap().clone();
        let first_onb = captured
            .iter()
            .find(|(name, _)| name == "onboarding.changed")
            .map(|(_, payload)| payload)
            .expect("expected onboarding.changed push");
        assert_eq!(first_onb["model"]["id"].as_str(), Some(model_id));
        assert_eq!(first_onb["model"]["ready"].as_bool(), Some(false));
        assert_eq!(first_onb["model"]["isDownloading"].as_bool(), Some(true));
        assert_eq!(
            first_onb["model"]["statusText"].as_str(),
            Some(onboarding_gate::LOADING_MODEL_STATUS)
        );

        let first_models = captured
            .iter()
            .find(|(name, _)| name == "models.changed")
            .map(|(_, payload)| payload)
            .expect("expected models.changed push");
        let row = first_models["dictation"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"].as_str() == Some(model_id))
            .unwrap();
        assert_eq!(row["isActive"].as_bool(), Some(true));
        assert_eq!(row["isDownloaded"].as_bool(), Some(true));
        assert_eq!(row["isDownloading"].as_bool(), Some(true));
        assert_eq!(
            row["statusText"].as_str(),
            Some(onboarding_gate::LOADING_MODEL_STATUS)
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn late_download_progress_after_delete_does_not_reinsert_status_or_mark_downloading() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let model_id = "cohere-transcribe-2-nano-q8";
        let stale_cancel = DownloadCancelToken::new();
        {
            let mut dl = state.downloads.lock().unwrap();
            dl.dictation_active
                .insert(model_id.to_string(), stale_cancel.clone());
            dl.dictation_source.insert(
                model_id.to_string(),
                indicator_policy::ModelPreparationSource::Settings,
            );
            dl.dictation_status.insert(
                model_id.to_string(),
                DownloadStatus {
                    progress: 0.25,
                    status_text: Some("Downloading…".to_string()),
                    error: None,
                    phase: DownloadPhase::Downloading,
                },
            );
        }

        state.delete_dictation_model(model_id).unwrap();

        let recorded = state.record_dictation_download_progress(
            model_id,
            &stale_cancel,
            crate::models::DownloadProgress {
                fraction: 0.5,
                completed_bytes: 512,
                total_bytes: 1024,
                current_file: "model.gguf".to_string(),
                status_text: "Downloading…".to_string(),
                phase: DownloadPhase::Downloading,
            },
        );
        assert!(!recorded);

        let dl = state.downloads.lock().unwrap();
        assert!(!dl.dictation_status.contains_key(model_id));
        drop(dl);

        let snap = state.models_snapshot();
        let row = snap.dictation.iter().find(|m| m.id == model_id).unwrap();
        assert!(!row.is_downloading);
        assert!(row.status_text.is_none());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn concurrent_select_dictation_model_never_publishes_torn_snapshot() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let model_a = "parakeet-tdt-0.6b-v3";
        let model_b = "parakeet-ultra-0.6b";
        for model_id in [model_a, model_b] {
            let spec = dictation_model_spec(model_id).unwrap();
            let model_dir = crate::models::model_dir_for(&state.paths.models_dir, model_id);
            for f in &spec.files {
                let p = model_dir.join(&f.relative_path);
                if let Some(parent) = p.parent() {
                    std::fs::create_dir_all(parent).unwrap();
                }
                std::fs::write(&p, b"stub").unwrap();
            }
            assert!(is_dictation_model_downloaded(&state.paths.models_dir, model_id));
        }
        state.select_dictation_model(model_a).unwrap();

        let stop = Arc::new(AtomicBool::new(false));
        let torn = Arc::new(AtomicBool::new(false));

        let st_poll = Arc::clone(&state);
        let stop_poll = Arc::clone(&stop);
        let torn_poll = Arc::clone(&torn);
        let poll_handle = std::thread::spawn(move || {
            while !stop_poll.load(Ordering::Acquire) {
                let onb = st_poll.onboarding_snapshot_dto();
                if onb.model.ready && !st_poll.stt.is_loaded(&onb.model.id) {
                    torn_poll.store(true, Ordering::Release);
                    break;
                }
            }
        });

        let st_a = Arc::clone(&state);
        let t_a = std::thread::spawn(move || {
            for _ in 0..25 {
                let _ = st_a.select_dictation_model(model_a);
            }
        });
        let st_b = Arc::clone(&state);
        let t_b = std::thread::spawn(move || {
            for _ in 0..25 {
                let _ = st_b.select_dictation_model(model_b);
            }
        });

        t_a.join().unwrap();
        t_b.join().unwrap();
        stop.store(true, Ordering::Release);
        poll_handle.join().unwrap();

        assert!(
            !torn.load(Ordering::Acquire),
            "concurrent select_dictation_model must never publish ready == true before loading state is recorded"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn screen_context_worker_does_not_spawn_when_feature_disabled() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-screen-off".to_string());
        }
        assert!(!state.settings.snapshot().meeting_screen_context_enabled);
        state.sync_meeting_screen_worker();
        assert!(
            state.meeting_screen_stop.lock().unwrap().is_none(),
            "screen worker must not spawn when meetingScreenContextEnabled is false"
        );

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
            })
            .unwrap();
        state.sync_meeting_screen_worker();
        assert!(
            state.meeting_screen_stop.lock().unwrap().is_some(),
            "screen worker should spawn once meetingScreenContextEnabled is true"
        );

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = false;
            })
            .unwrap();
        state.sync_meeting_screen_worker();
        assert!(
            state.meeting_screen_stop.lock().unwrap().is_none(),
            "screen worker should stop immediately when meetingScreenContextEnabled becomes false"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn screen_worker_gate_checks_stop_flag_settings_session_and_pause() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let flag = AtomicBool::new(false);

        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Stop
        ));

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
            })
            .unwrap();
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Stop
        ));

        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-gate".to_string());
        }
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Active(_)
        ));
        assert!(matches!(
            state.screen_worker_gate("other-session", &flag),
            ScreenWorkerGate::Stop
        ));

        {
            let mut m = state.meeting.lock().unwrap();
            m.paused = true;
        }
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Paused
        ));
        {
            let mut m = state.meeting.lock().unwrap();
            m.paused = false;
            m.screen_capture_paused = true;
        }
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Paused
        ));
        {
            let mut m = state.meeting.lock().unwrap();
            m.screen_capture_paused = false;
        }
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Active(_)
        ));

        flag.store(true, Ordering::SeqCst);
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Stop
        ));
        flag.store(false, Ordering::SeqCst);

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = false;
            })
            .unwrap();
        assert!(matches!(
            state.screen_worker_gate("sess-gate", &flag),
            ScreenWorkerGate::Stop
        ));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn sync_meeting_screen_worker_serializes_concurrent_starts_and_stops_cleanly() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
            })
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-concurrent".to_string());
        }

        let mut handles = Vec::new();
        for _ in 0..8 {
            let st = Arc::clone(&state);
            handles.push(std::thread::spawn(move || {
                st.sync_meeting_screen_worker();
            }));
        }
        for h in handles {
            h.join().unwrap();
        }

        let (sid, first_flag) = {
            let guard = state.meeting_screen_stop.lock().unwrap();
            let slot = guard
                .as_ref()
                .expect("exactly one screen worker slot should be registered");
            (slot.0.clone(), Arc::clone(&slot.1))
        };
        assert_eq!(sid, "sess-concurrent");
        assert!(
            !first_flag.load(Ordering::SeqCst),
            "winning worker slot must remain active after concurrent sync calls"
        );

        let mut second_wave = Vec::new();
        for _ in 0..4 {
            let st = Arc::clone(&state);
            second_wave.push(std::thread::spawn(move || {
                st.sync_meeting_screen_worker();
            }));
        }
        for h in second_wave {
            h.join().unwrap();
        }
        {
            let guard = state.meeting_screen_stop.lock().unwrap();
            let slot = guard.as_ref().unwrap();
            assert!(
                Arc::ptr_eq(&slot.1, &first_flag),
                "re-syncing an active session must keep the existing stop flag instance"
            );
            assert!(!first_flag.load(Ordering::SeqCst));
        }

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = false;
            })
            .unwrap();
        state.sync_meeting_screen_worker();
        assert!(state.meeting_screen_stop.lock().unwrap().is_none());
        assert!(
            first_flag.load(Ordering::SeqCst),
            "disabling must set the original worker stop flag"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn evaluate_screen_visual_ai_gate_blocks_on_pause_disable_mode_visual_off_and_hipaa() {
        use crate::meetings::screen_context::{
            ScreenFrameAnalysis, ScreenSceneEntities, ScreenSceneKind, ScreenShareCue,
        };

        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        state
            .settings
            .update(|s| {
                s.ai_processing_mode = "local_ai".to_string();
                s.meeting_screen_context_enabled = true;
                s.meeting_screen_context_mode = "auto_share".to_string();
                s.meeting_screen_context_visual_ai = "all".to_string();
            })
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-vis".to_string());
        }

        let stop_flag = AtomicBool::new(false);
        let auto_guard = ScreenCaptureGuard::Auto {
            session_id: "sess-vis",
            stop_flag: &stop_flag,
        };
        let manual_guard = ScreenCaptureGuard::Manual {
            session_id: "sess-vis",
        };
        let analysis = ScreenFrameAnalysis {
            kind: ScreenSceneKind::Diagram,
            title: "Architecture".to_string(),
            ocr_text: "Service A -> Service B".to_string(),
            key_points: Vec::new(),
            entities: ScreenSceneEntities::default(),
            visual_complexity: 0.5,
        };
        let cue = ScreenShareCue {
            is_sharing: true,
            presenter: Some("Alice".to_string()),
            is_local_share: false,
            app_name: "Zoom".to_string(),
        };

        assert!(matches!(
            state.evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false),
            Some(Some(ref cfg)) if !cfg.hipaa_mode
        ));
        assert!(matches!(
            state.evaluate_screen_visual_ai_gate(manual_guard, &analysis, &cue, true),
            Some(Some(ref cfg)) if !cfg.hipaa_mode
        ));

        state.meeting.lock().unwrap().screen_capture_paused = true;
        assert!(state
            .evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false)
            .is_none());
        state.meeting.lock().unwrap().screen_capture_paused = false;

        state.meeting.lock().unwrap().paused = true;
        assert!(state
            .evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false)
            .is_none());
        state.meeting.lock().unwrap().paused = false;

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_visual_ai = "off".to_string();
            })
            .unwrap();
        assert!(matches!(
            state.evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false),
            Some(None)
        ));
        assert!(matches!(
            state.evaluate_screen_visual_ai_gate(manual_guard, &analysis, &cue, true),
            Some(None)
        ));

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_visual_ai = "all".to_string();
                s.hipaa_mode = true;
            })
            .unwrap();
        assert!(matches!(
            state.evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false),
            Some(None)
        ));

        state
            .settings
            .update(|s| {
                s.hipaa_mode = false;
                s.meeting_screen_context_mode = "manual".to_string();
            })
            .unwrap();
        assert!(state
            .evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false)
            .is_none());

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_mode = "auto_share".to_string();
                s.meeting_screen_context_enabled = false;
            })
            .unwrap();
        assert!(state
            .evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false)
            .is_none());

        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
            })
            .unwrap();
        stop_flag.store(true, Ordering::SeqCst);
        assert!(state
            .evaluate_screen_visual_ai_gate(auto_guard, &analysis, &cue, false)
            .is_none());

        // Manual guard must also block vision once session switches or meeting stops recording.
        state.meeting.lock().unwrap().session_id = Some("other-session".to_string());
        assert!(state
            .evaluate_screen_visual_ai_gate(manual_guard, &analysis, &cue, true)
            .is_none());
        state.meeting.lock().unwrap().phase = None;
        assert!(state
            .evaluate_screen_visual_ai_gate(manual_guard, &analysis, &cue, true)
            .is_none());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn publish_auto_screen_scene_revalidates_pause_hipaa_and_thumbnail_setting() {
        use crate::meetings::screen_context::{
            MeetingScreenScene, ScreenCaptureSource, ScreenSceneEntities, ScreenSceneKind,
            ScreenShareCue,
        };

        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
                s.meeting_screen_context_mode = "auto_share".to_string();
                s.meeting_screen_context_save_thumbnails = true;
            })
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-pub".to_string());
        }

        let stop_flag = AtomicBool::new(false);
        let cue = ScreenShareCue {
            is_sharing: true,
            presenter: Some("Bob".to_string()),
            is_local_share: false,
            app_name: "Teams".to_string(),
        };
        let make_scene = |id: &str| MeetingScreenScene {
            id: id.to_string(),
            started_at_seconds: 1.0,
            ended_at_seconds: 1.0,
            dwell_seconds: 0.0,
            presenter: Some("Bob".to_string()),
            capture_source: ScreenCaptureSource::RemoteShare,
            app_name: Some("Teams".to_string()),
            kind: ScreenSceneKind::Slide,
            title: "Deck".to_string(),
            ocr_text: "Slide text".to_string(),
            visual_summary: None,
            key_points: Vec::new(),
            entities: ScreenSceneEntities::default(),
            change_score: 0.5,
            frame_count: 1,
            has_thumbnail: true,
        };
        let png_bytes = b"fake-png-bytes";

        // Paused: must not write PNG or publish scene.
        state.meeting.lock().unwrap().screen_capture_paused = true;
        assert!(state
            .publish_auto_screen_scene(
                "sess-pub",
                &stop_flag,
                &cue,
                make_scene("sc-paused"),
                Some(png_bytes),
            )
            .is_none());
        assert!(state.meeting.lock().unwrap().screen_scenes.is_empty());
        assert!(!state
            .paths
            .meeting_screen_scene_file("sess-pub", "sc-paused")
            .unwrap()
            .exists());
        state.meeting.lock().unwrap().screen_capture_paused = false;

        // Thumbnails disabled after preparation: must publish scene with has_thumbnail=false and zero PNG.
        state
            .settings
            .update(|s| {
                s.meeting_screen_context_save_thumbnails = false;
            })
            .unwrap();
        assert_eq!(
            state.publish_auto_screen_scene(
                "sess-pub",
                &stop_flag,
                &cue,
                make_scene("sc-nothumb"),
                Some(png_bytes),
            ),
            Some(false)
        );
        assert!(!state
            .paths
            .meeting_screen_scene_file("sess-pub", "sc-nothumb")
            .unwrap()
            .exists());

        // HIPAA enabled during analysis: must publish scene with has_thumbnail=false and zero PNG.
        state
            .settings
            .update(|s| {
                s.meeting_screen_context_save_thumbnails = true;
                s.hipaa_mode = true;
            })
            .unwrap();
        assert_eq!(
            state.publish_auto_screen_scene(
                "sess-pub",
                &stop_flag,
                &cue,
                make_scene("sc-hipaa"),
                Some(png_bytes),
            ),
            Some(false)
        );
        assert!(!state
            .paths
            .meeting_screen_scene_file("sess-pub", "sc-hipaa")
            .unwrap()
            .exists());

        // Normal permitted publish writes PNG and records has_thumbnail=true.
        state
            .settings
            .update(|s| {
                s.hipaa_mode = false;
            })
            .unwrap();
        assert_eq!(
            state.publish_auto_screen_scene(
                "sess-pub",
                &stop_flag,
                &cue,
                make_scene("sc-ok"),
                Some(png_bytes),
            ),
            Some(true)
        );
        let ok_path = state
            .paths
            .meeting_screen_scene_file("sess-pub", "sc-ok")
            .unwrap();
        assert_eq!(std::fs::read(&ok_path).unwrap(), png_bytes);
        assert_eq!(state.meeting.lock().unwrap().screen_scenes.len(), 3);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn complete_with_image_guarded_aborts_on_pause_during_probe_and_before_fallback() {
        use axum::{
            http::StatusCode,
            routing::{get, post},
            Json, Router,
        };
        use std::sync::atomic::AtomicUsize;

        use crate::meetings::screen_context::{
            ScreenFrameAnalysis, ScreenSceneEntities, ScreenSceneKind, ScreenShareCue,
        };

        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-probe".to_string());
        }

        let stop_flag = AtomicBool::new(false);
        let guard = ScreenCaptureGuard::Auto {
            session_id: "sess-probe",
            stop_flag: &stop_flag,
        };
        let analysis = ScreenFrameAnalysis {
            kind: ScreenSceneKind::Diagram,
            title: "Diagram".to_string(),
            ocr_text: "diagram".to_string(),
            key_points: Vec::new(),
            entities: ScreenSceneEntities::default(),
            visual_complexity: 0.5,
        };
        let cue = ScreenShareCue {
            is_sharing: true,
            presenter: Some("Alice".to_string()),
            is_local_share: false,
            app_name: "Zoom".to_string(),
        };

        let probe_hits = Arc::new(AtomicUsize::new(0));
        let local_chat_hits = Arc::new(AtomicUsize::new(0));
        let byok_chat_hits = Arc::new(AtomicUsize::new(0));

        let st_probe = Arc::clone(&state);
        let probe_ctr = Arc::clone(&probe_hits);
        let pause_during_probe = Arc::new(AtomicBool::new(true));
        let probe_pause_flag = Arc::clone(&pause_during_probe);
        let hipaa_during_probe = Arc::new(AtomicBool::new(false));
        let probe_hipaa_flag = Arc::clone(&hipaa_during_probe);

        let local_ctr = Arc::clone(&local_chat_hits);
        let st_byok = Arc::clone(&state);
        let byok_ctr = Arc::clone(&byok_chat_hits);

        let app = Router::new()
            .route(
                "/v1/models",
                get(move || {
                    let st = Arc::clone(&st_probe);
                    let ctr = Arc::clone(&probe_ctr);
                    let pause_flag = Arc::clone(&probe_pause_flag);
                    let hipaa_flag = Arc::clone(&probe_hipaa_flag);
                    async move {
                        ctr.fetch_add(1, Ordering::SeqCst);
                        if pause_flag.load(Ordering::SeqCst) {
                            st.meeting.lock().unwrap().screen_capture_paused = true;
                        }
                        if hipaa_flag.load(Ordering::SeqCst) {
                            let _ = st.settings.update(|s| {
                                s.hipaa_mode = true;
                            });
                        }
                        Json(json!({ "data": [{ "id": "llava" }] }))
                    }
                }),
            )
            .route(
                "/v1/chat/completions",
                post(move || {
                    let ctr = Arc::clone(&local_ctr);
                    async move {
                        ctr.fetch_add(1, Ordering::SeqCst);
                        Json(json!({ "choices": [{ "message": { "content": "{}" } }] }))
                    }
                }),
            )
            .route(
                "/byok/v1/chat/completions",
                post(move || {
                    let st = Arc::clone(&st_byok);
                    let ctr = Arc::clone(&byok_ctr);
                    async move {
                        ctr.fetch_add(1, Ordering::SeqCst);
                        let _ = st.settings.update(|s| {
                            s.meeting_screen_context_visual_ai = "off".to_string();
                        });
                        (StatusCode::INTERNAL_SERVER_ERROR, "byok failed")
                    }
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        AIEngineService::invalidate_probe_cache();
        state
            .settings
            .update(|s| {
                s.ai_processing_mode = "local_ai".to_string();
                s.local_ai_endpoint_url = format!("http://{addr}/v1");
                s.local_ai_model_name = "llava".to_string();
                s.meeting_screen_context_enabled = true;
                s.meeting_screen_context_mode = "auto_share".to_string();
                s.meeting_screen_context_visual_ai = "all".to_string();
            })
            .unwrap();

        let res_a = AIEngineService::complete_with_image_guarded(
            "sys",
            "prompt",
            "AAAA",
            "image/png",
            128,
            || {
                state
                    .evaluate_screen_visual_ai_gate(guard, &analysis, &cue, false)
                    .flatten()
            },
        )
        .await;
        assert!(res_a.is_none());
        assert_eq!(probe_hits.load(Ordering::SeqCst), 1);
        assert_eq!(
            local_chat_hits.load(Ordering::SeqCst),
            0,
            "pausing capture while capability probe runs must block image request"
        );

        // Part B: in `auto` mode, disable visual AI while BYOK fails; local fallback must not fire.
        pause_during_probe.store(false, Ordering::SeqCst);
        state.meeting.lock().unwrap().screen_capture_paused = false;
        state
            .settings
            .set_secret(SECRET_BYOK_API_KEY, "sk-test-123")
            .unwrap();
        AIEngineService::invalidate_probe_cache();
        state
            .settings
            .update(|s| {
                s.ai_processing_mode = "auto".to_string();
                s.ai_byok_provider = "custom".to_string();
                s.ai_byok_base_url = format!("http://{addr}/byok/v1");
                s.ai_byok_model = "gpt-4o-mini".to_string();
                s.meeting_screen_context_visual_ai = "all".to_string();
            })
            .unwrap();

        let res_b = AIEngineService::complete_with_image_guarded(
            "sys",
            "prompt",
            "AAAA",
            "image/png",
            128,
            || {
                state
                    .evaluate_screen_visual_ai_gate(guard, &analysis, &cue, false)
                    .flatten()
            },
        )
        .await;
        assert!(res_b.is_none());
        assert_eq!(byok_chat_hits.load(Ordering::SeqCst), 1);
        assert_eq!(
            local_chat_hits.load(Ordering::SeqCst),
            0,
            "disabling visual AI during primary failure must abort before local fallback"
        );

        // Part C: enabling HIPAA mode while probing a reachable loopback model must abort vision.
        hipaa_during_probe.store(true, Ordering::SeqCst);
        AIEngineService::invalidate_probe_cache();
        state
            .settings
            .update(|s| {
                s.ai_processing_mode = "local_ai".to_string();
                s.hipaa_mode = false;
                s.meeting_screen_context_visual_ai = "all".to_string();
            })
            .unwrap();

        let res_c = AIEngineService::complete_with_image_guarded(
            "sys",
            "prompt",
            "AAAA",
            "image/png",
            128,
            || {
                state
                    .evaluate_screen_visual_ai_gate(guard, &analysis, &cue, false)
                    .flatten()
            },
        )
        .await;
        server_task.abort();
        assert!(res_c.is_none());
        assert_eq!(
            local_chat_hits.load(Ordering::SeqCst),
            0,
            "enabling HIPAA mode while capability probe runs must block loopback image request"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn rejected_coalesced_auto_screen_scene_does_not_leak_into_later_capture() {
        use crate::meetings::screen_context::{
            CapturedFrame, ScreenCaptureSource, ScreenFrameAnalysis, ScreenSceneEntities,
            ScreenSceneKind, ScreenSceneTracker, ScreenShareCue, TrackerStepOutcome,
        };

        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        state
            .settings
            .update(|s| {
                s.meeting_screen_context_enabled = true;
                s.meeting_screen_context_mode = "auto_share".to_string();
                s.meeting_screen_context_save_thumbnails = false;
            })
            .unwrap();
        {
            let mut m = state.meeting.lock().unwrap();
            m.phase = Some(crate::meetings::MeetingPhase::Recording);
            m.session_id = Some("sess-coalesce".to_string());
        }

        let stop_flag = AtomicBool::new(false);
        let mut tracker = ScreenSceneTracker::default();
        let cue = ScreenShareCue {
            is_sharing: true,
            presenter: Some("Carol".to_string()),
            is_local_share: false,
            app_name: "Zoom".to_string(),
        };
        let frame = CapturedFrame {
            width: 32,
            height: 18,
            rgba: vec![96; 32 * 18 * 4],
        };
        let make_candidate = |offset: f64, ocr: &str, t: &mut ScreenSceneTracker| {
            let TrackerStepOutcome::ReadyToAnalyze(cand) = t.observe_frame(
                frame.clone(),
                offset,
                cue.clone(),
                ScreenCaptureSource::RemoteShare,
                "Slides".to_string(),
                true,
            ) else {
                panic!("expected immediate ReadyToAnalyze");
            };
            (
                cand,
                PreparedScreenCandidate {
                    analysis: ScreenFrameAnalysis {
                        kind: ScreenSceneKind::Slide,
                        title: "Slides".to_string(),
                        ocr_text: ocr.to_string(),
                        key_points: Vec::new(),
                        entities: ScreenSceneEntities::default(),
                        visual_complexity: 0.4,
                    },
                    visual_summary: None,
                    thumb_bytes: None,
                },
            )
        };

        let base_words = "Quarterly revenue metrics dashboard total customers growth target plan summary alpha beta gamma delta";
        let (cand_1, prep_1) = make_candidate(1.0, base_words, &mut tracker);
        assert!(state.commit_and_publish_auto_screen_scene(
            &mut tracker,
            "sess-coalesce",
            &stop_flag,
            &cand_1,
            prep_1,
        ));
        assert_eq!(tracker.scenes.len(), 1);

        // Pause capture and attempt to publish a coalescing update; it must reject and leave tracker untouched.
        state.meeting.lock().unwrap().screen_capture_paused = true;
        let paused_words = format!("{base_words}\nPAUSED_SECRET_OCR_LINE");
        let (cand_2, prep_2) = make_candidate(3.0, &paused_words, &mut tracker);
        assert!(!state.commit_and_publish_auto_screen_scene(
            &mut tracker,
            "sess-coalesce",
            &stop_flag,
            &cand_2,
            prep_2,
        ));
        assert!(!tracker.scenes[0].ocr_text.contains("PAUSED_SECRET_OCR_LINE"));
        assert!(!state.meeting.lock().unwrap().screen_scenes[0]
            .ocr_text
            .contains("PAUSED_SECRET_OCR_LINE"));

        // Resume and publish a later coalescing scene; the previously rejected OCR line must not appear.
        state.meeting.lock().unwrap().screen_capture_paused = false;
        let resumed_words = format!("{base_words}\nRESUMED_OK_LINE");
        let (cand_3, prep_3) = make_candidate(5.0, &resumed_words, &mut tracker);
        assert!(state.commit_and_publish_auto_screen_scene(
            &mut tracker,
            "sess-coalesce",
            &stop_flag,
            &cand_3,
            prep_3,
        ));
        let published = &state.meeting.lock().unwrap().screen_scenes;
        assert_eq!(published.len(), 1);
        assert!(published[0].ocr_text.contains("RESUMED_OK_LINE"));
        assert!(!published[0].ocr_text.contains("PAUSED_SECRET_OCR_LINE"));
    }
}
