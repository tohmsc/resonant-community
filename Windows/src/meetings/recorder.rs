use serde::{Deserialize, Serialize};
use std::time::Instant;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CompanionMode {
    Closed,
    Dock,
    DockOpen,
    Detect,
    Panel,
}

impl CompanionMode {
    pub fn from_wire(raw: &str) -> Option<Self> {
        match raw {
            "closed" => Some(Self::Closed),
            "dock" | "dock-open" | "dockOpen" => Some(Self::Dock),
            "detect" => Some(Self::Detect),
            "panel" => Some(Self::Panel),
            _ => None,
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Self::Closed => "closed",
            Self::Dock | Self::DockOpen => "dock",
            Self::Detect => "detect",
            Self::Panel => "panel",
        }
    }

    /// Fixed-size window dimensions matching `WebCompanionModeStateMachine.swift`.
    pub fn size_dip(self) -> (u32, u32) {
        match self {
            Self::Closed | Self::Dock | Self::DockOpen => (264, 44),
            Self::Detect => (340, 96),
            Self::Panel => (280, 220),
        }
    }
}

/// Companion UI mode state machine matching `WebCompanionModeStateMachine.swift`.
#[derive(Debug, Clone)]
pub struct CompanionState {
    pub mode: CompanionMode,
    pub dock_fraction: f64,
    pub dock_is_right: bool,
    pub dismissed_until_new_meeting: bool,
}

impl Default for CompanionState {
    fn default() -> Self {
        Self {
            mode: CompanionMode::Closed,
            dock_fraction: 0.62,
            dock_is_right: true,
            dismissed_until_new_meeting: false,
        }
    }
}

impl CompanionState {
    pub fn set_mode(&mut self, requested: &str) -> CompanionMode {
        if let Some(m) = CompanionMode::from_wire(requested) {
            self.mode = m;
            if matches!(m, CompanionMode::Closed | CompanionMode::Dock) {
                self.dismissed_until_new_meeting = true;
            }
        }
        self.mode
    }

