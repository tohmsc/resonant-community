//! Runaway dictation guard, lock/sleep capture admission & teardown, and countdown state machine.
//!
//! Direct port of macOS `DictationRunawayGuard.swift` and `AppState+RunawayGuard.swift`,
//! driven by WASAPI dBFS readings normalized via `(dB + 60) / 60` decimated to ~10 Hz
//! and a monotonic `Instant` clock.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::app_state::{AppState, StopDictationOptions};
use crate::audio::normalized_audio_power;
use crate::win32::hotkeys::is_user_actively_typing;
use crate::win32::session_power::{SessionPowerEvent, SessionStateSnapshot};
use tracing::{info, warn};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TriggerReason {
    InitialSilence,
    SustainedSilence,
    MaxDuration,
}

impl TriggerReason {
    pub fn raw_value(self) -> &'static str {
        match self {
            Self::InitialSilence => "runaway_silence_no_speech",
            Self::SustainedSilence => "runaway_sustained_silence",
            Self::MaxDuration => "runaway_max_duration",
        }
    }

    /// Whether spoken audio was detected before this trigger fired and should be
    /// preserved to History (without auto-pasting) for dictation captures rather than discarded.
    pub fn should_preserve_speech_for_dictation(self) -> bool {
        match self {
            Self::InitialSilence => false,
            Self::SustainedSilence | Self::MaxDuration => true,
        }
    }

    pub fn notice_title(self, saved_to_history: bool) -> &'static str {
        if saved_to_history {
            return "Recording saved to History";
        }
        match self {
            Self::InitialSilence | Self::SustainedSilence => "Recording stopped",
            Self::MaxDuration => "Recording limit reached",
        }
    }

    pub fn notice_detail(self) -> &'static str {
        match self {
            Self::InitialSilence => "No voice detected for 1 minute",
            Self::SustainedSilence => "Stopped after 3 minutes of silence",
            Self::MaxDuration => "Stopped after 2 hours to protect your session",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Evaluation {
    Active,
    Warning {
        reason: TriggerReason,
        seconds_remaining: i32,
    },
    Trigger {
        reason: TriggerReason,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct RunawayGuardConfig {
    /// Auto-cancel when no speech has ever been detected since capture start.
    pub initial_silence_timeout: f64,
    /// Show countdown hint this many seconds before `initial_silence_timeout`.
    pub initial_silence_warning_lead: f64,
    /// Auto-stop (saving dictation to History without auto-paste) after
    /// continuous silence following detected speech.
    pub sustained_silence_timeout: f64,
    /// Show countdown hint this many seconds before `sustained_silence_timeout`.
    pub sustained_silence_warning_lead: f64,
    /// Absolute wall-clock ceiling protecting against multi-hour room/TV audio.
    pub max_duration: f64,
    /// Show countdown hint this many seconds before `max_duration`.
    pub max_duration_warning_lead: f64,
    /// Minimum normalized level (`(dB + 60) / 60`) that can count as speech (~ -57 dB).
    pub minimum_speech_level: f32,
    /// Minimum level rise above the rolling noise floor (~5.4 dB).
    pub speech_margin_above_floor: f32,
    /// Minimum short-window dynamic range (~7.8 dB) for continuous speech
    /// over a loud room bed where syllables dip less cleanly to silence.
    pub speech_dynamics_threshold: f32,
    /// Minimum consecutive active ticks (~400 ms at 10 Hz) with no quiet gaps
    /// required to classify audio as speech. Rejects isolated/intermittent clicks.
    pub required_consecutive_active_ticks: usize,
    /// Minimum spacing between counted consecutive ticks so duplicate ticks
    /// at the same timestamp cannot satisfy the consecutive count.
    pub minimum_active_tick_spacing_secs: f64,
    /// Maximum gap between two active ticks that still counts as one continuous voiced span.
    pub maximum_consecutive_tick_gap_secs: f64,
}

impl Default for RunawayGuardConfig {
    fn default() -> Self {
        Self {
            initial_silence_timeout: 60.0,
            initial_silence_warning_lead: 15.0,
            sustained_silence_timeout: 180.0,
            sustained_silence_warning_lead: 30.0,
            max_duration: 7_200.0,
            max_duration_warning_lead: 60.0,
            minimum_speech_level: 0.05,
            speech_margin_above_floor: 0.09,
            speech_dynamics_threshold: 0.13,
            required_consecutive_active_ticks: 4,
            minimum_active_tick_spacing_secs: 0.04,
            maximum_consecutive_tick_gap_secs: 0.35,
        }
    }
}

/// Pure state machine driven by normalized `0..=1` audio levels at ~10 Hz
/// (`(dB + 60) / 60`) and a monotonic timestamp in seconds.
#[derive(Debug, Clone, PartialEq)]
pub struct DictationRunawayGuard {
    pub started_uptime: f64,
    pub config: RunawayGuardConfig,
    pub pre_arm_peak_level: f32,

    pub has_detected_speech: bool,
    pub had_suppressed_audio_above_floor: bool,
    pub had_post_arm_audio_above_floor: bool,
    pub max_observed_level: f32,
    pub has_latched_peak_audio_above_floor: bool,
    pub last_speech_uptime: Option<f64>,
    pub last_observed_uptime: f64,
    last_transcript_text: Option<String>,
    floor_samples: Vec<f32>,
    short_samples: Vec<f32>,
    consecutive_active_ticks: usize,
    last_active_tick_uptime: Option<f64>,
    counted_current_short_burst: bool,
    recent_short_burst_uptimes: Vec<f64>,
}

impl DictationRunawayGuard {
    const FLOOR_WINDOW_CAPACITY: usize = 30; // ~3 s at 10 Hz
    const SHORT_WINDOW_CAPACITY: usize = 20; // ~2 s at 10 Hz
    const SHORT_VOICED_BURST_MIN_TICKS: usize = 3; // ~300 ms spoken monosyllable
    const RECURRING_SHORT_BURSTS_REQUIRED: usize = 2;
    const RECURRING_SHORT_BURST_WINDOW_SECS: f64 = 4.0;

    pub fn new(
        started_uptime: f64,
        config: RunawayGuardConfig,
        pre_arm_peak_level: f32,
    ) -> Self {
        let sanitized_start = if started_uptime.is_finite() {
            started_uptime
        } else {
            0.0
        };
        let sanitized_pre_arm = Self::sanitize_level(pre_arm_peak_level);
        Self {
            started_uptime: sanitized_start,
            config,
            pre_arm_peak_level: sanitized_pre_arm,
            has_detected_speech: false,
            had_suppressed_audio_above_floor: false,
            had_post_arm_audio_above_floor: false,
            max_observed_level: sanitized_pre_arm,
            has_latched_peak_audio_above_floor: false,
            last_speech_uptime: None,
            last_observed_uptime: sanitized_start,
            last_transcript_text: None,
            floor_samples: Vec::with_capacity(Self::FLOOR_WINDOW_CAPACITY),
            short_samples: Vec::with_capacity(Self::SHORT_WINDOW_CAPACITY),
            consecutive_active_ticks: 0,
            last_active_tick_uptime: None,
            counted_current_short_burst: false,
            recent_short_burst_uptimes: Vec::new(),
        }
    }

    pub fn note_transcript_speech(&mut self, text: &str, uptime: f64) {
        let normalized = text.trim();
        if normalized.is_empty() || !uptime.is_finite() {
            return;
        }
        let sample_uptime = self.started_uptime.max(self.last_observed_uptime).max(uptime);
        self.last_observed_uptime = sample_uptime;
        self.has_detected_speech = true;
        if self.last_transcript_text.as_deref() != Some(normalized) {
            self.last_transcript_text = Some(normalized.to_string());
            self.last_speech_uptime = Some(sample_uptime);
        } else if self.last_speech_uptime.is_none() {
            self.last_speech_uptime = Some(sample_uptime);
        }
    }

    pub fn has_pre_arm_audio_above_floor(&self) -> bool {
        let baseline = self.rolling_noise_floor();
        self.pre_arm_peak_level >= self.config.minimum_speech_level
            && self.pre_arm_peak_level >= baseline + self.config.speech_margin_above_floor
    }

    pub fn observe_sink_peak(&mut self, raw_sink_peak_level: f32) {
        let peak = Self::sanitize_level(raw_sink_peak_level);
        self.max_observed_level = self.max_observed_level.max(peak);
        let noise_floor = self.rolling_noise_floor();
        if self.max_observed_level >= self.config.minimum_speech_level
            && self.max_observed_level >= noise_floor + self.config.speech_margin_above_floor
        {
            self.has_latched_peak_audio_above_floor = true;
        }
    }

    pub fn has_peak_audio_above_floor(&self, candidate_peak: f32) -> bool {
        let baseline = self.rolling_noise_floor();
        let peak = self
            .max_observed_level
            .max(Self::sanitize_level(candidate_peak));
        peak >= self.config.minimum_speech_level
            && peak >= baseline + self.config.speech_margin_above_floor
    }

    pub fn should_preserve_speech_for_dictation(
        &self,
        reason: TriggerReason,
        current_sink_peak_level: f32,
    ) -> bool {
        reason.should_preserve_speech_for_dictation()
            || self.had_suppressed_audio_above_floor
            || self.had_post_arm_audio_above_floor
            || self.has_latched_peak_audio_above_floor
            || self.has_peak_audio_above_floor(current_sink_peak_level)
    }

    pub fn record_level(
        &mut self,
        raw_level: f32,
        uptime: f64,
        suppress_speech_detection: bool,
    ) {
        if !uptime.is_finite() {
            return;
        }
        let sample_uptime = self.started_uptime.max(self.last_observed_uptime).max(uptime);
        self.last_observed_uptime = sample_uptime;

        let level = Self::sanitize_level(raw_level);
        self.max_observed_level = self.max_observed_level.max(level);

        if suppress_speech_detection {
            let baseline = self.rolling_noise_floor();
            if level >= self.config.minimum_speech_level
                && level >= baseline + self.config.speech_margin_above_floor
            {
                self.had_suppressed_audio_above_floor = true;
            }
            self.consecutive_active_ticks = 0;
            self.last_active_tick_uptime = None;
            self.counted_current_short_burst = false;
            return;
        }

        Self::append_sample(&mut self.floor_samples, level, Self::FLOOR_WINDOW_CAPACITY);
        Self::append_sample(&mut self.short_samples, level, Self::SHORT_WINDOW_CAPACITY);

        let noise_floor = self.rolling_noise_floor();
        if self.max_observed_level >= self.config.minimum_speech_level
            && self.max_observed_level >= noise_floor + self.config.speech_margin_above_floor
        {
            self.has_latched_peak_audio_above_floor = true;
        }

        let (short_min, short_max) = self.short_window_bounds();
        let rises_above_floor = level >= noise_floor + self.config.speech_margin_above_floor;
        let has_dynamic_speech_over_bed =
            (short_max - short_min) >= self.config.speech_dynamics_threshold
                && level >= short_min + self.config.speech_margin_above_floor;

        let is_active_tick = level >= self.config.minimum_speech_level
            && (rises_above_floor || has_dynamic_speech_over_bed);

        if !is_active_tick {
            self.consecutive_active_ticks = 0;
            self.last_active_tick_uptime = None;
            self.counted_current_short_burst = false;
            return;
        }
        self.had_post_arm_audio_above_floor = true;

        if let Some(previous) = self.last_active_tick_uptime {
            let delta = sample_uptime - previous;
            if delta < self.config.minimum_active_tick_spacing_secs {
                return;
            }
            if delta > self.config.maximum_consecutive_tick_gap_secs {
                self.consecutive_active_ticks = 1;
                self.counted_current_short_burst = false;
            } else {
                self.consecutive_active_ticks += 1;
            }
        } else {
            self.consecutive_active_ticks = 1;
            self.counted_current_short_burst = false;
        }
        self.last_active_tick_uptime = Some(sample_uptime);

        if self.consecutive_active_ticks >= Self::SHORT_VOICED_BURST_MIN_TICKS
            && !self.counted_current_short_burst
        {
            self.counted_current_short_burst = true;
            self.recent_short_burst_uptimes.push(sample_uptime);
            self.recent_short_burst_uptimes
                .retain(|&t| sample_uptime - t <= Self::RECURRING_SHORT_BURST_WINDOW_SECS);
            if self.has_detected_speech
                || self.recent_short_burst_uptimes.len() >= Self::RECURRING_SHORT_BURSTS_REQUIRED
            {
                self.has_detected_speech = true;
                self.last_speech_uptime = Some(sample_uptime);
            }
        }

        if self.consecutive_active_ticks >= self.config.required_consecutive_active_ticks.max(1) {
            self.has_detected_speech = true;
            self.last_speech_uptime = Some(sample_uptime);
        }
    }

    pub fn evaluate(&self, uptime: f64) -> Evaluation {
        let effective_uptime = if uptime.is_finite() {
            self.started_uptime.max(self.last_observed_uptime).max(uptime)
        } else {
            self.last_observed_uptime
        };

        let total_elapsed = (effective_uptime - self.started_uptime).max(0.0);
        let silence_origin = self.last_speech_uptime.unwrap_or(self.started_uptime);
        let silence_elapsed = (effective_uptime - silence_origin).max(0.0);

        let silence_timeout = if self.has_detected_speech {
            self.config.sustained_silence_timeout
        } else {
            self.config.initial_silence_timeout
        };
        let silence_warning_lead = if self.has_detected_speech {
            self.config.sustained_silence_warning_lead
        } else {
            self.config.initial_silence_warning_lead
        };
        let silence_reason = if self.has_detected_speech {
            TriggerReason::SustainedSilence
        } else {
            TriggerReason::InitialSilence
        };

        if self.config.max_duration > 0.0 && total_elapsed >= self.config.max_duration {
            return Evaluation::Trigger {
                reason: TriggerReason::MaxDuration,
            };
        }
        if silence_timeout > 0.0 && silence_elapsed >= silence_timeout {
            return Evaluation::Trigger {
                reason: silence_reason,
            };
        }

        let mut earliest_warning: Option<(TriggerReason, f64)> = None;

        if self.config.max_duration > 0.0 && self.config.max_duration_warning_lead > 0.0 {
            let remaining = self.config.max_duration - total_elapsed;
            if remaining <= self.config.max_duration_warning_lead {
                earliest_warning = Some((TriggerReason::MaxDuration, remaining));
            }
        }

        if silence_timeout > 0.0 && silence_warning_lead > 0.0 {
            let remaining = silence_timeout - silence_elapsed;
            if remaining <= silence_warning_lead {
                match earliest_warning {
                    Some((_, cur_rem)) if remaining >= cur_rem => {}
                    _ => earliest_warning = Some((silence_reason, remaining)),
                }
            }
        }

        if let Some((reason, remaining)) = earliest_warning {
            let seconds = remaining.ceil().max(1.0) as i32;
            return Evaluation::Warning {
                reason,
                seconds_remaining: seconds,
            };
        }

        Evaluation::Active
    }

    pub fn warning_hint_text(
        reason: TriggerReason,
        seconds_remaining: i32,
        saves_to_history: bool,
    ) -> String {
        let clamped = seconds_remaining.max(1);
        let verb = if saves_to_history {
            "saving"
        } else {
            "cancelling"
        };
        match reason {
            TriggerReason::InitialSilence | TriggerReason::SustainedSilence => {
                format!("No voice detected — {verb} in {clamped}s")
            }
            TriggerReason::MaxDuration => {
                format!("Recording limit — {verb} in {clamped}s")
            }
        }
    }

    pub fn sanitize_level(raw_level: f32) -> f32 {
        if !raw_level.is_finite() {
            return 0.0;
        }
        raw_level.clamp(0.0, 1.0)
    }

    fn append_sample(buf: &mut Vec<f32>, value: f32, capacity: usize) {
        buf.push(value);
        if buf.len() > capacity {
            let excess = buf.len() - capacity;
            buf.drain(0..excess);
        }
    }

    fn rolling_noise_floor(&self) -> f32 {
        if self.floor_samples.is_empty() {
            return 0.0;
        }
        let mut sorted = self.floor_samples.clone();
        sorted.sort_by(|a, b| a.total_cmp(b));
        let index = ((sorted.len() - 1) as f64 * 0.2) as usize;
        sorted[index]
    }

    fn short_window_bounds(&self) -> (f32, f32) {
        let Some(&first) = self.short_samples.first() else {
            return (0.0, 0.0);
        };
        let mut low = first;
        let mut high = first;
        for &val in &self.short_samples {
            if val < low {
                low = val;
            }
            if val > high {
                high = val;
            }
        }
        (low, high)
    }
}

// ---------------------------------------------------------------------------
// AppState runtime coordination
// ---------------------------------------------------------------------------

const LIFECYCLE_NOTICE_DELAY: Duration = Duration::from_millis(1200);

#[derive(Default)]
struct RunawayRuntimeInner {
    generation: u64,
    attempt_session_id: Option<String>,
    active_session_id: Option<String>,
    active_mode: String,
    guard_state: Option<DictationRunawayGuard>,
    warning_hint: Option<String>,
    pre_arm_peak_level: f32,
    pre_arm_transcript_text: Option<String>,
    next_bucket_deadline: Option<f64>,
    pending_bucket_peak: f32,
    pending_bucket_suppressed: bool,
    watchdog_abort: Option<tokio::task::AbortHandle>,
    #[cfg(test)]
    stepped_tick_count: usize,
}

#[derive(Default)]
struct ListenerRegistry {
    windows: HashMap<isize, bool>,
}

/// Manages active dictation/command runaway monitoring and lock/sleep capture gating.
pub struct RunawayGuardRuntime {
    epoch: Instant,
    config: RunawayGuardConfig,
    arm_count: AtomicU64,
    listener_registry: Mutex<ListenerRegistry>,
    is_screen_locked: AtomicBool,
    is_session_disconnected: AtomicBool,
    is_system_sleeping: AtomicBool,
    /// Goes up on every lock, disconnect and sleep. Text recorded before one is not pasted after it.
    lifecycle_epoch: AtomicU64,
    attempt_open: AtomicBool,
    attempt_locked: AtomicBool,
    /// `0` = hold, `1` = toggle.
    attempt_hotkey_toggle: AtomicBool,
    /// `0` = dictation, `1` = command, `2` = memo.
    attempt_mode_kind: AtomicU8,
    /// `(title, detail)` for a capture cancelled by lock, disconnect or sleep. Shown once the
    /// user is back, because nothing drawn at cancel time is visible to them.
    pending_lifecycle_notice: Mutex<Option<(&'static str, &'static str)>>,
    inner: Mutex<RunawayRuntimeInner>,
}

impl Default for RunawayGuardRuntime {
    fn default() -> Self {
        Self::new()
    }
}

impl RunawayGuardRuntime {
    pub fn new() -> Self {
        let rt = Self {
            epoch: Instant::now(),
            config: RunawayGuardConfig::default(),
            arm_count: AtomicU64::new(0),
            listener_registry: Mutex::new(ListenerRegistry::default()),
            is_screen_locked: AtomicBool::new(false),
            is_session_disconnected: AtomicBool::new(false),
            is_system_sleeping: AtomicBool::new(false),
            lifecycle_epoch: AtomicU64::new(0),
            attempt_open: AtomicBool::new(false),
            attempt_locked: AtomicBool::new(false),
            attempt_hotkey_toggle: AtomicBool::new(false),
            attempt_mode_kind: AtomicU8::new(0),
            pending_lifecycle_notice: Mutex::new(None),
            inner: Mutex::new(RunawayRuntimeInner::default()),
        };
        rt.sync_initial_session_state();
        rt
    }

    /// Queries Windows Terminal Services so admission flags reflect an already-locked or
    /// disconnected session immediately on startup or window listener attachment.
    pub fn sync_initial_session_state(&self) {
        self.sync_initial_session_state_from(
            crate::win32::session_power::query_current_session_state(),
        );
    }

    fn sync_initial_session_state_from(&self, snap: Option<SessionStateSnapshot>) {
        match snap {
            Some(snap) => {
                self.is_screen_locked.store(snap.is_locked, Ordering::SeqCst);
                self.is_session_disconnected
                    .store(snap.is_disconnected, Ordering::SeqCst);
            }
            // Unknown state: never keep dictation blocked on a state Windows can't report.
            None => {
                self.is_screen_locked.store(false, Ordering::SeqCst);
                self.is_session_disconnected.store(false, Ordering::SeqCst);
            }
        }
    }

    pub fn note_listener_registration(&self, hwnd_raw: isize, registered: bool) {
        if hwnd_raw == 0 {
            return;
        }
        if let Ok(mut reg) = self.listener_registry.lock() {
            reg.windows.insert(hwnd_raw, registered);
        }
        self.sync_initial_session_state();
    }

    /// Removes a destroyed window from the active WTS listener registry. Without any listener,
    /// [`Self::ensure_capture_allowed`] asks Windows for the session state on each start instead.
    pub fn note_listener_destroyed(&self, hwnd_raw: isize) {
        if hwnd_raw == 0 {
            return;
        }
        if let Ok(mut reg) = self.listener_registry.lock() {
            reg.windows.remove(&hwnd_raw);
        }
    }

    /// Returns `true` unless the session is known to be locked, disconnected or suspending.
    /// With a registered listener the flags come from `WM_WTSSESSION_CHANGE`; without one
    /// (registration failed, or its window closed) the live WTS state is read on every start.
    pub fn ensure_capture_allowed(&self) -> bool {
        self.ensure_capture_allowed_with(
            crate::win32::window_chrome::retry_session_power_registration,
            crate::win32::session_power::query_current_session_state,
        )
    }

    fn ensure_capture_allowed_with(
        &self,
        mut retry_fn: impl FnMut(isize) -> bool,
        query_fn: impl FnOnce() -> Option<SessionStateSnapshot>,
    ) -> bool {
        if self.is_system_sleeping.load(Ordering::SeqCst) {
            return false;
        }

        let candidates: Vec<isize> = {
            let Ok(reg) = self.listener_registry.lock() else {
                return false;
            };
            if reg.windows.values().any(|&ok| ok) {
                Vec::new()
            } else {
                reg.windows
                    .iter()
                    .filter_map(|(&hwnd, &ok)| (!ok).then_some(hwnd))
                    .collect()
            }
        };

        let mut resync = false;
        for hwnd in candidates {
            if retry_fn(hwnd) {
                if let Ok(mut reg) = self.listener_registry.lock() {
                    if let Some(slot) = reg.windows.get_mut(&hwnd) {
                        *slot = true;
                    }
                }
                resync = true;
            }
        }
        let has_listener = self
            .listener_registry
            .lock()
            .map(|reg| reg.windows.values().any(|&ok| ok))
            .unwrap_or(false);
        if resync || !has_listener {
            self.sync_initial_session_state_from(query_fn());
        }

        !self.is_capture_blocked()
    }

    pub fn lifecycle_epoch(&self) -> u64 {
        self.lifecycle_epoch.load(Ordering::SeqCst)
    }

    fn note_session_interrupted(&self) {
        self.lifecycle_epoch.fetch_add(1, Ordering::SeqCst);
    }

    /// Whether text from a recording that stopped at `epoch` may still be typed into an app:
    /// no lock, disconnect or sleep since, and none now.
    pub fn delivery_still_allowed(&self, epoch: u64) -> bool {
        self.lifecycle_epoch() == epoch && self.ensure_capture_allowed()
    }

    fn note_lifecycle_cancellation(&self, mode: &str, reason: &str) {
        if let Ok(mut pending) = self.pending_lifecycle_notice.lock() {
            *pending = Some(lifecycle_notice(mode, reason));
        }
    }

    /// Takes the pending notice, but only once the user can see it.
    fn take_visible_lifecycle_notice(&self) -> Option<(&'static str, &'static str)> {
        if self.is_capture_blocked() {
            return None;
        }
        self.pending_lifecycle_notice.lock().ok()?.take()
    }

    pub fn monotonic_secs(&self) -> f64 {
        self.epoch.elapsed().as_secs_f64()
    }

    pub fn arm_count(&self) -> u64 {
        self.arm_count.load(Ordering::SeqCst)
    }

    pub fn is_capture_blocked(&self) -> bool {
        self.is_screen_locked.load(Ordering::SeqCst)
            || self.is_session_disconnected.load(Ordering::SeqCst)
            || self.is_system_sleeping.load(Ordering::SeqCst)
    }

    pub fn is_system_sleeping(&self) -> bool {
        self.is_system_sleeping.load(Ordering::SeqCst)
    }

    pub fn set_hands_free_locked(&self, locked: bool) {
        self.attempt_locked.store(locked, Ordering::Release);
    }

    pub fn warning_hint(&self) -> Option<String> {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.warning_hint.clone())
    }

    pub fn note_capture_attempt_started(&self, session_id: &str, mode: &str, hotkey_mode: &str) {
        let mode_code = match mode {
            "command" => 1,
            "memo" => 2,
            _ => 0,
        };
        self.attempt_mode_kind.store(mode_code, Ordering::Release);
        self.attempt_hotkey_toggle
            .store(hotkey_mode == "toggle", Ordering::Release);
        self.attempt_locked.store(false, Ordering::Release);
        self.attempt_open.store(true, Ordering::Release);
        if let Ok(mut g) = self.inner.lock() {
            g.attempt_session_id = Some(session_id.to_string());
            g.pre_arm_peak_level = 0.0;
            g.pre_arm_transcript_text = None;
            g.next_bucket_deadline = None;
            g.pending_bucket_peak = 0.0;
            g.pending_bucket_suppressed = false;
        }
    }

    pub fn disarm(&self, preserve_evidence_for_trigger: bool) {
        let _ = self.disarm_if_matching(None, None, preserve_evidence_for_trigger);
    }

    /// Disarms the active guard only when optional `expected_generation` and
    /// `expected_session_id` match the currently owned attempt/session, preventing a stale
    /// tick or lost-ownership start failure from disabling a newer recording's watchdog.
    pub fn disarm_if_matching(
        &self,
        expected_generation: Option<u64>,
        expected_session_id: Option<&str>,
        preserve_evidence_for_trigger: bool,
    ) -> bool {
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        if let Some(exp_gen) = expected_generation {
            if g.generation != exp_gen {
                return false;
            }
        }
        if let Some(exp_sid) = expected_session_id {
            let matches_active = g.active_session_id.as_deref() == Some(exp_sid);
            let matches_attempt = g.attempt_session_id.as_deref() == Some(exp_sid);
            if !matches_active && !matches_attempt {
                return false;
            }
        }
        if !preserve_evidence_for_trigger {
            self.attempt_open.store(false, Ordering::Release);
            self.attempt_locked.store(false, Ordering::Release);
            g.attempt_session_id = None;
            g.pre_arm_transcript_text = None;
        }
        g.generation = g.generation.wrapping_add(1);
        if let Some(abort) = g.watchdog_abort.take() {
            abort.abort();
        }
        g.active_session_id = None;
        g.active_mode.clear();
        g.guard_state = None;
        g.warning_hint = None;
        g.pre_arm_peak_level = 0.0;
        g.next_bucket_deadline = None;
        g.pending_bucket_peak = 0.0;
        g.pending_bucket_suppressed = false;
        true
    }

    pub fn take_preserved_transcript_evidence(&self) -> Option<String> {
        self.inner
            .lock()
            .ok()
            .and_then(|mut g| g.pre_arm_transcript_text.take())
    }

    pub fn has_transcript_evidence(&self) -> bool {
        self.inner.lock().ok().is_some_and(|g| {
            g.pre_arm_transcript_text
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty())
        })
    }

    pub fn arm_for_session(
        &self,
        state: &Arc<AppState>,
        session_id: &str,
        mode: &str,
        initial_peak_db: f32,
        initial_live_text: Option<&str>,
    ) {
        if mode != "dictation" && mode != "command" {
            self.disarm_if_matching(None, Some(session_id), false);
            return;
        }
        if !self.ensure_capture_allowed() {
            self.disarm_if_matching(None, Some(session_id), false);
            return;
        }

        let start_uptime = self.monotonic_secs();
        let sink_pre_arm = normalized_audio_power(initial_peak_db);
        let live_hint = initial_live_text
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let Ok(mut g) = self.inner.lock() else {
            return;
        };
        if g.attempt_session_id
            .as_deref()
            .is_some_and(|s| s != session_id)
            || g.active_session_id
                .as_deref()
                .is_some_and(|s| s != session_id)
        {
            return;
        }
        if let Some(abort) = g.watchdog_abort.take() {
            abort.abort();
        }
        let arm_count = self.arm_count.fetch_add(1, Ordering::SeqCst) + 1;
        g.generation = g.generation.wrapping_add(1);
        let expected_gen = g.generation;
        let pre_arm_peak = g.pre_arm_peak_level.max(sink_pre_arm);
        let mut guard_state =
            DictationRunawayGuard::new(start_uptime, self.config.clone(), pre_arm_peak);
        if let Some(ref pre_text) = g.pre_arm_transcript_text {
            guard_state.note_transcript_speech(pre_text, start_uptime);
        } else if let Some(ref hint) = live_hint {
            guard_state.note_transcript_speech(hint, start_uptime);
            g.pre_arm_transcript_text = Some(hint.clone());
        }
        g.attempt_session_id = Some(session_id.to_string());
        g.active_session_id = Some(session_id.to_string());
        g.active_mode = mode.to_string();
        g.guard_state = Some(guard_state);
        g.warning_hint = None;
        g.next_bucket_deadline = None;
        g.pending_bucket_peak = 0.0;
        g.pending_bucket_suppressed = false;

        let weak_state = Arc::downgrade(state);
        let sid_task = session_id.to_string();
        let handle = state.tokio_rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(500)).await;
                let Some(st) = weak_state.upgrade() else {
                    break;
                };
                if !evaluate_runaway_guard_tick(&st, expected_gen, &sid_task, arm_count) {
                    break;
                }
            }
        });
        g.watchdog_abort = Some(handle.abort_handle());
    }

    /// Lock-free capture-thread audio callback entry point: normalizes `CaptureLevelSnapshot.db`
    /// via `(dB + 60) / 60`, decimates ticks to ~10 Hz, and suppresses keyboard-typing bleed
    /// during hands-free dictation or command mode. Never touches `state.dictation` or joins threads.
    pub fn record_capture_level_db(&self, db: f32) {
        if !self.attempt_open.load(Ordering::Acquire) {
            return;
        }
        let mode = match self.attempt_mode_kind.load(Ordering::Acquire) {
            1 => "command",
            2 => "memo",
            _ => "dictation",
        };
        if mode == "memo" {
            return;
        }
        let locked = self.attempt_locked.load(Ordering::Acquire);
        let hotkey_mode = if self.attempt_hotkey_toggle.load(Ordering::Acquire) {
            "toggle"
        } else {
            "hold"
        };
        let suppress = Self::should_suppress_typing(hotkey_mode, locked, mode);
        self.record_level_db(db, true, suppress);
    }

    /// Feeds a raw dBFS reading from WASAPI (`CaptureLevelSnapshot.db`) into the
    /// guard, normalizing via `(dB + 60) / 60` and decimating to ~10 Hz so
    /// all Mac timing thresholds remain accurate despite Windows' 15 Hz callbacks.
    pub fn record_level_db(
        &self,
        db: f32,
        is_starting_or_recording: bool,
        suppress_for_typing: bool,
    ) {
        self.record_level_db_at(
            db,
            self.monotonic_secs(),
            is_starting_or_recording,
            suppress_for_typing,
        );
    }

    pub(crate) fn record_level_db_at(
        &self,
        db: f32,
        now: f64,
        is_starting_or_recording: bool,
        suppress_for_typing: bool,
    ) {
        let norm = normalized_audio_power(db);
        let Ok(mut g) = self.inner.lock() else {
            return;
        };
        if g.guard_state.is_none() {
            if is_starting_or_recording {
                g.pre_arm_peak_level = g.pre_arm_peak_level.max(norm);
            }
            return;
        }
        g.pending_bucket_peak = g.pending_bucket_peak.max(norm);
        g.pending_bucket_suppressed |= suppress_for_typing;
        let step_level = match g.next_bucket_deadline {
            None => {
                let lv = g.pending_bucket_peak;
                g.pending_bucket_peak = 0.0;
                g.next_bucket_deadline = Some(now + 0.1);
                Some((lv, std::mem::take(&mut g.pending_bucket_suppressed)))
            }
            Some(deadline) if now + 1e-6 >= deadline => {
                let lv = g.pending_bucket_peak;
                g.pending_bucket_peak = 0.0;
                let mut next = deadline + 0.1;
                if next <= now + 1e-6 {
                    let skipped = ((now - next) / 0.1).floor() + 1.0;
                    next += skipped * 0.1;
                }
                g.next_bucket_deadline = Some(next);
                Some((lv, std::mem::take(&mut g.pending_bucket_suppressed)))
            }
            Some(_) => None,
        };
        let has_warning = g.warning_hint.is_some();
        let stepped = step_level.is_some();
        let clear_warning = if let Some(ref mut guard_state) = g.guard_state {
            if let Some((lv, suppressed)) = step_level {
                guard_state.record_level(lv, now, suppressed);
            }
            guard_state.observe_sink_peak(norm);
            has_warning && matches!(guard_state.evaluate(now), Evaluation::Active)
        } else {
            false
        };
        #[cfg(test)]
        if stepped && g.guard_state.is_some() {
            g.stepped_tick_count += 1;
        }
        #[cfg(not(test))]
        let _ = stepped;
        if clear_warning {
            g.warning_hint = None;
        }
    }

    pub fn note_transcript_speech(&self, text: &str, is_starting_or_recording: bool) {
        let normalized = text.trim();
        if normalized.is_empty() || !is_starting_or_recording {
            return;
        }
        let now = self.monotonic_secs();
        let Ok(mut g) = self.inner.lock() else {
            return;
        };
        g.pre_arm_transcript_text = Some(normalized.to_string());
        let has_warning = g.warning_hint.is_some();
        if let Some(ref mut guard_state) = g.guard_state {
            guard_state.note_transcript_speech(normalized, now);
            if has_warning && matches!(guard_state.evaluate(now), Evaluation::Active) {
                g.warning_hint = None;
            }
        }
    }

    pub fn should_suppress_typing(hotkey_mode: &str, locked: bool, mode: &str) -> bool {
        let is_hands_free = locked || hotkey_mode == "toggle" || mode == "command";
        is_hands_free && is_user_actively_typing(350)
    }
}

