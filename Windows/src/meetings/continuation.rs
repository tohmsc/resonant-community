//! Seamless meeting continuation: interrupted marker persistence, candidate matching,
//! WAV segment concatenation, and transcript/speaker merging.
//!
//! Mirrors `Sources/Resonant/Features/Meetings/MeetingContinuationSupport.swift`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use serde::{Deserialize, Serialize};
use url::Url;
use uuid::Uuid;

use crate::db::{ActionItem, MeetingRecord, Person};
use crate::meetings::{format_citation, parse_transcript_markdown, MeetingBookmark, MeetingTranscriptLine};
use crate::paths::atomic_write;

pub const INTERRUPTED_WINDOW_SECS: i64 = 30 * 60;
pub const CALENDAR_OR_URL_WINDOW_SECS: i64 = 4 * 3600;
pub const AD_HOC_URL_WINDOW_SECS: i64 = 60 * 60;
pub const SAME_APP_REJOIN_WINDOW_SECS: i64 = 15 * 60;
pub const AUTO_STOP_STRONG_REJOIN_WINDOW_SECS: i64 = 5 * 60;
pub const RECENT_CONTINUABLE_MAX_AGE_SECS: i64 = 2 * 3600;
const SCHEDULED_OCCURRENCE_TOLERANCE_SECS: i64 = 15 * 60;
const UNKEYED_OCCURRENCE_TOLERANCE_SECS: i64 = 4 * 3600;

/// Snapshot of a completed or interrupted meeting used to seamlessly resume
/// recording into the exact same `MeetingRecord` and archive files.
#[derive(Debug, Clone)]
pub struct MeetingContinuationSeed {
    pub meeting_id: String,
    pub original_started_at: String,
    pub prior_ended_at: Option<String>,
    pub prior_recorded_seconds: f64,
    pub prior_audio_duration_seconds: Option<f64>,
    pub prior_transcript_lines: Vec<MeetingTranscriptLine>,
    pub prior_refined_transcript_md: Option<String>,
    pub prior_speaker_aliases: HashMap<String, String>,
    pub prior_audio_path: Option<PathBuf>,
    pub prior_user_notes: String,
    pub prior_post_meeting_notes: Option<String>,
    pub prior_bookmarks: Vec<MeetingBookmark>,
    pub prior_action_items: Vec<ActionItem>,
    pub prior_title: String,
    pub prior_app_name: Option<String>,
    pub prior_conferencing_url: Option<String>,
    pub prior_calendar_event_id: Option<String>,
    pub prior_scheduled_start: Option<String>,
    pub prior_scheduled_end: Option<String>,
    pub prior_organizer: Option<String>,
    pub prior_calendar_name: Option<String>,
    pub prior_location: Option<String>,
    pub prior_calendar_account: Option<String>,
    pub prior_is_recurring: bool,
    pub prior_people: Vec<Person>,
    pub prior_folder_id: Option<String>,
    pub prior_pinned: bool,
    pub prior_template_id: Option<String>,
    pub prior_tags: Vec<String>,
    pub prior_summary: Option<String>,
    pub prior_enhanced_notes: Option<String>,
    pub prior_enhanced_notes_engine: Option<String>,
    pub prior_screen_scenes: Vec<crate::meetings::screen_context::MeetingScreenScene>,
}

impl MeetingContinuationSeed {
    pub fn from_record(rec: &MeetingRecord) -> Self {
        let prior_audio_path = rec
            .audio_path
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .filter(|p| p.exists());
        let prior_audio_duration_seconds = prior_audio_path.as_deref().and_then(wav_duration_seconds);
        let empty_aliases = HashMap::new();
        let prior_transcript_lines = rec
            .transcript_md
            .as_deref()
            .map(|md| parse_transcript_markdown(md, &empty_aliases))
            .unwrap_or_default();
        let prior_bookmarks = rec
            .bookmarks
            .iter()
            .map(|b| MeetingBookmark {
                label: b.label.clone(),
                seconds: b.seconds,
            })
            .collect();

        Self {
            meeting_id: rec.id.clone(),
            original_started_at: rec.started_at.clone(),
            prior_ended_at: rec.ended_at.clone(),
            prior_recorded_seconds: rec.duration_seconds.max(0.0),
            prior_audio_duration_seconds,
            prior_transcript_lines,
            prior_refined_transcript_md: rec.refined_transcript_md.clone(),
            prior_speaker_aliases: rec.speaker_aliases.clone(),
            prior_audio_path,
            prior_user_notes: rec.user_notes.clone().unwrap_or_default(),
            prior_post_meeting_notes: rec.post_meeting_notes.clone(),
            prior_bookmarks,
            prior_action_items: rec.action_items.clone(),
            prior_title: rec.title.clone(),
            prior_app_name: rec.app_name.clone(),
            prior_conferencing_url: rec.conferencing_url.clone(),
            prior_calendar_event_id: rec.calendar_event_id.clone(),
            prior_scheduled_start: rec.scheduled_start.clone(),
            prior_scheduled_end: rec.scheduled_end.clone(),
            prior_organizer: rec.organizer.clone(),
            prior_calendar_name: rec.calendar_name.clone(),
            prior_location: rec.location.clone(),
            prior_calendar_account: rec.calendar_account.clone(),
            prior_is_recurring: rec.is_recurring,
            prior_people: rec.people.clone(),
            prior_folder_id: rec.folder_id.clone(),
            prior_pinned: rec.pinned,
            prior_template_id: rec.template_id.clone(),
            prior_tags: rec.tags.clone(),
            prior_summary: rec.summary.clone(),
            prior_enhanced_notes: rec.enhanced_notes.clone(),
            prior_enhanced_notes_engine: rec.enhanced_notes_engine.clone(),
            prior_screen_scenes: rec.screen_scenes.clone(),
        }
    }