    pub fn set_dock_fraction(&mut self, frac: f64) {
        if frac.is_finite() {
            self.dock_fraction = frac.clamp(0.08, 0.92);
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MeetingPhase {
    Detecting,
    Starting,
    Recording,
    Processing,
    Saved,
    Error,
}

impl MeetingPhase {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Detecting => "detecting",
            Self::Starting => "starting",
            Self::Recording => "recording",
            Self::Processing => "processing",
            Self::Saved => "saved",
            Self::Error => "error",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ProcessingStage {
    pub title: String,
    pub state: String, // "pending" | "active" | "complete"
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MeetingBookmark {
    pub label: String,
    pub seconds: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MeetingUtterance {
    pub speaker: String,
    pub text: String,
    pub offset_seconds: f64,
    pub source: String, // "mic" | "system"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MicSummary {
    pub uid: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SavedFolderSummary {
    pub id: String,
    pub name: String,
    pub count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveMeetingSnapshot {
    pub phase: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meeting_id: Option<String>,
    pub title: Option<String>,
    pub app_name: Option<String>,
    pub started_at: Option<String>,
    pub status: Option<String>,
    pub audio_health: Option<String>,
    pub error: Option<String>,
    pub mic_name: Option<String>,
    pub system_audio: Option<bool>,
    pub notes: Option<String>,
    pub processing: Option<Vec<ProcessingStage>>,
    pub paused: bool,
    pub active_seconds: Option<f64>,
    pub clock_started_at: Option<String>,
    pub event_id: Option<String>,
    pub can_start_room_mode: bool,
    pub mics: Option<Vec<MicSummary>>,
    pub mic_uid: Option<String>,
    pub active_mic_uid: Option<String>,
    pub detect_url: Option<String>,
    pub auto_stop_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_stop_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_meeting_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_folder_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_folder_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_filed_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_folders: Option<Vec<SavedFolderSummary>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub saved_filing_dismissed: Option<bool>,
    #[serde(rename = "aiEngineId", skip_serializing_if = "Option::is_none")]
    pub ai_engine_id: Option<String>,
    #[serde(rename = "aiEngineLabel", skip_serializing_if = "Option::is_none")]
    pub ai_engine_label: Option<String>,
}

/// Tracks active or paused meeting capture plus optional in-memory retry payload when
/// post-capture transcription fails (without writing unrequested audio files to disk).
pub struct PendingMeetingRetry {
    pub session_id: String,
    pub title: String,
    pub app_name: Option<String>,
    pub started_at: String,
    pub ended_at: String,
    pub duration_secs: f64,
    pub user_notes: String,
    pub bookmarks: Vec<MeetingBookmark>,
    pub event_id: Option<String>,
    pub detect_url: Option<String>,
    pub mixed_16k: Vec<f32>,
    pub wav_path: Option<std::path::PathBuf>,
}

impl std::fmt::Debug for PendingMeetingRetry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PendingMeetingRetry")
            .field("session_id", &self.session_id)
            .field("title", &self.title)
            .field("samples", &self.mixed_16k.len())
            .finish()
    }
}

/// Coordinates active meeting capture session state, stopwatch, bookmarks, and live notes.
#[derive(Debug)]
pub struct MeetingRecorderState {
    pub phase: Option<MeetingPhase>,
    pub session_id: Option<String>,
    pub title: Option<String>,
    pub app_name: Option<String>,
    pub tracked_process_hint: Option<String>,
    pub observed_tracked_app_audio: bool,
    pub started_at_iso: Option<String>,
    pub event_id: Option<String>,
    pub detect_url: Option<String>,
    pub system_audio_enabled: bool,
    pub paused: bool,
    pub paused_media: bool,
    pub accumulated_active_secs: f64,
    pub resumed_at: Option<Instant>,
    pub notes: String,
    pub bookmarks: Vec<MeetingBookmark>,
    pub utterances: Vec<MeetingUtterance>,
    pub mic_uid: Option<String>,
    pub mic_name: Option<String>,
    pub error_message: Option<String>,
    pub pending_retry: Option<PendingMeetingRetry>,
    pub cancel_requested: bool,
    pub auto_stop_at: Option<chrono::DateTime<chrono::Utc>>,
    pub auto_stop_reason: Option<String>,
    pub last_auto_stopped: Option<(std::time::Instant, String, String)>,
    pub auto_started: bool,
    pub suppress_auto_stop: bool,
    pub processing_stages: Vec<ProcessingStage>,
    pub saved_meeting_id: Option<String>,
    pub saved_folder_id: Option<String>,
    pub saved_folder_name: Option<String>,
    pub saved_filed_reason: Option<String>,
    pub saved_folders: Vec<SavedFolderSummary>,
    pub saved_filing_dismissed: bool,
    pub last_audio_health_alert: Option<String>,
}

impl Default for MeetingRecorderState {
    fn default() -> Self {
        Self {
            phase: None,
            session_id: None,
            title: None,
            app_name: None,
            tracked_process_hint: None,
            observed_tracked_app_audio: false,
            started_at_iso: None,
            event_id: None,
            detect_url: None,
            system_audio_enabled: true,
            paused: false,
            paused_media: false,
            accumulated_active_secs: 0.0,
            resumed_at: None,
            notes: String::new(),
            bookmarks: Vec::new(),
            utterances: Vec::new(),
            mic_uid: None,
            mic_name: None,
            error_message: None,
            pending_retry: None,
            cancel_requested: false,
            auto_stop_at: None,
            auto_stop_reason: None,
            last_auto_stopped: None,
            auto_started: false,
            suppress_auto_stop: false,
            processing_stages: Vec::new(),
            saved_meeting_id: None,
            saved_folder_id: None,
            saved_folder_name: None,
            saved_filed_reason: None,
            saved_folders: Vec::new(),
            saved_filing_dismissed: false,
            last_audio_health_alert: None,
        }
    }
}

impl MeetingRecorderState {
    pub fn is_recording(&self) -> bool {
        matches!(self.phase, Some(MeetingPhase::Recording))
    }

    pub fn is_active_or_starting(&self) -> bool {
        matches!(
            self.phase,
            Some(MeetingPhase::Starting | MeetingPhase::Recording | MeetingPhase::Processing)
        )
    }

    pub fn clear_error(&mut self) {
        self.pending_retry = None;
        self.error_message = None;
        self.phase = None;
        self.session_id = None;
        self.tracked_process_hint = None;
        self.observed_tracked_app_audio = false;
        self.cancel_requested = false;
        self.auto_stop_at = None;
        self.auto_stop_reason = None;
        self.auto_started = false;
        self.suppress_auto_stop = false;
        self.last_audio_health_alert = None;
    }

    /// Resets session state back to idle while keeping `last_auto_stopped` so a quick resume can
    /// emit `meeting_resumed_after_auto_stop`.
    pub fn reset_to_idle(&mut self) {
        let last_auto_stopped = self.last_auto_stopped.take();
        *self = Self {
            last_auto_stopped,
            ..Self::default()
        };
    }

    pub fn start_session(
        &mut self,
        title: String,
        app_name: Option<String>,
        event_id: Option<String>,
        detect_url: Option<String>,
        room_mode: bool,
    ) -> String {
        let id = uuid::Uuid::new_v4().to_string();
        self.phase = Some(MeetingPhase::Recording);
        self.session_id = Some(id.clone());
        self.title = Some(title);
        self.app_name = app_name;
        self.tracked_process_hint = None;
        self.observed_tracked_app_audio = false;
        self.started_at_iso = Some(chrono::Utc::now().to_rfc3339());
        self.event_id = event_id;
        self.detect_url = detect_url;
        self.system_audio_enabled = !room_mode;
        self.paused = false;
        self.accumulated_active_secs = 0.0;
        self.resumed_at = Some(Instant::now());
        self.notes.clear();
        self.bookmarks.clear();
        self.utterances.clear();
        self.error_message = None;
        self.pending_retry = None;
        self.cancel_requested = false;
        self.auto_stop_at = None;
        self.auto_stop_reason = None;
        self.auto_started = false;
        self.suppress_auto_stop = false;
        self.processing_stages.clear();
        self.saved_meeting_id = None;
        self.saved_folder_id = None;
        self.saved_folder_name = None;
        self.saved_filed_reason = None;
        self.saved_folders.clear();
        self.saved_filing_dismissed = false;
        self.last_audio_health_alert = None;
        id
    }

    pub fn set_processing_stage(&mut self, active_index: usize) {
        let labels = [
            "Finalizing audio",
            "Transcribing conversation",
            "Generating notes & action items",
        ];
        self.processing_stages = labels
            .iter()
            .enumerate()
            .map(|(i, lbl)| ProcessingStage {
                title: (*lbl).to_string(),
                state: if i < active_index {
                    "complete".to_string()
                } else if i == active_index {
                    "active".to_string()
                } else {
                    "pending".to_string()
                },
            })
            .collect();
    }

    pub fn active_seconds(&self) -> f64 {
        let running = match (self.paused, self.resumed_at) {
            (false, Some(t)) => t.elapsed().as_secs_f64(),
            _ => 0.0,
        };
        self.accumulated_active_secs + running
    }

    pub fn toggle_pause(&mut self) -> bool {
        if !self.is_recording() {
            return false;
        }
        if self.paused {
            self.paused = false;
            self.resumed_at = Some(Instant::now());
        } else {
            if let Some(t) = self.resumed_at.take() {
                self.accumulated_active_secs += t.elapsed().as_secs_f64();
            }
            self.paused = true;
        }
        true
    }

    pub fn add_bookmark(&mut self, label: Option<String>) {
        let secs = self.active_seconds();
        let lbl = label.unwrap_or_else(|| format!("Moment {}", self.bookmarks.len() + 1));
        self.bookmarks.push(MeetingBookmark {
            label: lbl,
            seconds: secs,
        });
    }

    pub fn update_notes(&mut self, session: Option<&str>, text: String) -> bool {
        if !self.is_recording() {
            return false;
        }
        if let Some(s) = session {
            if self.started_at_iso.as_deref() != Some(s) {
                return false;
            }
        }
        self.notes = text;
        true
    }

    pub fn snapshot(&self, available_mics: Vec<MicSummary>) -> Option<LiveMeetingSnapshot> {
        let phase = self.phase?;
        let active = self.active_seconds();
        let clock_started = if phase == MeetingPhase::Recording && !self.paused {
            Some((chrono::Utc::now() - chrono::Duration::milliseconds((active * 1000.0) as i64)).to_rfc3339())
        } else {
            None
        };
        Some(LiveMeetingSnapshot {
            phase: phase.wire().to_string(),
            meeting_id: self.session_id.clone().or_else(|| self.saved_meeting_id.clone()),
            title: self.title.clone(),
            app_name: self.app_name.clone(),
            started_at: self.started_at_iso.clone(),
            status: None,
            // Only a real problem is shown; a healthy capture says nothing.
            audio_health: None,
            error: self.error_message.clone(),
            mic_name: self.mic_name.clone(),
            system_audio: Some(self.system_audio_enabled),
            notes: Some(self.notes.clone()),
            processing: if self.processing_stages.is_empty() {
                None
            } else {
                Some(self.processing_stages.clone())
            },
            paused: self.paused,
            active_seconds: Some(active),
            clock_started_at: clock_started,
            event_id: self.event_id.clone(),
            can_start_room_mode: matches!(phase, MeetingPhase::Detecting),
            mics: Some(available_mics),
            mic_uid: self.mic_uid.clone(),
            active_mic_uid: self.mic_uid.clone(),
            detect_url: self.detect_url.clone(),
            auto_stop_at: self.auto_stop_at.map(|t| t.to_rfc3339()),
            auto_stop_reason: self.auto_stop_reason.clone(),
            saved_meeting_id: self.saved_meeting_id.clone(),
            saved_folder_id: self.saved_folder_id.clone(),
            saved_folder_name: self.saved_folder_name.clone(),
            saved_filed_reason: self.saved_filed_reason.clone(),
            saved_folders: if matches!(phase, MeetingPhase::Saved) {
                Some(self.saved_folders.clone())
            } else {
                None
            },
            saved_filing_dismissed: if matches!(phase, MeetingPhase::Saved) {
                Some(self.saved_filing_dismissed)
            } else {
                None
            },
            ai_engine_id: None,
            ai_engine_label: None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn companion_sizes_match_mac_geometry() {
        assert_eq!(CompanionMode::Dock.size_dip(), (264, 44));
        assert_eq!(CompanionMode::from_wire("dock-open"), Some(CompanionMode::Dock));
        assert_eq!(CompanionMode::Detect.size_dip(), (340, 96));
        assert_eq!(CompanionMode::Panel.size_dip(), (280, 220));
    }

    #[test]
    fn stopwatch_pauses_and_bookmarks_track_session() {
        let mut st = MeetingRecorderState::default();
        let _id = st.start_session("Sync".into(), Some("Zoom".into()), None, None, false);
        assert!(st.is_recording());
        st.add_bookmark(None);
        assert_eq!(st.bookmarks.len(), 1);
        assert!(st.toggle_pause());
        assert!(st.paused);

        st.phase = Some(MeetingPhase::Starting);
        assert!(!st.is_recording());
        assert!(st.is_active_or_starting());
    }
}