/// Evaluates one periodic runaway watchdog tick. Returns `true` to keep polling
/// or `false` if disarmed or triggered.
pub(crate) fn evaluate_runaway_guard_tick(
    state: &Arc<AppState>,
    expected_generation: u64,
    expected_session_id: &str,
    expected_arm_count: u64,
) -> bool {
    let (is_rec, cur_sid, cur_mode, live_peak_db, mic_lost) = {
        let Ok(d) = state.dictation.lock() else {
            state.runaway_guard.disarm_if_matching(
                Some(expected_generation),
                Some(expected_session_id),
                false,
            );
            return false;
        };
        let peak_db = d
            .session
            .as_ref()
            .map(|s| s.current_peak_db())
            .unwrap_or(-120.0);
        (
            d.is_recording,
            d.session_id.clone(),
            d.mode.clone(),
            peak_db,
            d.session.as_ref().is_some_and(|s| !s.is_running()),
        )
    };

    if !is_rec
        || cur_sid.as_deref() != Some(expected_session_id)
        || (cur_mode != "dictation" && cur_mode != "command")
    {
        state.runaway_guard.disarm_if_matching(
            Some(expected_generation),
            Some(expected_session_id),
            false,
        );
        return false;
    }

    // Lock events arrive through a window. If none is listening, this asks Windows directly.
    if !state.runaway_guard.ensure_capture_allowed() {
        state.runaway_guard.note_session_interrupted();
        cancel_non_memo_dictation_async(state, "screen_locked");
        let weak_state = Arc::downgrade(state);
        state.tokio_rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(2)).await;
                let Some(st) = weak_state.upgrade() else {
                    break;
                };
                if st.runaway_guard.ensure_capture_allowed() {
                    show_lifecycle_notice_when_back(&st);
                    break;
                }
            }
        });
        return false;
    }

    if mic_lost {
        if state.runaway_guard.disarm_if_matching(
            Some(expected_generation),
            Some(expected_session_id),
            false,
        ) {
            let st = Arc::clone(state);
            let sid = expected_session_id.to_string();
            state
                .tokio_rt
                .spawn_blocking(move || finish_after_microphone_loss(&st, &sid, &cur_mode));
        }
        return false;
    }

    let live_sink_peak = normalized_audio_power(live_peak_db);
    let now = state.runaway_guard.monotonic_secs();

    enum TickOutcome {
        Invalid,
        Continue { refresh_indicator: bool },
        Trigger {
            reason: TriggerReason,
            snapshot: DictationRunawayGuard,
            should_preserve: bool,
        },
    }

    let outcome = {
        let Ok(mut g) = state.runaway_guard.inner.lock() else {
            return false;
        };
        if g.generation != expected_generation
            || g.active_session_id.as_deref() != Some(expected_session_id)
        {
            TickOutcome::Invalid
        } else {
            let has_transcript = g
                .pre_arm_transcript_text
                .as_deref()
                .is_some_and(|s| !s.trim().is_empty());
            enum EvalStep {
                None,
                ClearWarning,
                SetWarning(String),
                Trigger(TriggerReason, DictationRunawayGuard, bool),
            }
            let step = if let Some(ref mut guard_state) = g.guard_state {
                guard_state.observe_sink_peak(live_sink_peak);
                match guard_state.evaluate(now) {
                    Evaluation::Active => EvalStep::ClearWarning,
                    Evaluation::Warning {
                        reason,
                        seconds_remaining,
                    } => {
                        let saves_to_history = cur_mode == "dictation"
                            && (guard_state
                                .should_preserve_speech_for_dictation(reason, live_sink_peak)
                                || has_transcript);
                        let hint = DictationRunawayGuard::warning_hint_text(
                            reason,
                            seconds_remaining,
                            saves_to_history,
                        );
                        EvalStep::SetWarning(hint)
                    }
                    Evaluation::Trigger { reason } => {
                        let should_preserve = cur_mode == "dictation"
                            && (guard_state
                                .should_preserve_speech_for_dictation(reason, live_sink_peak)
                                || has_transcript);
                        EvalStep::Trigger(reason, guard_state.clone(), should_preserve)
                    }
                }
            } else {
                EvalStep::None
            };
            match step {
                EvalStep::None => TickOutcome::Invalid,
                EvalStep::ClearWarning => {
                    let changed = g.warning_hint.take().is_some();
                    TickOutcome::Continue {
                        refresh_indicator: changed,
                    }
                }
                EvalStep::SetWarning(hint) => {
                    let changed = g.warning_hint.as_deref() != Some(hint.as_str());
                    g.warning_hint = Some(hint);
                    TickOutcome::Continue {
                        refresh_indicator: changed,
                    }
                }
                EvalStep::Trigger(reason, snapshot, should_preserve) => TickOutcome::Trigger {
                    reason,
                    snapshot,
                    should_preserve,
                },
            }
        }
    };

    match outcome {
        // Exit without disarming when stale/mismatched so another session's watchdog stays armed.
        TickOutcome::Invalid => false,
        TickOutcome::Continue { refresh_indicator } => {
            if refresh_indicator {
                state.refresh_active_indicator();
            }
            true
        }
        TickOutcome::Trigger {
            reason,
            snapshot,
            should_preserve,
        } => {
            if !state.runaway_guard.disarm_if_matching(
                Some(expected_generation),
                Some(expected_session_id),
                true,
            ) {
                return false;
            }
            let st = Arc::clone(state);
            let sid = expected_session_id.to_string();
            state.tokio_rt.spawn_blocking(move || {
                execute_runaway_trigger(
                    &st,
                    reason,
                    &sid,
                    &cur_mode,
                    &snapshot,
                    should_preserve,
                    expected_arm_count,
                );
            });
            false
        }
    }
}