    /// Prior screen scenes followed by the continued session's scenes, shifted onto the
    /// combined timeline the same way continued transcript lines are.
    pub fn merged_screen_scenes(
        &self,
        new_scenes: &[crate::meetings::screen_context::MeetingScreenScene],
    ) -> Vec<crate::meetings::screen_context::MeetingScreenScene> {
        let offset = self.effective_base_offset_seconds();
        let mut out = self.prior_screen_scenes.clone();
        out.extend(new_scenes.iter().cloned().map(|mut scene| {
            scene.started_at_seconds += offset;
            scene.ended_at_seconds += offset;
            scene
        }));
        out
    }

    pub fn effective_base_offset_seconds(&self) -> f64 {
        if let Some(d) = self.prior_audio_duration_seconds {
            if d > 0.0 {
                return d;
            }
        }
        self.prior_recorded_seconds.max(0.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InterruptedMeetingMarker {
    pub meeting_id: String,
    pub ended_at: String,
}

/// Persists the most recently interrupted meeting ID across app restarts or
/// shutdowns so Windows can offer 1-click / automatic continuation on launch.
pub enum InterruptedMeetingMarkerStore {}

impl InterruptedMeetingMarkerStore {
    pub fn save(path: &Path, meeting_id: &str, ended_at: DateTime<Utc>) -> Result<()> {
        let marker = InterruptedMeetingMarker {
            meeting_id: meeting_id.trim().to_string(),
            ended_at: ended_at.to_rfc3339(),
        };
        let bytes = serde_json::to_vec(&marker)?;
        atomic_write(path, &bytes).context("write interrupted_meeting marker")?;
        Ok(())
    }

    pub fn load_valid(path: &Path, now: DateTime<Utc>) -> Option<InterruptedMeetingMarker> {
        let raw = fs::read_to_string(path).ok()?;
        let marker: InterruptedMeetingMarker = match serde_json::from_str(&raw) {
            Ok(m) => m,
            Err(_) => {
                Self::clear(path);
                return None;
            }
        };
        if marker.meeting_id.trim().is_empty() {
            Self::clear(path);
            return None;
        }
        let Ok(ended) = DateTime::parse_from_rfc3339(&marker.ended_at) else {
            Self::clear(path);
            return None;
        };
        let age_secs = (now - ended.with_timezone(&Utc)).num_seconds();
        if !(-60..=INTERRUPTED_WINDOW_SECS).contains(&age_secs) {
            Self::clear(path);
            return None;
        }
        Some(marker)
    }

    pub fn clear(path: &Path) {
        let _ = fs::remove_file(path);
    }

    pub fn clear_if_matching(path: &Path, meeting_id: &str) {
        if let Ok(raw) = fs::read_to_string(path) {
            if let Ok(marker) = serde_json::from_str::<InterruptedMeetingMarker>(&raw) {
                if marker.meeting_id == meeting_id.trim() {
                    Self::clear(path);
                }
            }
        }
    }
}

/// Normalizes a conferencing URL for lifecycle / continuation matching, stripping
/// ephemeral query params and trailing slashes while preserving meeting room identifiers.
pub fn normalize_lifecycle_url(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    let with_scheme = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let parsed = Url::parse(&with_scheme).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    if !host.contains('.') {
        return None;
    }

    let trimmed_path = parsed.path().trim_matches('/');
    if (host == "zoom.us" || host.ends_with(".zoom.us"))
        && trimmed_path
            .split('/')
            .any(|seg| seg.eq_ignore_ascii_case("j") || seg.eq_ignore_ascii_case("wc"))
    {
        if let Some(meeting_id) = normalized_zoom_meeting_id(trimmed_path) {
            return Some(format!("https://zoom.us/meeting/{meeting_id}"));
        }
    }

    let path_str = if trimmed_path.is_empty() {
        String::new()
    } else if host == "meet.google.com" {
        format!("/{}", trimmed_path.to_ascii_lowercase())
    } else {
        format!("/{trimmed_path}")
    };

    const SIGNIFICANT_KEYS: &[&str] = &["pwd", "meeting_id", "confno", "room", "room_id", "id"];
    let mut kept_params: BTreeMap<String, String> = BTreeMap::new();
    for (k, v) in parsed.query_pairs() {
        let key_lower = k.to_ascii_lowercase();
        if SIGNIFICANT_KEYS.contains(&key_lower.as_str()) {
            let val = v.trim();
            if !val.is_empty() {
                kept_params.insert(key_lower, val.to_string());
            }
        }
    }

    let mut out = format!("https://{host}{path_str}");
    if !kept_params.is_empty() {
        let qs = kept_params
            .into_iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("&");
        out.push('?');
        out.push_str(&qs);
    }
    Some(out)
}

fn normalized_zoom_meeting_id(path: &str) -> Option<String> {
    let segments: Vec<&str> = path.split('/').collect();
    for (idx, seg) in segments.iter().enumerate() {
        if seg.eq_ignore_ascii_case("j") || seg.eq_ignore_ascii_case("wc") {
            for cand in &segments[idx + 1..] {
                if cand.len() >= 9 && cand.chars().all(|c| c.is_ascii_digit()) {
                    return Some((*cand).to_string());
                }
            }
        }
    }
    None
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MatchStrength {
    Strong,
    Rejoin,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ContinuationMatch {
    pub entry_id: String,
    pub title: String,
    pub strength: MatchStrength,
    pub ended_at: DateTime<Utc>,
    pub is_interrupted: bool,
}

#[derive(Debug, Clone)]
pub struct ContinuationCandidate {
    pub id: String,
    pub title: String,
    pub started_at: DateTime<Utc>,
    pub ended_at: Option<DateTime<Utc>>,
    pub scheduled_start: Option<DateTime<Utc>>,
    pub scheduled_end: Option<DateTime<Utc>>,
    pub calendar_event_id: Option<String>,
    pub conferencing_url: Option<String>,
    pub app_name: Option<String>,
    pub active_jsonl_path: Option<String>,
}

impl ContinuationCandidate {
    pub fn from_record(rec: &MeetingRecord) -> Option<Self> {
        let started_at = parse_utc(&rec.started_at)?;
        let title = {
            let trimmed = rec.title.trim();
            if trimmed.is_empty() {
                "Untitled meeting".to_string()
            } else {
                trimmed.to_string()
            }
        };
        let app_name = trimmed_non_empty(rec.app_name.as_deref());
        let conferencing_url = trimmed_non_empty(rec.conferencing_url.as_deref())
            .or_else(|| infer_google_meet_url_from_title(app_name.as_deref(), &rec.title));
        Some(Self {
            id: rec.id.clone(),
            title,
            started_at,
            ended_at: rec.ended_at.as_deref().and_then(parse_utc),
            scheduled_start: rec.scheduled_start.as_deref().and_then(parse_utc),
            scheduled_end: rec.scheduled_end.as_deref().and_then(parse_utc),
            calendar_event_id: trimmed_non_empty(rec.calendar_event_id.as_deref()),
            conferencing_url,
            app_name,
            active_jsonl_path: trimmed_non_empty(rec.active_jsonl_path.as_deref()),
        })
    }

    pub fn reference_end(&self) -> DateTime<Utc> {
        self.ended_at.unwrap_or(self.started_at)
    }

    pub fn is_eligible(&self) -> bool {
        self.active_jsonl_path.is_none()
    }
}

#[derive(Debug, Clone)]
pub struct ContinuationTarget {
    pub calendar_event_id: Option<String>,
    pub scheduled_start: Option<DateTime<Utc>>,
    pub conferencing_url: Option<String>,
    pub detected_app_name: Option<String>,
    pub interrupted_meeting_id: Option<String>,
    pub last_auto_stopped_meeting_id: Option<String>,
    pub now: DateTime<Utc>,
}

pub enum MeetingContinuationMatcher {}

impl MeetingContinuationMatcher {
    pub fn match_target(
        target: &ContinuationTarget,
        candidates: &[ContinuationCandidate],
    ) -> Option<ContinuationMatch> {
        let eligible = sorted_eligible_candidates(candidates);
        if eligible.is_empty() {
            return None;
        }

        let target_event_id = trimmed_non_empty(target.calendar_event_id.as_deref());
        let target_normalized_url = normalize_lifecycle_url(target.conferencing_url.as_deref());
        let target_app_name = trimmed_non_empty(target.detected_app_name.as_deref());

        // Tier 1: Calendar event + occurrence match
        if let Some(ref target_eid) = target_event_id {
            for cand in &eligible {
                let Some(ref cand_eid) = cand.calendar_event_id else {
                    continue;
                };
                if !same_calendar_event_id(cand_eid, target_eid) {
                    continue;
                }
                if !matches_scheduled_occurrence(
                    cand.scheduled_start,
                    cand.started_at,
                    target.scheduled_start,
                ) {
                    continue;
                }
                if has_conflicting_url(cand, target_normalized_url.as_deref()) {
                    continue;
                }
                let age = (target.now - cand.reference_end()).num_seconds();
                let scheduled_grace_end =
                    cand.scheduled_end.unwrap_or(cand.started_at) + ChronoDuration::seconds(3600);
                if age <= CALENDAR_OR_URL_WINDOW_SECS || target.now <= scheduled_grace_end {
                    return Some(ContinuationMatch {
                        entry_id: cand.id.clone(),
                        title: cand.title.clone(),
                        strength: MatchStrength::Strong,
                        ended_at: cand.reference_end(),
                        is_interrupted: target
                            .interrupted_meeting_id
                            .as_deref()
                            .is_some_and(|id| id == cand.id),
                    });
                }
            }
        }

        // Tier 2: Normalized conferencing URL match
        if let Some(ref target_url) = target_normalized_url {
            for cand in &eligible {
                if has_conflicting_calendar(cand, target_event_id.as_deref(), target.scheduled_start)
                {
                    continue;
                }
                let Some(cand_url) = candidate_normalized_url(cand)
                else {
                    continue;
                };
                if &cand_url != target_url {
                    continue;
                }
                let is_calendar_backed =
                    target_event_id.is_some() || cand.calendar_event_id.is_some();
                let url_window = if is_calendar_backed {
                    CALENDAR_OR_URL_WINDOW_SECS
                } else {
                    AD_HOC_URL_WINDOW_SECS
                };
                if (target.now - cand.reference_end()).num_seconds() <= url_window {
                    return Some(ContinuationMatch {
                        entry_id: cand.id.clone(),
                        title: cand.title.clone(),
                        strength: MatchStrength::Strong,
                        ended_at: cand.reference_end(),
                        is_interrupted: target
                            .interrupted_meeting_id
                            .as_deref()
                            .is_some_and(|id| id == cand.id),
                    });
                }
            }
        }

        // Tier 3: Recently interrupted meeting (quit / crash recovery)
        if let Some(ref interrupted_id) = target.interrupted_meeting_id {
            for cand in &eligible {
                if &cand.id != interrupted_id {
                    continue;
                }
                if has_conflicting_calendar(cand, target_event_id.as_deref(), target.scheduled_start)
                    || has_conflicting_url(cand, target_normalized_url.as_deref())
                    || has_conflicting_app(cand, target_app_name.as_deref())
                {
                    continue;
                }
                if is_ambiguous_google_meet_candidate(cand, target_normalized_url.as_deref()) {
                    continue;
                }
                if (target.now - cand.reference_end()).num_seconds() <= INTERRUPTED_WINDOW_SECS {
                    return Some(ContinuationMatch {
                        entry_id: cand.id.clone(),
                        title: cand.title.clone(),
                        strength: MatchStrength::Strong,
                        ended_at: cand.reference_end(),
                        is_interrupted: true,
                    });
                }
            }
        }

        // Tier 4: Recent same-app rejoin
        if let Some(ref target_app) = target_app_name {
            for cand in &eligible {
                let Some(ref cand_app) = cand.app_name else {
                    continue;
                };
                if !cand_app.eq_ignore_ascii_case(target_app) {
                    continue;
                }
                if has_conflicting_calendar(cand, target_event_id.as_deref(), target.scheduled_start)
                    || has_conflicting_url(cand, target_normalized_url.as_deref())
                    || is_ambiguous_google_meet_candidate(cand, target_normalized_url.as_deref())
                {
                    continue;
                }
                let age = (target.now - cand.reference_end()).num_seconds();
                if age <= SAME_APP_REJOIN_WINDOW_SECS {
                    let is_strong_auto_stop_rejoin = target_normalized_url.is_none()
                        && target
                            .last_auto_stopped_meeting_id
                            .as_deref()
                            .is_some_and(|id| id == cand.id)
                        && age <= AUTO_STOP_STRONG_REJOIN_WINDOW_SECS;
                    return Some(ContinuationMatch {
                        entry_id: cand.id.clone(),
                        title: cand.title.clone(),
                        strength: if is_strong_auto_stop_rejoin {
                            MatchStrength::Strong
                        } else {
                            MatchStrength::Rejoin
                        },
                        ended_at: cand.reference_end(),
                        is_interrupted: target
                            .interrupted_meeting_id
                            .as_deref()
                            .is_some_and(|id| id == cand.id),
                    });
                }
            }
        }

        None
    }

    pub fn most_recent_continuable(
        candidates: &[ContinuationCandidate],
        interrupted_meeting_id: Option<&str>,
        now: DateTime<Utc>,
        max_age_secs: i64,
    ) -> Option<ContinuationMatch> {
        let eligible = sorted_eligible_candidates(candidates);
        if let Some(interrupted_id) = interrupted_meeting_id {
            if let Some(interrupted) = eligible.iter().find(|c| c.id == interrupted_id) {
                if (now - interrupted.reference_end()).num_seconds() <= INTERRUPTED_WINDOW_SECS {
                    return Some(ContinuationMatch {
                        entry_id: interrupted.id.clone(),
                        title: interrupted.title.clone(),
                        strength: MatchStrength::Strong,
                        ended_at: interrupted.reference_end(),
                        is_interrupted: true,
                    });
                }
            }
        }
        let recent = eligible
            .into_iter()
            .find(|c| (now - c.reference_end()).num_seconds() <= max_age_secs)?;
        let ended_at = recent.reference_end();
        Some(ContinuationMatch {
            entry_id: recent.id,
            title: recent.title,
            strength: MatchStrength::Rejoin,
            ended_at,
            is_interrupted: false,
        })
    }

    pub fn recorded_meeting_id_for_event(
        event_id: &str,
        event_start: Option<DateTime<Utc>>,
        candidates: &[ContinuationCandidate],
    ) -> Option<String> {
        let target_eid = trimmed_non_empty(Some(event_id))?;
        let eligible = sorted_eligible_candidates(candidates);
        eligible
            .into_iter()
            .find(|cand| {
                let Some(ref cand_eid) = cand.calendar_event_id else {
                    return false;
                };
                if !same_calendar_event_id(cand_eid, &target_eid) {
                    return false;
                }
                matches_scheduled_occurrence(cand.scheduled_start, cand.started_at, event_start)
            })
            .map(|c| c.id)
    }
}

pub fn matches_scheduled_occurrence(
    candidate_scheduled_start: Option<DateTime<Utc>>,
    candidate_started_at: DateTime<Utc>,
    target_scheduled_start: Option<DateTime<Utc>>,
) -> bool {
    let Some(target_start) = target_scheduled_start else {
        return true;
    };
    if let Some(cand_sched) = candidate_scheduled_start {
        return (cand_sched - target_start).num_seconds().abs()
            <= SCHEDULED_OCCURRENCE_TOLERANCE_SECS;
    }
    (candidate_started_at - target_start).num_seconds().abs()
        <= UNKEYED_OCCURRENCE_TOLERANCE_SECS
}

fn sorted_eligible_candidates(candidates: &[ContinuationCandidate]) -> Vec<ContinuationCandidate> {
    let mut eligible: Vec<ContinuationCandidate> =
        candidates.iter().filter(|c| c.is_eligible()).cloned().collect();
    eligible.sort_by(|lhs, rhs| {
        rhs.reference_end()
            .cmp(&lhs.reference_end())
            .then_with(|| rhs.started_at.cmp(&lhs.started_at))
            .then_with(|| lhs.id.cmp(&rhs.id))
    });
    eligible
}

fn has_conflicting_calendar(
    cand: &ContinuationCandidate,
    target_event_id: Option<&str>,
    target_scheduled_start: Option<DateTime<Utc>>,
) -> bool {
    let (Some(target_eid), Some(cand_eid)) = (target_event_id, cand.calendar_event_id.as_deref())
    else {
        return false;
    };
    if !same_calendar_event_id(cand_eid, target_eid) {
        return true;
    }
    !matches_scheduled_occurrence(cand.scheduled_start, cand.started_at, target_scheduled_start)
}

fn canonical_calendar_event_key(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some((prefix, suffix)) = trimmed.rsplit_once('@') {
        if !suffix.is_empty() && suffix.chars().all(|c| c.is_ascii_digit()) {
            return prefix;
        }
    }
    if let Some((prefix, suffix)) = trimmed.rsplit_once('#') {
        if !suffix.is_empty() && suffix.chars().all(|c| c.is_ascii_digit()) {
            return prefix;
        }
    }
    trimmed
}

fn same_calendar_event_id(lhs: &str, rhs: &str) -> bool {
    lhs.trim().eq_ignore_ascii_case(rhs.trim())
        || canonical_calendar_event_key(lhs)
            .eq_ignore_ascii_case(canonical_calendar_event_key(rhs))
}

fn infer_google_meet_url_from_title(app_name: Option<&str>, title: &str) -> Option<String> {
    app_name
        .is_some_and(|a| a.trim().eq_ignore_ascii_case("Google Meet"))
        .then(|| {
            crate::meetings::detector::extract_google_meet_code(&title.to_ascii_lowercase())
                .map(|code| format!("https://meet.google.com/{code}"))
        })
        .flatten()
}

fn candidate_normalized_url(cand: &ContinuationCandidate) -> Option<String> {
    normalize_lifecycle_url(cand.conferencing_url.as_deref())
        .or_else(|| infer_google_meet_url_from_title(cand.app_name.as_deref(), &cand.title))
}

fn is_ambiguous_google_meet_candidate(
    cand: &ContinuationCandidate,
    target_normalized_url: Option<&str>,
) -> bool {
    target_normalized_url.is_some()
        && candidate_normalized_url(cand).is_none()
        && cand
            .app_name
            .as_deref()
            .is_some_and(|a| a.trim().eq_ignore_ascii_case("Google Meet"))
}

fn has_conflicting_url(cand: &ContinuationCandidate, target_normalized_url: Option<&str>) -> bool {
    let (Some(target_url), Some(cand_url)) = (target_normalized_url, candidate_normalized_url(cand))
    else {
        return false;
    };
    cand_url != target_url
}

fn has_conflicting_app(cand: &ContinuationCandidate, target_app_name: Option<&str>) -> bool {
    let (Some(target_app), Some(cand_app)) = (target_app_name, cand.app_name.as_deref()) else {
        return false;
    };
    !cand_app.eq_ignore_ascii_case(target_app)
}

fn trimmed_non_empty(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

pub fn parse_utc(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw.trim())
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

/// Computes the duration of an existing WAV file in seconds.
pub fn wav_duration_seconds(path: &Path) -> Option<f64> {
    let reader = hound::WavReader::open(path).ok()?;
    let spec = reader.spec();
    let channels = u64::from(spec.channels.max(1));
    let sr = u64::from(spec.sample_rate.max(1));
    let total_samples = u64::from(reader.len());
    let frames = total_samples / channels;
    Some(frames as f64 / sr as f64)
}

/// Appends `new_segment_wav` onto `prior_wav` by streaming both into a temp WAV and replacing `prior_wav`.
/// Removes `new_segment_wav` once merged.
pub fn merge_stereo_wav_segments(prior_wav: &Path, new_segment_wav: &Path) -> Result<PathBuf> {
    if !prior_wav.exists() {
        return Ok(new_segment_wav.to_path_buf());
    }
    if !new_segment_wav.exists() {
        return Ok(prior_wav.to_path_buf());
    }

    let mut prior_reader = hound::WavReader::open(prior_wav)
        .with_context(|| format!("open prior WAV {}", prior_wav.display()))?;
    let mut new_reader = hound::WavReader::open(new_segment_wav)
        .with_context(|| format!("open new segment WAV {}", new_segment_wav.display()))?;

    let prior_spec = prior_reader.spec();
    let new_spec = new_reader.spec();
    let out_spec = hound::WavSpec {
        channels: 2,
        sample_rate: prior_spec.sample_rate.max(1),
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };

    let parent = prior_wav.parent().unwrap_or_else(|| Path::new("."));
    let stem = prior_wav
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("meeting");
    let tmp_path = parent.join(format!(".{stem}.merge.{}.wav", Uuid::new_v4().simple()));

    let write_res = (|| -> Result<()> {
        let mut writer = hound::WavWriter::create(&tmp_path, out_spec)
            .with_context(|| format!("create merged WAV {}", tmp_path.display()))?;
        stream_wav_into_stereo_i16(&mut prior_reader, prior_spec, out_spec.sample_rate, &mut writer)?;
        stream_wav_into_stereo_i16(&mut new_reader, new_spec, out_spec.sample_rate, &mut writer)?;
        writer.finalize()?;
        Ok(())
    })();

    drop(prior_reader);
    drop(new_reader);

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    if let Err(_rename_err) = fs::rename(&tmp_path, prior_wav) {
        let _ = fs::remove_file(prior_wav);
        if let Err(err2) = fs::rename(&tmp_path, prior_wav) {
            let _ = fs::remove_file(&tmp_path);
            return Err(err2.into());
        }
    }
    let _ = fs::remove_file(new_segment_wav);
    Ok(prior_wav.to_path_buf())
}

fn stream_wav_into_stereo_i16<R: std::io::Read, W: std::io::Write + std::io::Seek>(
    reader: &mut hound::WavReader<R>,
    spec: hound::WavSpec,
    target_sr: u32,
    writer: &mut hound::WavWriter<W>,
) -> Result<()> {
    let ch = usize::from(spec.channels.max(1));
    let mut frames_lr: Vec<(i16, i16)> = Vec::new();
    match (spec.sample_format, spec.bits_per_sample) {
        (hound::SampleFormat::Float, _) => {
            let samples: Vec<f32> = reader.samples::<f32>().filter_map(Result::ok).collect();
            for frame in samples.chunks(ch) {
                let l = f32_to_i16(frame[0]);
                let r = if ch >= 2 { f32_to_i16(frame[1]) } else { l };
                frames_lr.push((l, r));
            }
        }
        (hound::SampleFormat::Int, 16) => {
            let samples: Vec<i16> = reader.samples::<i16>().filter_map(Result::ok).collect();
            for frame in samples.chunks(ch) {
                let l = frame[0];
                let r = if ch >= 2 { frame[1] } else { l };
                frames_lr.push((l, r));
            }
        }
        (hound::SampleFormat::Int, bits) => {
            let shift = bits.saturating_sub(16);
            let samples: Vec<i32> = reader.samples::<i32>().filter_map(Result::ok).collect();
            for frame in samples.chunks(ch) {
                let l = (frame[0] >> shift).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
                let r = if ch >= 2 {
                    (frame[1] >> shift).clamp(i16::MIN as i32, i16::MAX as i32) as i16
                } else {
                    l
                };
                frames_lr.push((l, r));
            }
        }
    }

    if spec.sample_rate == target_sr || spec.sample_rate == 0 || frames_lr.is_empty() {
        for (l, r) in frames_lr {
            writer.write_sample(l)?;
            writer.write_sample(r)?;
        }
        return Ok(());
    }

    let ratio = spec.sample_rate as f64 / target_sr as f64;
    let out_len = ((frames_lr.len() as f64) / ratio).round().max(1.0) as usize;
    for i in 0..out_len {
        let src_pos = (i as f64) * ratio;
        let idx = (src_pos.floor() as usize).min(frames_lr.len() - 1);
        let next = (idx + 1).min(frames_lr.len() - 1);
        let frac = src_pos - idx as f64;
        let l = (frames_lr[idx].0 as f64 * (1.0 - frac) + frames_lr[next].0 as f64 * frac)
            .round()
            .clamp(i16::MIN as f64, i16::MAX as f64) as i16;
        let r = (frames_lr[idx].1 as f64 * (1.0 - frac) + frames_lr[next].1 as f64 * frac)
            .round()
            .clamp(i16::MIN as f64, i16::MAX as f64) as i16;
        writer.write_sample(l)?;
        writer.write_sample(r)?;
    }
    Ok(())
}

fn f32_to_i16(s: f32) -> i16 {
    let clamped = if s.is_finite() { s.clamp(-1.0, 1.0) } else { 0.0 };
    (clamped * i16::MAX as f32).round() as i16
}

/// Offsets new segment transcript lines by `base_offset_secs`, reconciles speaker IDs and aliases
/// so diarized clusters never collide or lose prior user renames, and renders combined markdown.
pub fn merge_continued_transcript(
    prior_lines: &[MeetingTranscriptLine],
    prior_aliases: &HashMap<String, String>,
    new_lines: &[MeetingTranscriptLine],
    base_offset_secs: f64,
) -> (Vec<MeetingTranscriptLine>, HashMap<String, String>, Option<String>, i64) {
    let mut prior_speakers: Vec<String> = Vec::new();
    let mut prior_set: HashSet<String> = HashSet::new();
    for l in prior_lines {
        if prior_set.insert(l.speaker_label.clone()) {
            prior_speakers.push(l.speaker_label.clone());
        }
    }
    for k in prior_aliases.keys() {
        if prior_set.insert(k.clone()) {
            prior_speakers.push(k.clone());
        }
    }

    let mut new_speakers: Vec<String> = Vec::new();
    let mut new_set: HashSet<String> = HashSet::new();
    for l in new_lines {
        if new_set.insert(l.speaker_label.clone()) {
            new_speakers.push(l.speaker_label.clone());
        }
    }

    let mut remap: HashMap<String, String> = HashMap::new();
    if prior_speakers.len() == 1 && new_speakers.len() == 1 {
        remap.insert(new_speakers[0].clone(), prior_speakers[0].clone());
    } else if !prior_set.is_empty() {
        let mut max_speaker_num = 0usize;
        for spk in &prior_set {
            if let Some(n) = parse_generic_speaker_number(spk) {
                max_speaker_num = max_speaker_num.max(n);
            }
        }
        let mut next_num = max_speaker_num + 1;
        let mut occupied = prior_set.clone();
        for spk in new_speakers {
            if occupied.contains(&spk) {
                if parse_generic_speaker_number(&spk).is_some() {
                    while occupied.contains(&format!("Speaker {next_num}")) {
                        next_num += 1;
                    }
                    let allocated = format!("Speaker {next_num}");
                    next_num += 1;
                    occupied.insert(allocated.clone());
                    remap.insert(spk, allocated);
                } else {
                    occupied.insert(spk);
                }
            } else {
                occupied.insert(spk);
            }
        }
    }

    let mut merged: Vec<MeetingTranscriptLine> = prior_lines.to_vec();
    for line in new_lines {
        let mapped_speaker = remap
            .get(&line.speaker_label)
            .cloned()
            .unwrap_or_else(|| line.speaker_label.clone());
        merged.push(MeetingTranscriptLine {
            speaker_label: mapped_speaker,
            text: line.text.clone(),
            offset_seconds: (base_offset_secs.max(0.0) + line.offset_seconds.max(0.0)),
        });
    }

    let word_count: i64 = merged
        .iter()
        .map(|l| l.text.split_whitespace().count() as i64)
        .sum();
    let transcript_md = if merged.is_empty() {
        None
    } else {
        Some(
            merged
                .iter()
                .map(|l| {
                    format!(
                        "**{}** ({})\n{}",
                        l.speaker_label,
                        format_citation(l.offset_seconds),
                        l.text
                    )
                })
                .collect::<Vec<_>>()
                .join("\n\n"),
        )
    };

    (merged, prior_aliases.clone(), transcript_md, word_count)
}

fn parse_generic_speaker_number(label: &str) -> Option<usize> {
    let rest = label.trim().strip_prefix("Speaker ")?;
    rest.trim().parse::<usize>().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn cand(
        id: &str,
        title: &str,
        started: DateTime<Utc>,
        ended: Option<DateTime<Utc>>,
    ) -> ContinuationCandidate {
        ContinuationCandidate {
            id: id.to_string(),
            title: title.to_string(),
            started_at: started,
            ended_at: ended,
            scheduled_start: None,
            scheduled_end: None,
            calendar_event_id: None,
            conferencing_url: None,
            app_name: Some("Zoom".to_string()),
            active_jsonl_path: None,
        }
    }

    #[test]
    fn interrupted_marker_roundtrip_and_expiry() {
        let tmp = TempDir::new().unwrap();
        let path = tmp.path().join("interrupted_meeting.json");
        let now = Utc::now();

        InterruptedMeetingMarkerStore::save(&path, "m-1", now - ChronoDuration::minutes(5)).unwrap();
        let loaded = InterruptedMeetingMarkerStore::load_valid(&path, now).unwrap();
        assert_eq!(loaded.meeting_id, "m-1");

        InterruptedMeetingMarkerStore::clear_if_matching(&path, "other-id");
        assert!(path.exists());
        InterruptedMeetingMarkerStore::clear_if_matching(&path, "m-1");
        assert!(!path.exists());

        // Expired marker (> 30 min) is automatically removed.
        InterruptedMeetingMarkerStore::save(&path, "m-old", now - ChronoDuration::minutes(40))
            .unwrap();
        assert!(InterruptedMeetingMarkerStore::load_valid(&path, now).is_none());
        assert!(!path.exists());
    }

    #[test]
    fn continuation_matcher_tiers_and_conflicts() {
        let now = Utc::now();
        let mut cal_cand = cand(
            "m-cal",
            "Weekly Sync",
            now - ChronoDuration::minutes(50),
            Some(now - ChronoDuration::minutes(20)),
        );
        cal_cand.calendar_event_id = Some("ev-101".to_string());
        cal_cand.scheduled_start = Some(now - ChronoDuration::minutes(50));
        cal_cand.scheduled_end = Some(now - ChronoDuration::minutes(20));
        cal_cand.conferencing_url = Some("https://us02web.zoom.us/j/12345678901?pwd=abc".to_string());

        let mut ad_hoc_url = cand(
            "m-url",
            "Meet Call",
            now - ChronoDuration::minutes(25),
            Some(now - ChronoDuration::minutes(10)),
        );
        ad_hoc_url.conferencing_url = Some("https://meet.google.com/ABC-defg-HIJ?authuser=1".to_string());
        ad_hoc_url.app_name = Some("Google Meet".to_string());

        let mut active_cand = cand(
            "m-active",
            "Active",
            now - ChronoDuration::minutes(5),
            Some(now - ChronoDuration::minutes(1)),
        );
        active_cand.active_jsonl_path = Some("active:m-active".to_string());

        let all = vec![cal_cand, ad_hoc_url, active_cand];

        // Tier 1: calendar event match (strong)
        let m1 = MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: Some("EV-101".to_string()),
                scheduled_start: Some(now - ChronoDuration::minutes(48)),
                conferencing_url: None,
                detected_app_name: None,
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: None,
                now,
            },
            &all,
        )
        .unwrap();
        assert_eq!(m1.entry_id, "m-cal");
        assert_eq!(m1.strength, MatchStrength::Strong);

        // Tier 2: normalized conferencing URL match (strong)
        let m2 = MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: None,
                scheduled_start: None,
                conferencing_url: Some("https://meet.google.com/abc-defg-hij".to_string()),
                detected_app_name: Some("Google Meet".to_string()),
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: None,
                now,
            },
            &all,
        )
        .unwrap();
        assert_eq!(m2.entry_id, "m-url");
        assert_eq!(m2.strength, MatchStrength::Strong);

        // Conflicting calendar rejects URL match
        let no_conflict = MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: Some("other-ev".to_string()),
                scheduled_start: None,
                conferencing_url: Some("https://zoom.us/j/12345678901".to_string()),
                detected_app_name: None,
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: None,
                now,
            },
            &all,
        );
        assert!(no_conflict.is_none());

        // Tier 4: auto-stopped same-app within 5 min -> Strong
        let recent = cand(
            "m-auto",
            "Quick Zoom",
            now - ChronoDuration::minutes(4),
            Some(now - ChronoDuration::minutes(2)),
        );
        let m4 = MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: None,
                scheduled_start: None,
                conferencing_url: None,
                detected_app_name: Some("Zoom".to_string()),
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: Some("m-auto".to_string()),
                now,
            },
            &[recent],
        )
        .unwrap();
        assert_eq!(m4.strength, MatchStrength::Strong);

        // recorded_meeting_id_for_event matches Tier 1 and ignores active rows
        assert_eq!(
            MeetingContinuationMatcher::recorded_meeting_id_for_event(
                "ev-101",
                Some(now - ChronoDuration::minutes(50)),
                &all,
            )
            .as_deref(),
            Some("m-cal")
        );
    }

    #[test]
    fn merges_stereo_wav_segments_and_transcript_offsets_without_speaker_collision() {
        let tmp = TempDir::new().unwrap();
        let wav1 = tmp.path().join("m1.wav");
        let wav2 = tmp.path().join("m1_seg2.wav");

        let spec = hound::WavSpec {
            channels: 2,
            sample_rate: 16_000,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        {
            let mut w = hound::WavWriter::create(&wav1, spec).unwrap();
            for _ in 0..16_000 {
                w.write_sample(1000i16).unwrap();
                w.write_sample(-1000i16).unwrap();
            }
            w.finalize().unwrap();
        }
        {
            let mut w = hound::WavWriter::create(&wav2, spec).unwrap();
            for _ in 0..8_000 {
                w.write_sample(2000i16).unwrap();
                w.write_sample(-2000i16).unwrap();
            }
            w.finalize().unwrap();
        }

        let merged_path = merge_stereo_wav_segments(&wav1, &wav2).unwrap();
        assert_eq!(merged_path, wav1);
        assert!(!wav2.exists());
        let dur = wav_duration_seconds(&merged_path).unwrap();
        assert!((dur - 1.5).abs() < 0.01, "expected 1.5s merged WAV, got {dur}");

        let prior = vec![
            MeetingTranscriptLine {
                speaker_label: "Speaker 1".into(),
                text: "First part".into(),
                offset_seconds: 10.0,
            },
            MeetingTranscriptLine {
                speaker_label: "Speaker 2".into(),
                text: "Reply".into(),
                offset_seconds: 25.0,
            },
        ];
        let new = vec![
            MeetingTranscriptLine {
                speaker_label: "Speaker 1".into(),
                text: "Resumed segment".into(),
                offset_seconds: 4.0,
            },
        ];
        let aliases = HashMap::from([("Speaker 1".into(), "Alice".into())]);
        let (merged_lines, merged_aliases, md, wc) =
            merge_continued_transcript(&prior, &aliases, &new, 120.0);
        assert_eq!(merged_lines.len(), 3);
        assert_eq!(merged_lines[2].speaker_label, "Speaker 3");
        assert!((merged_lines[2].offset_seconds - 124.0).abs() < 0.001);
        assert_eq!(merged_aliases.get("Speaker 1").map(String::as_str), Some("Alice"));
        assert!(md.unwrap().contains("**Speaker 3** (2:04)"));
        assert_eq!(wc, 5);
    }

    #[test]
    fn calendar_and_interrupted_tiers_reject_conflicting_or_ambiguous_google_meet_rooms() {
        let now = Utc::now();

        // Tier 1: URL-less calendar event shared by Meet Room A and Room B must reject conflicting room URLs.
        let mut cal_room_a = cand(
            "m-cal-a",
            "Meet - aaa-bbbb-ccc",
            now - ChronoDuration::minutes(15),
            Some(now - ChronoDuration::minutes(2)),
        );
        cal_room_a.app_name = Some("Google Meet".to_string());
        cal_room_a.calendar_event_id = Some("ev-sync".to_string());
        cal_room_a.conferencing_url = Some("https://meet.google.com/aaa-bbbb-ccc".to_string());
        assert!(MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: Some("ev-sync".to_string()),
                scheduled_start: None,
                conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
                detected_app_name: Some("Google Meet".to_string()),
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: None,
                now,
            },
            std::slice::from_ref(&cal_room_a),
        )
        .is_none());
        assert_eq!(
            MeetingContinuationMatcher::match_target(
                &ContinuationTarget {
                    calendar_event_id: Some("ev-sync".to_string()),
                    scheduled_start: None,
                    conferencing_url: Some("https://meet.google.com/aaa-bbbb-ccc".to_string()),
                    detected_app_name: Some("Google Meet".to_string()),
                    interrupted_meeting_id: None,
                    last_auto_stopped_meeting_id: None,
                    now,
                },
                std::slice::from_ref(&cal_room_a),
            )
            .map(|m| m.entry_id),
            Some("m-cal-a".to_string())
        );

        // Tier 1 also rejects when Room A's code exists only in its title.
        let mut cal_title_a = cal_room_a;
        cal_title_a.id = "m-cal-title-a".to_string();
        cal_title_a.conferencing_url = None;
        assert!(MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: Some("ev-sync".to_string()),
                scheduled_start: None,
                conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
                detected_app_name: Some("Google Meet".to_string()),
                interrupted_meeting_id: None,
                last_auto_stopped_meeting_id: None,
                now,
            },
            std::slice::from_ref(&cal_title_a),
        )
        .is_none());

        // Tier 3: interrupted Google Meet candidate infers its room from title and rejects Room B.
        let mut int_title_a = cand(
            "m-int-title-a",
            "Meet - aaa-bbbb-ccc - Microsoft Edge",
            now - ChronoDuration::minutes(10),
            Some(now - ChronoDuration::minutes(3)),
        );
        int_title_a.app_name = Some("Google Meet".to_string());
        int_title_a.conferencing_url = None;
        assert!(MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: None,
                scheduled_start: None,
                conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
                detected_app_name: Some("Google Meet".to_string()),
                interrupted_meeting_id: Some("m-int-title-a".to_string()),
                last_auto_stopped_meeting_id: None,
                now,
            },
            std::slice::from_ref(&int_title_a),
        )
        .is_none());
        assert_eq!(
            MeetingContinuationMatcher::match_target(
                &ContinuationTarget {
                    calendar_event_id: None,
                    scheduled_start: None,
                    conferencing_url: Some("https://meet.google.com/aaa-bbbb-ccc".to_string()),
                    detected_app_name: Some("Google Meet".to_string()),
                    interrupted_meeting_id: Some("m-int-title-a".to_string()),
                    last_auto_stopped_meeting_id: None,
                    now,
                },
                std::slice::from_ref(&int_title_a),
            )
            .map(|m| m.entry_id),
            Some("m-int-title-a".to_string())
        );

        // Tier 3: ambiguous URL-less Google Meet candidate without a title room code must not attach to Room B.
        let mut int_ambiguous = cand(
            "m-int-ambig",
            "Google Meet Sync",
            now - ChronoDuration::minutes(10),
            Some(now - ChronoDuration::minutes(3)),
        );
        int_ambiguous.app_name = Some("Google Meet".to_string());
        int_ambiguous.conferencing_url = None;
        assert!(MeetingContinuationMatcher::match_target(
            &ContinuationTarget {
                calendar_event_id: None,
                scheduled_start: None,
                conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
                detected_app_name: Some("Google Meet".to_string()),
                interrupted_meeting_id: Some("m-int-ambig".to_string()),
                last_auto_stopped_meeting_id: None,
                now,
            },
            std::slice::from_ref(&int_ambiguous),
        )
        .is_none());
    }
}
