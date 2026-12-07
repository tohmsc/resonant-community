pub mod calendar;
pub mod detector;
pub mod qa;
pub mod recorder;
pub mod synthesizer;
pub mod templates;
pub mod webhooks;

pub use calendar::{CalendarAccountInfo, CalendarEvent, CalendarProvider, CalendarState};
pub use detector::{
    detect_running_meeting, inspect_tracked_app_audio_activity, DetectedMeetingApp,
    TrackedAppAudioActivity,
};
pub use qa::{
    AskCitation, AskResult, LocalMeetingQAEngine, MeetingAskRecipe, MeetingAskTemplate,
    MeetingAskTemplateStore, MeetingQAContext,
};
pub use recorder::{
    CompanionMode, CompanionState, LiveMeetingSnapshot, MeetingBookmark, MeetingPhase,
    MeetingRecorderState, MeetingUtterance, MicSummary, ProcessingStage, SavedFolderSummary,
};
pub use synthesizer::{
    format_citation, parse_transcript_markdown, ExtractedActionItem, LocalMeetingNoteSynthesizer,
    MeetingSummaryStyle, MeetingTranscriptLine, SynthesizedNotes,
};
pub use templates::{
    MeetingTemplate, MeetingTemplateStore, SectionKind, SectionSpec,
};
pub use webhooks::{sign_webhook_payload, validate_webhook_url, WebhookDeliveryRecord, WebhookDispatcher};