/// The microphone stopped delivering audio mid-recording. Keeps what was said in History
/// without pasting half a sentence, and says why the recording ended.
fn finish_after_microphone_loss(state: &Arc<AppState>, session_id: &str, mode: &str) {
    let arm_count = state.runaway_guard.arm_count();
    warn!(mode, "Microphone stopped during recording; ending it without pasting");
    let saved_to_history = if mode == "dictation" {
        match Arc::clone(state).stop_dictation_with_options(StopDictationOptions {
            expected_session_id: Some(session_id.to_string()),
            suppress_auto_paste: true,
            suppress_selection_transform: true,
            suppress_done_indicator: true,
        }) {
            Ok(outcome) => outcome.saved_to_history,
            // The stop already showed its own error.
            Err(_) => return,
        }
    } else {
        state.cancel_dictation_with_options(Some(session_id), Some("microphone_lost"), false);
        false
    };
    if state.is_dictation_idle() && state.runaway_guard.arm_count() == arm_count {
        show_microphone_lost_notice(state, saved_to_history);
    }
}

pub(crate) fn show_microphone_lost_notice(state: &Arc<AppState>, saved_to_history: bool) {
    let detail = if saved_to_history {
        "What you said is saved in History"
    } else {
        "Nothing was saved"
    };
    state.show_runaway_notice(
        "Microphone disconnected".to_string(),
        detail.to_string(),
        saved_to_history,
    );
}

