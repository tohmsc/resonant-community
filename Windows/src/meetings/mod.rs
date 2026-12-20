pub mod action_items;
pub mod boundary;
pub mod calendar;
pub mod continuation;
pub mod detector;
pub mod network;
pub mod qa;
pub mod recorder;
pub mod screen_context;
pub mod summary_gist;
pub mod synthesizer;
pub mod templates;
pub mod webhooks;

pub use boundary::{
    assess_transcript_closure, call_identity_key, decide_windows_meeting_entry,
    match_calendar_event, normalize_meeting_url, normalize_window_title_for_identity,
    normalized_detected_own_url, should_auto_start_windows_meeting, should_handoff_windows_call,
    windows_meeting_poll_interval, CallPromptTracker, PromptIdentity, TranscriptClosureAssessment,
    WinEventWakeup, WindowsMeetingEntryAction, WindowsMeetingEntryInput,
    AUTO_START_MIC_SETTLE_DELAY, MEETING_POLL_FAST, MEETING_POLL_IDLE, MEETING_POLL_MIC_WAIT,
};

pub use calendar::{CalendarAccountInfo, CalendarEvent, CalendarProvider, CalendarState};
pub use continuation::{
    merge_continued_transcript, merge_stereo_wav_segments, normalize_lifecycle_url, parse_utc,
    wav_duration_seconds, ContinuationCandidate, ContinuationMatch, ContinuationTarget,
    InterruptedMeetingMarker, InterruptedMeetingMarkerStore, MatchStrength,
    MeetingContinuationMatcher, MeetingContinuationSeed, INTERRUPTED_WINDOW_SECS,
    RECENT_CONTINUABLE_MAX_AGE_SECS,
};
pub use detector::{
    detect_running_meeting, inspect_tracked_app_audio_activity,
    inspect_tracked_app_audio_and_endpoints, inspect_tracked_app_mic_activity,
    inspect_two_apps_mic_activity, DetectedMeetingApp, TrackedAppAudioActivity,
};
pub use network::{
    NetworkDropTracker, WindowsNetworkDropMonitor, WindowsNetworkDropPoller,
    NETWORK_DROP_HOLD_WINDOW,
};
pub use qa::{
    AskCitation, AskResult, LocalMeetingQAEngine, MeetingAskRecipe, MeetingAskTemplate,
    MeetingAskTemplateStore, MeetingQAContext,
};
pub use recorder::{
    CompanionMode, CompanionState, ContinuableMeetingDTO, LiveMeetingSnapshot, MeetingBookmark,
    MeetingPhase, MeetingRecorderState, MeetingUtterance, MicSummary, PendingMeetingRetry,
    ProcessingStage, SavedFolderSummary,
};
pub use screen_context::{
    analyze_screen_lines, build_context_packet_from_scenes, capture_window_rgba,
    compute_frame_fingerprint, detect_active_screen_share, detect_active_screen_share_manual,
    encode_frame_png_base64,
    extract_entities, find_target_capture_window, format_interleaved_context,
    parse_share_cue_from_texts, parse_vision_ai_response, recognize_text_winrt,
    resize_and_encode_png, should_request_visual_ai, CapturedFrame, LiveScreenScenePreview,
    MeetingScreenScene, OcrTextLine, ScreenCaptureSource, ScreenContextMode,
    ScreenContextVisualAIMode, ScreenSceneEntities, ScreenSceneKind, ScreenSceneTracker,
    ScreenShareCue, TrackerStepOutcome,
};
pub use synthesizer::{
    format_citation, parse_transcript_markdown, ExtractedActionItem, LocalMeetingNoteSynthesizer,
    MeetingSummaryStyle, MeetingTranscriptLine, SynthesizedNotes,
};
pub use templates::{
    MeetingTemplate, MeetingTemplateStore, SectionKind, SectionSpec,
};
pub use webhooks::{sign_webhook_payload, validate_webhook_url, WebhookDeliveryRecord, WebhookDispatcher};

pub(crate) fn truncate_clean(s: &str, max_chars: usize) -> String {
    let count = s.chars().count();
    if count <= max_chars {
        return s.to_string();
    }
    let truncated: String = s.chars().take(max_chars.saturating_sub(1)).collect();
    format!("{truncated}...")
}