pub(crate) fn execute_runaway_trigger(
    state: &Arc<AppState>,
    reason: TriggerReason,
    expected_session_id: &str,
    expected_mode: &str,
    guard_snapshot: &DictationRunawayGuard,
    should_preserve_speech: bool,
    expected_arm_count: u64,
) {
    let (matches_owner, latest_peak_db) = {
        let Ok(d) = state.dictation.lock() else {
            return;
        };
        let matches = d.is_recording
            && d.session_id.as_deref() == Some(expected_session_id)
            && d.mode == expected_mode
            && state.runaway_guard.arm_count() == expected_arm_count
            && !state.runaway_guard.is_system_sleeping();
        let peak = d
            .session
            .as_ref()
            .map(|s| s.current_peak_db())
            .unwrap_or(-120.0);
        (matches, peak)
    };
    if !matches_owner {
        state.runaway_guard.take_preserved_transcript_evidence();
        return;
    }

    let latest_norm_peak = normalized_audio_power(latest_peak_db);
    let has_late_transcript = state.runaway_guard.has_transcript_evidence();
    let final_preserve = should_preserve_speech
        || (expected_mode == "dictation"
            && (guard_snapshot.should_preserve_speech_for_dictation(reason, latest_norm_peak)
                || has_late_transcript));
    state.runaway_guard.take_preserved_transcript_evidence();

    let saved_to_history = if final_preserve {
        info!(
            reason = reason.raw_value(),
            "Runaway guard stopping dictation and preserving to History without pasting"
        );
        match Arc::clone(state).stop_dictation_with_options(StopDictationOptions {
            expected_session_id: Some(expected_session_id.to_string()),
            suppress_auto_paste: true,
            suppress_selection_transform: true,
            suppress_done_indicator: true,
        }) {
            Ok(outcome) => outcome.saved_to_history,
            Err(err) => {
                // `stop_dictation_with_options` already displayed the actionable error pill;
                // do not replace it with a generic "Recording stopped" notice.
                warn!(error = %err, "Runaway guard stop_dictation failed");
                return;
            }
        }
    } else {
        info!(
            reason = reason.raw_value(),
            "Runaway guard cancelling silent capture"
        );
        state.cancel_dictation_with_options(
            Some(expected_session_id),
            Some(reason.raw_value()),
            false,
        );
        false
    };

    if state.is_dictation_idle()
        && !state.runaway_guard.is_system_sleeping()
        && state.runaway_guard.arm_count() == expected_arm_count
    {
        state.show_runaway_notice(
            reason.notice_title(saved_to_history).to_string(),
            reason.notice_detail().to_string(),
            saved_to_history,
        );
    }
}

/// Handles Windows lock/unlock, console/remote disconnect/connect, and suspend/resume events.
/// Never blocks the Win32 UI thread for slow joins, audio device discovery, or STT.
pub(crate) fn handle_session_power_event(state: &Arc<AppState>, ev: SessionPowerEvent) {
    match ev {
        SessionPowerEvent::SessionLocked => {
            state.runaway_guard.is_screen_locked.store(true, Ordering::SeqCst);
            state.runaway_guard.note_session_interrupted();
            state.audio_cues.tear_down();
            cancel_non_memo_dictation_async(state, "screen_locked");
        }
        SessionPowerEvent::SessionUnlocked => {
            state.runaway_guard.is_screen_locked.store(false, Ordering::SeqCst);
            show_lifecycle_notice_when_back(state);
        }
        SessionPowerEvent::ConsoleDisconnected | SessionPowerEvent::RemoteDisconnected => {
            state
                .runaway_guard
                .is_session_disconnected
                .store(true, Ordering::SeqCst);
            state.runaway_guard.note_session_interrupted();
            state.audio_cues.tear_down();
            cancel_non_memo_dictation_async(state, "session_disconnected");
        }
        SessionPowerEvent::ConsoleConnected | SessionPowerEvent::RemoteConnected => {
            state
                .runaway_guard
                .is_session_disconnected
                .store(false, Ordering::SeqCst);
            show_lifecycle_notice_when_back(state);
        }
        SessionPowerEvent::SystemSuspend => {
            if state.runaway_guard.is_system_sleeping.swap(true, Ordering::SeqCst) {
                return;
            }
            state.runaway_guard.note_session_interrupted();
            state.audio_cues.tear_down();
            cancel_all_local_capture_for_suspend(state);
        }
        SessionPowerEvent::SystemResume => {
            state.runaway_guard.is_system_sleeping.store(false, Ordering::SeqCst);
            show_lifecycle_notice_when_back(state);
        }
    }
}

fn lifecycle_notice(mode: &str, reason: &str) -> (&'static str, &'static str) {
    let title = match mode {
        "command" => "Command cancelled",
        "memo" => "Voice memo cancelled",
        _ => "Dictation cancelled",
    };
    let detail = match reason {
        "system_suspend" => "Your PC went to sleep, so nothing was saved",
        "session_disconnected" => "Your Windows session disconnected, so nothing was saved",
        _ => "Windows was locked, so nothing was saved",
    };
    (title, detail)
}

/// Waits for the lock screen to clear, and for a lock that arrives just after wake, before
/// telling the user what happened to their recording. Stays pending while still locked.
fn show_lifecycle_notice_when_back(state: &Arc<AppState>) {
    let st = Arc::clone(state);
    state.tokio_rt.spawn(async move {
        tokio::time::sleep(LIFECYCLE_NOTICE_DELAY).await;
        if let Some((title, detail)) = st.runaway_guard.take_visible_lifecycle_notice() {
            // A new recording matters more than news about the old one.
            if st.is_dictation_idle() {
                st.show_runaway_notice(title.to_string(), detail.to_string(), false);
            }
        }
    });
}

fn cancel_non_memo_dictation_async(state: &Arc<AppState>, reason: &'static str) {
    let (capture_gen, target_sid, sess, ducker) = {
        let Ok(mut d) = state.dictation.lock() else {
            return;
        };
        if !d.is_recording
            && !matches!(d.phase.as_str(), "starting" | "recording")
            && d.session.is_none()
        {
            return;
        }
        // Preserve an already-actively-recording Voice Memo across lock/disconnect,
        // while cancelling starting memos, active dictations, and active commands.
        let is_active_memo = d.is_recording && d.phase == "recording" && d.mode == "memo";
        if is_active_memo {
            return;
        }
        state.runaway_guard.note_lifecycle_cancellation(&d.mode, reason);
        let detached = d.detach_active_for_cancel();
        state.audio_cues.cancel_pending();
        detached
    };

    if let Some(ref sid) = target_sid {
        state.runaway_guard.disarm_if_matching(None, Some(sid), false);
    } else {
        state.runaway_guard.disarm(false);
    }
    state.sync_audio_cue_capture_active();
    let st = Arc::clone(state);
    state.tokio_rt.spawn_blocking(move || {
        if let Some(s) = sess {
            s.cancel();
        }
        if let Some(mut dk) = ducker {
            let _ = dk.restore();
        }
        st.finish_detached_dictation_cancel(capture_gen, Some(reason));
    });
}

fn cancel_all_local_capture_for_suspend(state: &Arc<AppState>) {
    // Synchronously claim the active session and signal WASAPI stop on the UI thread, without
    // running audio device enumeration or UI snapshots on WM_POWERBROADCAST.
    let (capture_gen, sid, sess, ducker) = {
        let Ok(mut d) = state.dictation.lock() else {
            return;
        };
        if !d.is_recording
            && !matches!(d.phase.as_str(), "starting" | "recording")
            && d.session.is_none()
        {
            return;
        }
        state.runaway_guard.note_lifecycle_cancellation(&d.mode, "system_suspend");
        let detached = d.detach_active_for_cancel();
        state.audio_cues.cancel_pending();
        detached
    };

    if let Some(ref s_id) = sid {
        state.runaway_guard.disarm_if_matching(None, Some(s_id), false);
    } else {
        state.runaway_guard.disarm(false);
    }
    state.sync_audio_cue_capture_active();
    state.set_meeting_mic_muted(false);
    if let Ok(hh) = state.hotkey_handle.lock() {
        if let Some(ref h) = *hh {
            h.sync_recording_active(false);
        }
    }

    let st = Arc::clone(state);
    if sess.is_some() || ducker.is_some() {
        // Wait up to 350ms ONLY for WASAPI capture shutdown before Windows sleeps hardware;
        // device enumeration / indicator / tray / onboarding updates run afterward off the UI thread.
        let (done_tx, done_rx) = std::sync::mpsc::sync_channel::<()>(1);
        std::thread::Builder::new()
            .name("resonant-suspend-capture-close".to_string())
            .spawn(move || {
                if let Some(s) = sess {
                    s.cancel();
                }
                if let Some(mut dk) = ducker {
                    let _ = dk.restore();
                }
                let _ = done_tx.send(());
                st.finish_detached_dictation_cancel(capture_gen, Some("system_suspend"));
            })
            .ok();
        let _ = done_rx.recv_timeout(Duration::from_millis(350));
    } else {
        state.tokio_rt.spawn_blocking(move || {
            st.finish_detached_dictation_cancel(capture_gen, Some("system_suspend"));
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn digital_silence_warns_and_triggers_at_initial_timeout() {
        let mut guard_state = DictationRunawayGuard::new(100.0, RunawayGuardConfig::default(), 0.0);
        for step in 0..450 {
            let t = 100.0 + step as f64 * 0.1;
            guard_state.record_level(0.0, t, false);
        }
        assert!(!guard_state.has_detected_speech);
        assert_eq!(guard_state.evaluate(144.9), Evaluation::Active);
        assert_eq!(
            guard_state.evaluate(145.0),
            Evaluation::Warning {
                reason: TriggerReason::InitialSilence,
                seconds_remaining: 15
            }
        );
        assert_eq!(
            guard_state.evaluate(159.1),
            Evaluation::Warning {
                reason: TriggerReason::InitialSilence,
                seconds_remaining: 1
            }
        );
        assert_eq!(
            guard_state.evaluate(160.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
        assert!(!TriggerReason::InitialSilence.should_preserve_speech_for_dictation());
    }

    #[test]
    fn steady_loud_noise_bed_does_not_count_as_speech() {
        let mut guard_state = DictationRunawayGuard::new(50.0, RunawayGuardConfig::default(), 0.0);
        for step in 0..600 {
            let t = 50.0 + step as f64 * 0.1;
            let level = 0.30 + if step % 2 == 0 { 0.015 } else { -0.015 };
            guard_state.record_level(level, t, false);
        }
        assert!(!guard_state.has_detected_speech);
        assert_eq!(
            guard_state.evaluate(110.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
    }

    #[test]
    fn constant_clipped_mic_does_not_count_as_speech() {
        let mut guard_state = DictationRunawayGuard::new(10.0, RunawayGuardConfig::default(), 0.0);
        for step in 0..600 {
            guard_state.record_level(1.0, 10.0 + step as f64 * 0.1, false);
        }
        assert!(!guard_state.has_detected_speech);
        assert_eq!(
            guard_state.evaluate(70.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
    }

    #[test]
    fn ordinary_typing_bursts_do_not_count_as_speech() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        for step in 0..600 {
            let t = step as f64 * 0.1;
            let phase = step % 6;
            let level = if phase == 1 {
                0.38
            } else if phase == 2 {
                0.42
            } else {
                0.02
            };
            guard_state.record_level(level, t, false);
        }
        assert!(!guard_state.has_detected_speech);
        assert_eq!(
            guard_state.evaluate(60.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
    }

    #[test]
    fn rapid_continuous_typing_suppressed_does_not_count_as_speech() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(0.02, 0.0, false);
        for step in 1..600 {
            guard_state.record_level(0.45, step as f64 * 0.1, true);
        }
        assert!(!guard_state.has_detected_speech);
        assert_eq!(
            guard_state.evaluate(60.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
    }

    #[test]
    fn duplicate_same_timestamp_ticks_cannot_fake_speech_burst() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(0.01, 1.0, false);
        guard_state.record_level(0.45, 2.00, false);
        guard_state.record_level(0.45, 2.01, false);
        guard_state.record_level(0.45, 2.02, false);
        guard_state.record_level(0.45, 2.03, false);
        assert!(!guard_state.has_detected_speech);
    }

    #[test]
    fn quiet_sustained_speech_extends_to_sustained_timeout() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        for step in 0..10 {
            guard_state.record_level(0.0, step as f64 * 0.1, false);
        }
        guard_state.record_level(0.10, 1.0, false);
        guard_state.record_level(0.11, 1.1, false);
        guard_state.record_level(0.11, 1.2, false);
        guard_state.record_level(0.10, 1.3, false);

        assert!(guard_state.has_detected_speech);
        assert_eq!(guard_state.last_speech_uptime, Some(1.3));
        assert_eq!(guard_state.evaluate(120.0), Evaluation::Active);
        assert_eq!(
            guard_state.evaluate(151.3),
            Evaluation::Warning {
                reason: TriggerReason::SustainedSilence,
                seconds_remaining: 30
            }
        );
        assert_eq!(
            guard_state.evaluate(181.3),
            Evaluation::Trigger {
                reason: TriggerReason::SustainedSilence
            }
        );
        assert!(TriggerReason::SustainedSilence.should_preserve_speech_for_dictation());
    }

    #[test]
    fn continuous_speech_over_loud_bed_never_triggers_before_max_duration() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        for second in 0..900 {
            let base = second as f64;
            for sub in 0..10 {
                let t = base + sub as f64 * 0.1;
                let level = if sub < 5 { 0.52 } else { 0.30 };
                guard_state.record_level(level, t, false);
            }
            assert_eq!(guard_state.evaluate(base + 0.9), Evaluation::Active);
        }
        assert!(guard_state.has_detected_speech);
    }

    #[test]
    fn speech_resumption_during_warning_resets_to_active() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(0.01, 0.1, false);
        for offset in 0..4 {
            guard_state.record_level(0.32, 1.0 + offset as f64 * 0.1, false);
        }
        assert!(guard_state.has_detected_speech);

        for step in 14..1520 {
            guard_state.record_level(0.01, step as f64 * 0.1, false);
        }
        assert_eq!(
            guard_state.evaluate(155.0),
            Evaluation::Warning {
                reason: TriggerReason::SustainedSilence,
                seconds_remaining: 27
            }
        );

        for offset in 0..4 {
            guard_state.record_level(0.30, 156.0 + offset as f64 * 0.1, false);
        }
        assert_eq!(guard_state.evaluate(156.4), Evaluation::Active);
        assert_eq!(guard_state.last_speech_uptime, Some(156.3));
    }

    #[test]
    fn max_duration_ceiling_triggers_and_prioritizes_soonest_warning() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(0.02, 7_149.0, false);
        for offset in 0..4 {
            guard_state.record_level(0.48, 7_149.2 + offset as f64 * 0.1, false);
        }
        assert_eq!(
            guard_state.evaluate(7_150.0),
            Evaluation::Warning {
                reason: TriggerReason::MaxDuration,
                seconds_remaining: 50
            }
        );
        assert_eq!(
            guard_state.evaluate(7_200.0),
            Evaluation::Trigger {
                reason: TriggerReason::MaxDuration
            }
        );
        assert!(TriggerReason::MaxDuration.should_preserve_speech_for_dictation());
    }

    #[test]
    fn non_finite_inputs_and_out_of_order_uptimes_do_not_corrupt_state() {
        let mut guard_state = DictationRunawayGuard::new(100.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(f32::NAN, 101.0, false);
        guard_state.record_level(f32::INFINITY, 102.0, false);
        guard_state.record_level(f32::NEG_INFINITY, 103.0, false);
        guard_state.record_level(0.5, f64::NAN, false);
        guard_state.record_level(0.5, 50.0, false);
        assert!(!guard_state.has_detected_speech);
        assert_eq!(guard_state.evaluate(f64::NAN), Evaluation::Active);
        assert_eq!(
            guard_state.evaluate(160.0),
            Evaluation::Trigger {
                reason: TriggerReason::InitialSilence
            }
        );
    }

    #[test]
    fn unchanged_repeated_transcript_does_not_defeat_sustained_silence() {
        let mut guard_state = DictationRunawayGuard::new(100.0, RunawayGuardConfig::default(), 0.0);
        guard_state.note_transcript_speech("send the weekly summary", 105.0);
        assert!(guard_state.has_detected_speech);
        assert_eq!(guard_state.last_speech_uptime, Some(105.0));

        for elapsed in (2..=170).step_by(2) {
            guard_state.note_transcript_speech("send the weekly summary", 105.0 + elapsed as f64);
        }
        assert_eq!(guard_state.last_speech_uptime, Some(105.0));
        assert_eq!(
            guard_state.evaluate(275.0),
            Evaluation::Warning {
                reason: TriggerReason::SustainedSilence,
                seconds_remaining: 10
            }
        );
        assert_eq!(
            guard_state.evaluate(286.0),
            Evaluation::Trigger {
                reason: TriggerReason::SustainedSilence
            }
        );
    }

    #[test]
    fn short_word_on_first_tick_and_rising_noise_floor_latches_preservation() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        // Brief word on very first tick before floor settles, then quiet bed.
        guard_state.record_level(0.32, 0.1, false);
        for step in 2..=30 {
            guard_state.record_level(0.02, step as f64 * 0.1, false);
        }
        assert!(guard_state.has_latched_peak_audio_above_floor);
        // Even if noise floor rises later, preservation stays latched.
        for step in 31..=600 {
            guard_state.record_level(0.35, step as f64 * 0.1, false);
        }
        assert!(guard_state.should_preserve_speech_for_dictation(TriggerReason::InitialSilence, 0.0));
    }

    #[test]
    fn recurring_short_spoken_words_keep_recording_active_past_one_minute() {
        let mut guard_state = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);
        guard_state.record_level(0.01, 0.0, false);
        // Two 300ms bursts within 4s window ("yes ... no")
        for offset in 0..3 {
            guard_state.record_level(0.35, 1.0 + offset as f64 * 0.1, false);
        }
        guard_state.record_level(0.01, 1.5, false);
        for offset in 0..3 {
            guard_state.record_level(0.35, 2.5 + offset as f64 * 0.1, false);
        }
        assert!(guard_state.has_detected_speech);
        assert_eq!(guard_state.evaluate(65.0), Evaluation::Active);
    }

    #[test]
    fn warning_hint_and_notice_strings_match_mac() {
        assert_eq!(
            DictationRunawayGuard::warning_hint_text(TriggerReason::InitialSilence, 15, false),
            "No voice detected — cancelling in 15s"
        );
        assert_eq!(
            DictationRunawayGuard::warning_hint_text(TriggerReason::SustainedSilence, 25, true),
            "No voice detected — saving in 25s"
        );
        assert_eq!(
            DictationRunawayGuard::warning_hint_text(TriggerReason::MaxDuration, 50, true),
            "Recording limit — saving in 50s"
        );
        assert_eq!(
            TriggerReason::InitialSilence.notice_title(false),
            "Recording stopped"
        );
        assert_eq!(
            TriggerReason::SustainedSilence.notice_title(true),
            "Recording saved to History"
        );
        assert_eq!(
            TriggerReason::MaxDuration.notice_title(false),
            "Recording limit reached"
        );
        assert_eq!(
            TriggerReason::InitialSilence.notice_detail(),
            "No voice detected for 1 minute"
        );
        assert_eq!(
            TriggerReason::SustainedSilence.notice_detail(),
            "Stopped after 3 minutes of silence"
        );
        assert_eq!(
            TriggerReason::MaxDuration.notice_detail(),
            "Stopped after 2 hours to protect your session"
        );
    }

    #[test]
    fn db_normalization_uses_linear_scale_and_decimates_15hz_callbacks() {
        // Perceptual CaptureLevelSnapshot.level (-54 dB) would be ~0.224 (norm^0.65),
        // whereas Mac's guard expects linear (dB + 60) / 60 = 0.10.
        assert!((normalized_audio_power(-54.0) - 0.10).abs() < 1e-5);
        assert!((normalized_audio_power(-60.0) - 0.0).abs() < 1e-5);
        assert!((normalized_audio_power(-120.0) - 0.0).abs() < 1e-5);
        assert!((normalized_audio_power(0.0) - 1.0).abs() < 1e-5);

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            state
                .runaway_guard
                .arm_for_session(&state, "sid-1", "dictation", -120.0, None);
            let t0 = state.runaway_guard.monotonic_secs();

            // Simulate 15 Hz callbacks (66.7ms spacing): 3 rapid clicks in one ~100ms window
            // must NOT trigger 4 consecutive ticks unless they span separate decimated buckets.
            state.runaway_guard.record_level_db_at(-60.0, t0 + 0.05, true, false);
            state.runaway_guard.record_level_db_at(-30.0, t0 + 0.15, true, false);
            state.runaway_guard.record_level_db_at(-30.0, t0 + 0.21, true, false); // same bucket (<95ms)
            state.runaway_guard.record_level_db_at(-30.0, t0 + 0.26, true, false);
            state.runaway_guard.record_level_db_at(-30.0, t0 + 0.37, true, false);
            {
                let g = state.runaway_guard.inner.lock().unwrap();
                let gs = g.guard_state.as_ref().unwrap();
                // Only 3 distinct buckets stepped after baseline (0.15, 0.26, 0.37) -> < 4 required ticks
                assert!(!gs.has_detected_speech);
            }
            // Fourth distinct bucket at t0 + 0.48 confirms sustained voiced speech.
            state.runaway_guard.record_level_db_at(-30.0, t0 + 0.48, true, false);
            {
                let g = state.runaway_guard.inner.lock().unwrap();
                let gs = g.guard_state.as_ref().unwrap();
                assert!(gs.has_detected_speech);
            }
            state.runaway_guard.disarm(false);
        });
    }

    #[test]
    fn stale_trigger_cannot_cancel_newer_recording_session() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();

            // Simulate active session "sid-new" while an old trigger tries to act on "sid-old".
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-new".into());
            }
            state
                .runaway_guard
                .arm_for_session(&state, "sid-new", "dictation", -120.0, None);
            let old_snapshot = DictationRunawayGuard::new(0.0, RunawayGuardConfig::default(), 0.0);

            execute_runaway_trigger(
                &state,
                TriggerReason::InitialSilence,
                "sid-old",
                "dictation",
                &old_snapshot,
                false,
                1,
            );

            let d = state.dictation.lock().unwrap();
            assert!(d.is_recording);
            assert_eq!(d.session_id.as_deref(), Some("sid-new"));
            drop(d);
            state.runaway_guard.disarm(false);
        });
    }

    #[test]
    fn session_lock_and_suspend_admission_and_memo_preservation_rules() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();

            state.runaway_guard.note_listener_registration(1, true);
            // 1. Screen lock cancels active dictation (non-memo) and blocks new starts until unlock.
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-dict".into());
            }
            handle_session_power_event(&state, SessionPowerEvent::SessionLocked);
            assert!(state.runaway_guard.is_capture_blocked());
            assert!(Arc::clone(&state).start_dictation("dictation").is_err());

            // Give blocking task spawned on tokio_rt a brief turn to run.
            tokio::time::sleep(Duration::from_millis(40)).await;
            {
                let d = state.dictation.lock().unwrap();
                assert!(!d.is_recording);
                assert_eq!(d.phase, "idle");
            }

            // Unlock clears admission block.
            handle_session_power_event(&state, SessionPowerEvent::SessionUnlocked);
            assert!(!state.runaway_guard.is_capture_blocked());

            // 2. Screen lock preserves an ALREADY actively recording Voice Memo (and Meetings).
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "memo".into();
                d.session_id = Some("sid-memo".into());
            }
            handle_session_power_event(&state, SessionPowerEvent::SessionLocked);
            tokio::time::sleep(Duration::from_millis(40)).await;
            {
                let d = state.dictation.lock().unwrap();
                assert!(d.is_recording, "active memo must survive session lock");
                assert_eq!(d.session_id.as_deref(), Some("sid-memo"));
            }

            // 3. System suspend DOES cancel active local memo capture before sleep, and resume recovers.
            handle_session_power_event(&state, SessionPowerEvent::SystemSuspend);
            assert!(state.runaway_guard.is_system_sleeping());
            {
                let d = state.dictation.lock().unwrap();
                assert!(!d.is_recording, "suspend must tear down local memo capture");
                assert_eq!(d.phase, "idle");
            }
            handle_session_power_event(&state, SessionPowerEvent::SessionUnlocked);
            handle_session_power_event(&state, SessionPowerEvent::SystemResume);
            assert!(!state.runaway_guard.is_capture_blocked());
        });
    }

    #[test]
    fn evenly_spaced_15hz_callbacks_step_at_10hz_without_stretch() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            state
                .runaway_guard
                .arm_for_session(&state, "sid-15hz", "dictation", -120.0, None);
            let t0 = state.runaway_guard.monotonic_secs();

            // 5.0 seconds of evenly spaced 15 Hz callbacks: baseline at step 0, then 75 voiced callbacks.
            state
                .runaway_guard
                .record_level_db_at(-60.0, t0, true, false);
            for step in 1..=75 {
                let t = t0 + step as f64 / 15.0;
                state
                    .runaway_guard
                    .record_level_db_at(-30.0, t, true, false);
            }
            {
                let g = state.runaway_guard.inner.lock().unwrap();
                let gs = g.guard_state.as_ref().unwrap();
                assert!(gs.has_detected_speech);
                assert_eq!(
                    g.stepped_tick_count, 51,
                    "baseline + 5.0s of 15 Hz input must step 51 times at 10 Hz rather than ~38 times at 7.5 Hz"
                );
            }
            state.runaway_guard.disarm(false);
        });
    }

    #[test]
    fn stale_session_disarm_leaves_newer_watchdog_intact() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-B".into());
            }
            state
                .runaway_guard
                .note_capture_attempt_started("sid-B", "dictation", "hold");
            state
                .runaway_guard
                .arm_for_session(&state, "sid-B", "dictation", -120.0, None);

            let current_gen = { state.runaway_guard.inner.lock().unwrap().generation };
            assert!(!state.runaway_guard.disarm_if_matching(
                Some(current_gen),
                Some("sid-A"),
                false,
            ));
            assert!(!state.runaway_guard.disarm_if_matching(
                Some(current_gen.wrapping_sub(1)),
                Some("sid-B"),
                false,
            ));

            // Stale tick for sid-A observing active sid-B must exit without disarming B.
            assert!(!evaluate_runaway_guard_tick(&state, current_gen, "sid-A", 1));
            {
                let g = state.runaway_guard.inner.lock().unwrap();
                assert_eq!(g.active_session_id.as_deref(), Some("sid-B"));
                assert!(g.guard_state.is_some());
            }
            state
                .runaway_guard
                .disarm_if_matching(Some(current_gen), Some("sid-B"), false);
        });
    }

    #[test]
    fn lifecycle_cancellation_notice_waits_until_the_user_is_back() {
        let guard = RunawayGuardRuntime::new();
        for flag in [&guard.is_screen_locked, &guard.is_session_disconnected] {
            flag.store(false, Ordering::SeqCst);
        }
        assert_eq!(guard.take_visible_lifecycle_notice(), None);

        // Slept, then woke to the lock screen: hold the notice until unlock, then show it once.
        guard.is_system_sleeping.store(true, Ordering::SeqCst);
        guard.note_lifecycle_cancellation("dictation", "system_suspend");
        guard.is_screen_locked.store(true, Ordering::SeqCst);
        guard.is_system_sleeping.store(false, Ordering::SeqCst);
        assert_eq!(guard.take_visible_lifecycle_notice(), None);
        guard.is_screen_locked.store(false, Ordering::SeqCst);
        assert_eq!(
            guard.take_visible_lifecycle_notice(),
            Some(("Dictation cancelled", "Your PC went to sleep, so nothing was saved"))
        );
        assert_eq!(guard.take_visible_lifecycle_notice(), None);
        assert_eq!(
            lifecycle_notice("command", "screen_locked"),
            ("Command cancelled", "Windows was locked, so nothing was saved")
        );
    }

    #[test]
    fn session_lock_synchronously_claims_recording_before_queued_stop_runs() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-race".into());
            }
            state
                .runaway_guard
                .note_capture_attempt_started("sid-race", "dictation", "hold");
            state
                .runaway_guard
                .arm_for_session(&state, "sid-race", "dictation", -120.0, None);

            handle_session_power_event(&state, SessionPowerEvent::SessionLocked);
            // Without yielding to any background worker, the session is already detached/idle
            // so a queued hotkey release cannot transcribe or paste.
            {
                let d = state.dictation.lock().unwrap();
                assert!(!d.is_recording);
                assert_eq!(d.phase, "idle");
                assert!(d.session_id.is_none());
            }
            let stop_res = Arc::clone(&state)
                .stop_dictation_with_options(StopDictationOptions {
                    expected_session_id: Some("sid-race".into()),
                    ..Default::default()
                })
                .unwrap();
            assert!(!stop_res.saved_to_history);
            assert_eq!(stop_res.payload["isRecording"], serde_json::json!(false));
        });
    }

    #[test]
    fn delayed_arm_for_stale_session_cannot_disarm_active_session_watchdog() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-B".into());
            }
            state
                .runaway_guard
                .note_capture_attempt_started("sid-B", "dictation", "hold");
            state
                .runaway_guard
                .arm_for_session(&state, "sid-B", "dictation", -120.0, None);
            let arm_before = state.runaway_guard.arm_count();
            let gen_before = { state.runaway_guard.inner.lock().unwrap().generation };

            // Delayed start completion for sid-A arrives after sid-B took ownership.
            state
                .runaway_guard
                .arm_for_session(&state, "sid-A", "dictation", -120.0, None);
            assert_eq!(state.runaway_guard.arm_count(), arm_before);
            {
                let g = state.runaway_guard.inner.lock().unwrap();
                assert_eq!(g.generation, gen_before);
                assert_eq!(g.active_session_id.as_deref(), Some("sid-B"));
                assert!(g.guard_state.is_some());
            }
            state
                .runaway_guard
                .disarm_if_matching(Some(gen_before), Some("sid-B"), false);
        });
    }

    #[test]
    fn capture_admission_without_a_listener_follows_live_session_state() {
        let snap = |is_locked, is_disconnected| {
            move || {
                Some(SessionStateSnapshot {
                    is_locked,
                    is_disconnected,
                })
            }
        };
        let guard = RunawayGuardRuntime::new();
        // No window has ever listened, e.g. while running from the tray only.
        assert!(!guard.ensure_capture_allowed_with(|_| false, snap(true, false)));
        assert!(guard.ensure_capture_allowed_with(|_| false, snap(false, false)));
        // Registration failed: dictation still works, and a live lock still blocks it.
        guard.note_listener_registration(100, false);
        assert!(guard.ensure_capture_allowed_with(|_| false, snap(false, false)));
        assert!(!guard.ensure_capture_allowed_with(|_| false, snap(true, false)));
        assert!(!guard.ensure_capture_allowed_with(|_| false, snap(false, true)));
        // A stale lock flag can't outlive the lock, and an unreadable state never blocks.
        assert!(guard.ensure_capture_allowed_with(|_| false, snap(false, false)));
        guard.is_screen_locked.store(true, Ordering::SeqCst);
        assert!(guard.ensure_capture_allowed_with(|_| false, || None));

        // Closing the only listener window falls back to the live state as well.
        guard.note_listener_registration(200, true);
        guard.note_listener_destroyed(200);
        guard.note_listener_destroyed(100);
        assert!(guard.ensure_capture_allowed_with(|_| false, snap(false, false)));

        // Suspend always blocks.
        guard.is_system_sleeping.store(true, Ordering::SeqCst);
        assert!(!guard.ensure_capture_allowed_with(|_| true, snap(false, false)));
    }

    #[test]
    fn capture_admission_with_a_listener_uses_session_events() {
        let guard = RunawayGuardRuntime::new();
        guard.note_listener_registration(100, true);
        guard.is_session_disconnected.store(false, Ordering::SeqCst);
        guard.is_screen_locked.store(true, Ordering::SeqCst);
        let no_query = || -> Option<SessionStateSnapshot> { panic!("must not query WTS") };
        assert!(!guard.ensure_capture_allowed_with(|_| false, no_query));
        guard.is_screen_locked.store(false, Ordering::SeqCst);
        assert!(guard.ensure_capture_allowed_with(|_| false, no_query));
    }

    #[test]
    fn lock_disconnect_and_sleep_stop_delivery_even_after_the_user_is_back() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            let guard = &state.runaway_guard;
            guard.note_listener_registration(1, true);
            handle_session_power_event(&state, SessionPowerEvent::SessionUnlocked);
            handle_session_power_event(&state, SessionPowerEvent::ConsoleConnected);
            for (gone, back) in [
                (SessionPowerEvent::SessionLocked, SessionPowerEvent::SessionUnlocked),
                (SessionPowerEvent::RemoteDisconnected, SessionPowerEvent::RemoteConnected),
                (SessionPowerEvent::SystemSuspend, SessionPowerEvent::SystemResume),
            ] {
                // The recording has stopped and is being transcribed, so nothing is cancelled.
                let epoch = guard.lifecycle_epoch();
                assert!(guard.delivery_still_allowed(epoch));
                handle_session_power_event(&state, gone);
                assert!(!guard.delivery_still_allowed(epoch));
                handle_session_power_event(&state, back);
                assert!(!guard.delivery_still_allowed(epoch));
                assert!(guard.delivery_still_allowed(guard.lifecycle_epoch()));
            }
        });
    }

    #[test]
    fn a_lock_found_by_the_watchdog_cancels_the_recording() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let tmp = tempfile::tempdir().unwrap();
            let state = AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap();
            {
                let mut d = state.dictation.lock().unwrap();
                d.is_recording = true;
                d.phase = "recording".into();
                d.mode = "dictation".into();
                d.session_id = Some("sid-lock".into());
            }
            state.runaway_guard.note_listener_registration(1, true);
            state
                .runaway_guard
                .arm_for_session(&state, "sid-lock", "dictation", -120.0, None);
            let generation = state.runaway_guard.inner.lock().unwrap().generation;
            let epoch = state.runaway_guard.lifecycle_epoch();
            // Locked, but no window delivered the event.
            state.runaway_guard.is_screen_locked.store(true, Ordering::SeqCst);
            assert!(!evaluate_runaway_guard_tick(&state, generation, "sid-lock", 1));
            assert!(!state.dictation.lock().unwrap().is_recording);
            assert_ne!(state.runaway_guard.lifecycle_epoch(), epoch);
        });
    }
}
