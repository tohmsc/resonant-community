//! Real Windows WASAPI system loopback capture for meetings (`AUDCLNT_STREAMFLAGS_LOOPBACK`),
//! capturing synchronized 16kHz mono `mic` ("me") and `system` ("them") tracks, silence/health
//! diagnostics, 15Hz dual-meter level updates, and optional stereo WAV recording.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use tracing::{debug, warn};
use wasapi::{DeviceEnumerator, Direction, StreamMode};

use crate::audio::capture::{
    StreamingResampler, TARGET_SAMPLE_RATE, compute_rms_and_db, decode_wasapi_bytes_to_mono_f32,
    normalized_audio_power, open_capture_device, perceptual_mic_level, wave_format_sample_type,
};
use crate::audio::ComGuard;

/// Configuration for a dual-track meeting audio capture session.
#[derive(Debug, Clone)]
pub struct LoopbackConfig {
    /// Optional specific WASAPI capture device UID; `None` uses the Windows default mic.
    pub mic_device_uid: Option<String>,
    /// When `true` (Call Mode), captures Windows system playback via WASAPI loopback
    /// alongside the microphone. When `false` (Room Mode), captures microphone only.
    pub capture_system_audio: bool,
    /// Optional destination path for a stereo 16-bit PCM 16kHz WAV (L = mic, R = system).
    pub save_stereo_wav_path: Option<PathBuf>,
    /// Meter update cadence in Hz (default 15Hz).
    pub level_push_hz: u32,
}

impl Default for LoopbackConfig {
    fn default() -> Self {
        Self {
            mic_device_uid: None,
            capture_system_audio: true,
            save_stereo_wav_path: None,
            level_push_hz: 15,
        }
    }
}

/// Dual-channel meeting audio level payload matching `meeting.level` (`{ me, them }`).
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MeetingLevels {
    /// Local microphone perceptual level in `0.0..=1.0`.
    pub me: f64,
    /// Remote system loopback perceptual level in `0.0..=1.0`.
    pub them: f64,
}

pub const MIC_FIRST_BUFFER_GRACE_SECS: f64 = 3.0;
pub const MIC_STALLED_AFTER_SECS: f64 = 4.0;
pub const MIC_DIGITAL_SILENCE_WARNING_AFTER_SECS: f64 = 5.0;
pub const SYSTEM_SILENCE_START_GRACE_SECS: f64 = 8.0;
pub const SYSTEM_SILENCE_CUMULATIVE_MIC_SECS: f64 = 30.0;
pub const SYSTEM_SILENCE_MIC_GATE: f64 = 0.04;
pub const NON_ZERO_AUDIO_FLOOR: f32 = 1e-6;

/// Shortens microphone device names for compact indicator warning labels, matching Mac's
/// `MicLabelFormatter.compactName`.
pub fn compact_mic_name(name: &str) -> String {
    let collapsed = name.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return String::new();
    }

    // Strip parenthesized / bracketed metadata such as `(Realtek(R) Audio)` or `(USB Audio)`.
    let mut stripped = String::with_capacity(collapsed.len());
    let mut paren_depth = 0usize;
    let mut bracket_depth = 0usize;
    for ch in collapsed.chars() {
        match ch {
            '(' => paren_depth += 1,
            ')' if paren_depth > 0 => paren_depth -= 1,
            '[' => bracket_depth += 1,
            ']' if bracket_depth > 0 => bracket_depth -= 1,
            _ if paren_depth == 0 && bracket_depth == 0 => stripped.push(ch),
            _ => {}
        }
    }
    let mut result = stripped.split_whitespace().collect::<Vec<_>>().join(" ");
    if result.is_empty() {
        result = collapsed;
    }

    for marker in ["\u{2019}s ", "'s "] {
        if let Some(pos) = result.find(marker) {
            if !result[..pos].contains(' ') {
                let rest = result[pos + marker.len()..].trim();
                if !rest.is_empty() {
                    result = rest.to_string();
                }
                break;
            }
        }
    }

    let lower = result.to_ascii_lowercase();
    for suffix in [" microphone", " mic", " audio", " input"] {
        if lower.ends_with(suffix) && result.len() > suffix.len() {
            let trimmed = result[..result.len() - suffix.len()].trim();
            if !trimmed.is_empty() {
                result = if matches!(trimmed.to_ascii_lowercase().as_str(), "built-in" | "internal")
                {
                    format!("{trimmed} Mic")
                } else {
                    trimmed.to_string()
                };
            }
            break;
        }
    }

    const MAX_CHARS: usize = 22;
    let char_count = result.chars().count();
    if char_count <= MAX_CHARS {
        return result;
    }
    let head: String = result.chars().take(MAX_CHARS - 1).collect();
    format!("{}…", head.trim_end())
}

/// Real-time audio health / silence diagnostic state for a meeting recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MeetingAudioHealth {
    Healthy,
    MicSilent(Option<String>),
    MicNotResponding(Option<String>),
    SystemNoAudioDetected,
    SystemCaptureFailed(String),
    BothTracksFailed(String),
    DeviceLost(String),
}

impl MeetingAudioHealth {
    /// Returns an optional user-facing status string matching `LiveMeeting.audioHealth`.
    pub fn as_status_string(&self) -> Option<String> {
        match self {
            Self::Healthy => None,
            Self::MicSilent(Some(dev)) if !dev.trim().is_empty() => {
                Some(format!("No sound from {dev}. Check your microphone."))
            }
            Self::MicSilent(_) => Some("No microphone signal detected".to_string()),
            Self::MicNotResponding(_) => Some("Microphone isn\u{2019}t responding".to_string()),
            Self::SystemNoAudioDetected => {
                Some("Not hearing the other side. Check your system audio device.".to_string())
            }
            Self::SystemCaptureFailed(msg) => {
                Some(format!("System audio capture failed: {msg}"))
            }
            Self::BothTracksFailed(_) => Some(
                "Neither microphone nor system audio is capturing. Check your audio devices in Settings."
                    .to_string(),
            ),
            Self::DeviceLost(msg) => Some(format!("Audio device interrupted: {msg}")),
        }
    }

    /// Returns concise indicator warning `(message, subtype)` matching Mac `GlassPillStates`.
    pub fn indicator_warning(&self, is_recording_active: bool) -> Option<(String, &'static str)> {
        match self {
            Self::Healthy => None,
            Self::SystemNoAudioDetected => {
                let msg = if is_recording_active {
                    "Still recording. No call audio detected"
                } else {
                    "Not hearing the other side"
                };
                Some((msg.to_string(), "meetingSystemAudio"))
            }
            Self::SystemCaptureFailed(_) => {
                let msg = if is_recording_active {
                    "Recording you, not others"
                } else {
                    "System audio capture failed"
                };
                Some((msg.to_string(), "meetingSystemAudio"))
            }
            Self::MicSilent(dev) => {
                let msg = if is_recording_active {
                    let compact = dev
                        .as_deref()
                        .map(compact_mic_name)
                        .filter(|s| !s.is_empty());
                    match compact {
                        Some(name) => format!("Still recording. No sound from {name}"),
                        None => "Still recording. No sound from your mic".to_string(),
                    }
                } else {
                    dev.as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(|d| format!("No sound from {d}"))
                        .unwrap_or_else(|| "No sound from your mic".to_string())
                };
                Some((msg, "microphone"))
            }
            Self::MicNotResponding(_) => {
                let msg = if is_recording_active {
                    "Still recording. Mic isn\u{2019}t responding"
                } else {
                    "Microphone isn\u{2019}t responding"
                };
                Some((msg.to_string(), "microphone"))
            }
            Self::BothTracksFailed(_) => {
                Some(("No audio capturing — check devices".to_string(), "microphone"))
            }
            Self::DeviceLost(msg) => {
                let lower = msg.to_ascii_lowercase();
                if lower.contains("system audio") || lower.contains("loopback") {
                    let text = if is_recording_active {
                        "Recording you, not others"
                    } else {
                        "System audio capture failed"
                    };
                    Some((text.to_string(), "meetingSystemAudio"))
                } else {
                    let text = if is_recording_active {
                        "Still recording. Mic isn\u{2019}t responding"
                    } else {
                        "Microphone isn\u{2019}t responding"
                    };
                    Some((text.to_string(), "microphone"))
                }
            }
        }
    }

    pub fn serialized_health_tag(&self) -> Option<&'static str> {
        match self {
            Self::Healthy => None,
            Self::MicSilent(_) => Some("mic_silent"),
            Self::MicNotResponding(_) => Some("mic_stalled"),
            Self::SystemNoAudioDetected => Some("system_silent"),
            Self::SystemCaptureFailed(_) => Some("system_capture_failed"),
            Self::BothTracksFailed(_) => Some("both_tracks_failed"),
            Self::DeviceLost(_) => Some("device_lost"),
        }
    }
}

/// Snapshot of runtime counters fed into [`MeetingAudioHealthTracker::tick`].
#[derive(Debug, Clone, Copy)]
pub struct HealthTickInput<'a> {
    pub is_paused: bool,
    pub is_mic_muted: bool,
    pub capture_system: bool,
    pub system_active: bool,
    pub mic_buffer_count: u64,
    pub mic_has_non_zero: bool,
    pub system_has_non_zero: bool,
    pub mic_level: f64,
    pub system_level: f64,
    pub mic_device_name: Option<&'a str>,
    pub mic_error: Option<&'a str>,
    pub system_error: Option<&'a str>,
    pub device_error: Option<&'a str>,
}

/// Stateful policy tracker implementing startup grace, buffer-progress tracking, and
/// sustained-speech gating matching Mac `MeetingAudioHealthPolicy`.
#[derive(Debug, Clone)]
pub struct MeetingAudioHealthTracker {
    seconds_since_start: f64,
    last_mic_buffer_count: u64,
    seconds_since_mic_buffer_advance: f64,
    seconds_of_mic_digital_silence: f64,
    has_ever_seen_mic_non_zero: bool,
    has_ever_seen_system_audio: bool,
    cumulative_mic_active_seconds: f64,
    system_silence_tripped: bool,
    mic_stalled: bool,
    mic_silent_tripped: bool,
}

impl Default for MeetingAudioHealthTracker {
    fn default() -> Self {
        Self::new()
    }
}

impl MeetingAudioHealthTracker {
    pub fn new() -> Self {
        Self {
            seconds_since_start: 0.0,
            last_mic_buffer_count: 0,
            seconds_since_mic_buffer_advance: 0.0,
            seconds_of_mic_digital_silence: 0.0,
            has_ever_seen_mic_non_zero: false,
            has_ever_seen_system_audio: false,
            cumulative_mic_active_seconds: 0.0,
            system_silence_tripped: false,
            mic_stalled: false,
            mic_silent_tripped: false,
        }
    }

    pub fn tick(&mut self, dt: f64, input: HealthTickInput<'_>) -> MeetingAudioHealth {
        if input.is_paused {
            if input.mic_buffer_count > self.last_mic_buffer_count {
                self.last_mic_buffer_count = input.mic_buffer_count;
            }
            self.seconds_since_mic_buffer_advance = 0.0;
        } else {
            let step = dt.max(0.0);
            self.seconds_since_start += step;

            // 1. Evaluate microphone buffer progress & digital-silence health even if system loopback failed.
            if input.is_mic_muted {
                if input.mic_buffer_count > self.last_mic_buffer_count {
                    self.last_mic_buffer_count = input.mic_buffer_count;
                }
                self.seconds_since_mic_buffer_advance = 0.0;
                self.mic_stalled = false;
            } else {
                let mic_advanced = input.mic_buffer_count > self.last_mic_buffer_count;
                if mic_advanced {
                    self.last_mic_buffer_count = input.mic_buffer_count;
                    self.seconds_since_mic_buffer_advance = 0.0;
                    self.mic_stalled = false;
                } else {
                    self.seconds_since_mic_buffer_advance += step;
                }

                if input.mic_buffer_count == 0 {
                    if self.seconds_since_start >= MIC_FIRST_BUFFER_GRACE_SECS {
                        self.mic_stalled = true;
                    }
                } else if !mic_advanced && self.seconds_since_mic_buffer_advance >= MIC_STALLED_AFTER_SECS {
                    self.mic_stalled = true;
                }

                if input.mic_has_non_zero {
                    self.has_ever_seen_mic_non_zero = true;
                    self.seconds_of_mic_digital_silence = 0.0;
                    self.mic_silent_tripped = false;
                } else if input.mic_buffer_count > 0 && !self.has_ever_seen_mic_non_zero {
                    self.seconds_of_mic_digital_silence += step;
                    if self.seconds_of_mic_digital_silence >= MIC_DIGITAL_SILENCE_WARNING_AFTER_SECS {
                        self.mic_silent_tripped = true;
                    }
                }
            }

            // 2. Evaluate system loopback silence once Call Mode is active.
            if input.capture_system && input.system_active && input.system_error.is_none() {
                if input.system_has_non_zero || input.system_level > 0.0 {
                    self.has_ever_seen_system_audio = true;
                    self.cumulative_mic_active_seconds = 0.0;
                    self.system_silence_tripped = false;
                } else if !self.has_ever_seen_system_audio
                    && self.seconds_since_start >= SYSTEM_SILENCE_START_GRACE_SECS
                    && !input.is_mic_muted
                    && input.mic_level >= SYSTEM_SILENCE_MIC_GATE
                {
                    self.cumulative_mic_active_seconds += step;
                    if self.cumulative_mic_active_seconds >= SYSTEM_SILENCE_CUMULATIVE_MIC_SECS {
                        self.system_silence_tripped = true;
                    }
                }
            }
        }

        let mic_failed = input.mic_error.is_some() || self.mic_stalled || self.mic_silent_tripped;
        if let Some(sys_err) = input.system_error {
            if mic_failed {
                return MeetingAudioHealth::BothTracksFailed(sys_err.to_string());
            }
            return MeetingAudioHealth::SystemCaptureFailed(sys_err.to_string());
        }
        if let Some(err) = input.mic_error {
            return MeetingAudioHealth::MicNotResponding(Some(err.to_string()));
        }
        if let Some(err) = input.device_error {
            return MeetingAudioHealth::DeviceLost(err.to_string());
        }

        self.current_non_error_state(input.mic_device_name)
    }

    fn current_non_error_state(&self, mic_device_name: Option<&str>) -> MeetingAudioHealth {
        if self.mic_stalled {
            return MeetingAudioHealth::MicNotResponding(mic_device_name.map(str::to_string));
        }
        if self.mic_silent_tripped {
            return MeetingAudioHealth::MicSilent(mic_device_name.map(str::to_string));
        }
        if self.system_silence_tripped {
            return MeetingAudioHealth::SystemNoAudioDetected;
        }
        MeetingAudioHealth::Healthy
    }
}

/// Final dual-track audio output produced when a `MeetingLoopbackSession` stops.
#[derive(Debug, Clone)]
pub struct MeetingAudioCapture {
    /// Local microphone track at 16kHz mono `f32`.
    pub mic_16k: Vec<f32>,
    /// Remote system loopback track at 16kHz mono `f32` (empty in Room Mode).
    pub system_16k: Vec<f32>,
    /// Balanced mono mix of `mic_16k` and `system_16k` at 16kHz.
    pub mixed_16k: Vec<f32>,
    /// Active (non-paused) recording duration in seconds.
    pub duration_secs: f64,
    /// Saved stereo WAV path if requested and written.
    pub wav_path: Option<PathBuf>,
    /// Friendly name of the active microphone.
    pub mic_device_name: Option<String>,
    /// Friendly name of the loopback render endpoint.
    pub system_device_name: Option<String>,
    /// Final audio health status.
    pub health: MeetingAudioHealth,
}

/// Mixes `mic` and `system` 16kHz mono tracks into a balanced mono buffer using
/// smooth soft-clipping (`tanh`) when both tracks speak simultaneously.
pub fn mix_tracks(mic: &[f32], system: &[f32]) -> Vec<f32> {
    if system.is_empty() {
        return mic.to_vec();
    }
    if mic.is_empty() {
        return system.to_vec();
    }
    let len = mic.len().max(system.len());
    let mut mixed = Vec::with_capacity(len);
    for i in 0..len {
        let m = mic.get(i).copied().unwrap_or(0.0);
        let s = system.get(i).copied().unwrap_or(0.0);
        let sum = m + s;
        // Soft-limit only above +/-0.95 to preserve clean speech dynamics without hard clipping.
        let out = if sum.abs() > 0.95 {
            sum.tanh()
        } else {
            sum
        };
        mixed.push(out.clamp(-1.0, 1.0));
    }
    mixed
}

/// Writes dual-track meeting audio as a 16-bit PCM stereo WAV (Left = mic, Right = system).
pub fn write_stereo_wav(
    path: &Path,
    left_mic: &[f32],
    right_system: &[f32],
    sample_rate: u32,
) -> Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("Failed to create WAV directory {}", parent.display()))?;
        }
    }
    let spec = hound::WavSpec {
        channels: 2,
        sample_rate: sample_rate.max(1),
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    let mut writer = hound::WavWriter::create(path, spec)
        .with_context(|| format!("Failed to create stereo WAV {}", path.display()))?;
    let frames = left_mic.len().max(right_system.len());
    for i in 0..frames {
        let l = left_mic.get(i).copied().unwrap_or(0.0);
        let r = right_system.get(i).copied().unwrap_or(0.0);
        let l16 = (if l.is_finite() { l.clamp(-1.0, 1.0) } else { 0.0 } * i16::MAX as f32).round()
            as i16;
        let r16 = (if r.is_finite() { r.clamp(-1.0, 1.0) } else { 0.0 } * i16::MAX as f32).round()
            as i16;
        writer.write_sample(l16)?;
        writer.write_sample(r16)?;
    }
    writer.finalize()?;
    Ok(())
}

struct LoopbackSharedState {
    mic_samples: Mutex<Vec<f32>>,
    system_samples: Mutex<Vec<f32>>,
    mixed_i16: Mutex<Vec<i16>>,
    wav_writer: Mutex<Option<hound::WavWriter<std::io::BufWriter<std::fs::File>>>>,
    save_wav_path: Mutex<Option<PathBuf>>,
    system_active: AtomicBool,
    mic_buffer_count: AtomicU64,
    mic_has_non_zero: AtomicBool,
    system_has_non_zero: AtomicBool,
    last_mic_audible_ms: AtomicU64,
    last_system_audible_ms: AtomicU64,
    levels: Mutex<MeetingLevels>,
    mic_device_name: Mutex<Option<String>>,
    system_device_name: Mutex<Option<String>>,
    mic_capture_error: Mutex<Option<String>>,
    system_capture_error: Mutex<Option<String>>,
    device_error: Mutex<Option<String>>,
    health_state: Mutex<MeetingAudioHealth>,
    capture_system: bool,
    started_at: Instant,
}

fn float_to_i16(s: f32) -> i16 {
    let clamped = if s.is_finite() {
        s.clamp(-1.0, 1.0)
    } else {
        0.0
    };
    (clamped * i16::MAX as f32).round() as i16
}

const MAX_TRACK_SKEW_SAMPLES: usize = TARGET_SAMPLE_RATE as usize * 2;

fn flush_shared_audio(shared: &LoopbackSharedState, drain_all: bool) -> Result<()> {
    let (mic_chunk, sys_chunk) = {
        let mut mic = shared.mic_samples.lock().expect("mic mutex poisoned");
        let mut sys = shared.system_samples.lock().expect("sys mutex poisoned");
        let wait_system = !drain_all && shared.system_active.load(Ordering::SeqCst);
        let avail = if drain_all {
            mic.len().max(sys.len())
        } else if wait_system {
            let min_len = mic.len().min(sys.len());
            let max_len = mic.len().max(sys.len());
            if max_len > MAX_TRACK_SKEW_SAMPLES {
                (max_len - MAX_TRACK_SKEW_SAMPLES).max(min_len)
            } else {
                min_len
            }
        } else {
            mic.len()
        };
        if avail == 0 {
            return Ok(());
        }
        let take_m = avail.min(mic.len());
        let mut m: Vec<f32> = mic.drain(..take_m).collect();
        if m.len() < avail {
            m.resize(avail, 0.0);
        }
        let take_s = avail.min(sys.len());
        let mut s: Vec<f32> = sys.drain(..take_s).collect();
        if s.len() < avail && shared.capture_system {
            s.resize(avail, 0.0);
        }
        (m, s)
    };

    if mic_chunk.is_empty() && sys_chunk.is_empty() {
        return Ok(());
    }

    let len = mic_chunk.len().max(sys_chunk.len());
    // Preserve mixed 16kHz transcript audio in memory before attempting fallible WAV I/O.
    {
        let mut mixed_out = shared.mixed_i16.lock().expect("mixed mutex poisoned");
        mixed_out.reserve(len);
        for i in 0..len {
            let m = mic_chunk.get(i).copied().unwrap_or(0.0);
            let s = sys_chunk.get(i).copied().unwrap_or(0.0);
            let sum = m + s;
            let out = if sum.abs() > 0.95 { sum.tanh() } else { sum };
            mixed_out.push(float_to_i16(out));
        }
    }

    let wav_res: Result<()> = (|| {
        let mut writer_guard = shared.wav_writer.lock().expect("wav writer mutex poisoned");
        if writer_guard.is_none() {
            let maybe_path = shared
                .save_wav_path
                .lock()
                .expect("wav path mutex poisoned")
                .clone();
            if let Some(ref path) = maybe_path {
                if let Some(parent) = path.parent() {
                    if !parent.as_os_str().is_empty() {
                        std::fs::create_dir_all(parent).with_context(|| {
                            format!("Failed to create WAV directory {}", parent.display())
                        })?;
                    }
                }
                let spec = hound::WavSpec {
                    channels: 2,
                    sample_rate: TARGET_SAMPLE_RATE.max(1),
                    bits_per_sample: 16,
                    sample_format: hound::SampleFormat::Int,
                };
                *writer_guard = Some(
                    hound::WavWriter::create(path, spec)
                        .with_context(|| format!("Failed to create stereo WAV {}", path.display()))?,
                );
            }
        }
        if let Some(ref mut writer) = *writer_guard {
            for i in 0..len {
                let l = mic_chunk.get(i).copied().unwrap_or(0.0);
                let r = sys_chunk.get(i).copied().unwrap_or(0.0);
                writer.write_sample(float_to_i16(l))?;
                writer.write_sample(float_to_i16(r))?;
            }
        }
        Ok(())
    })();

    if let Err(err) = wav_res {
        tracing::warn!(error = %err, "Stereo meeting WAV write failed; continuing with in-memory transcription audio");
        if let Ok(mut wg) = shared.wav_writer.lock() {
            *wg = None;
        }
        if let Ok(mut wp) = shared.save_wav_path.lock() {
            *wp = None;
        }
        if let Ok(mut derr) = shared.device_error.lock() {
            if derr.is_none() {
                *derr = Some(format!("Stereo WAV recording stopped ({err})"));
            }
        }
    }

    Ok(())
}

impl LoopbackSharedState {
    fn compute_health(&self) -> MeetingAudioHealth {
        let sys_err = self.system_capture_error.lock().ok().and_then(|g| g.clone());
        let mic_err = self.mic_capture_error.lock().ok().and_then(|g| g.clone());
        let dev_err = self.device_error.lock().ok().and_then(|g| g.clone());
        let tracked = self
            .health_state
            .lock()
            .map(|h| h.clone())
            .unwrap_or(MeetingAudioHealth::Healthy);
        let mic_tracked_failed = matches!(
            tracked,
            MeetingAudioHealth::MicNotResponding(_)
                | MeetingAudioHealth::MicSilent(_)
                | MeetingAudioHealth::BothTracksFailed(_)
        );
        if let Some(msg) = sys_err {
            if mic_err.is_some() || mic_tracked_failed {
                return MeetingAudioHealth::BothTracksFailed(msg);
            }
            return MeetingAudioHealth::SystemCaptureFailed(msg);
        }
        if let Some(msg) = mic_err {
            return MeetingAudioHealth::MicNotResponding(Some(msg));
        }
        if let Some(msg) = dev_err {
            return MeetingAudioHealth::DeviceLost(msg);
        }
        tracked
    }

    fn tick_health_tracker(
        &self,
        tracker: &mut MeetingAudioHealthTracker,
        dt: f64,
        is_paused: bool,
        is_mic_muted: bool,
    ) {
        let levels = self.levels.lock().map(|g| *g).unwrap_or_default();
        let mic_name = self.mic_device_name.lock().ok().and_then(|g| g.clone());
        let mic_err = self.mic_capture_error.lock().ok().and_then(|g| g.clone());
        let sys_err = self.system_capture_error.lock().ok().and_then(|g| g.clone());
        let dev_err = self.device_error.lock().ok().and_then(|g| g.clone());
        let health = tracker.tick(
            dt,
            HealthTickInput {
                is_paused,
                is_mic_muted,
                capture_system: self.capture_system,
                system_active: self.system_active.load(Ordering::Relaxed),
                mic_buffer_count: self.mic_buffer_count.load(Ordering::Relaxed),
                mic_has_non_zero: self.mic_has_non_zero.load(Ordering::Relaxed),
                system_has_non_zero: self.system_has_non_zero.load(Ordering::Relaxed),
                mic_level: levels.me,
                system_level: levels.them,
                mic_device_name: mic_name.as_deref(),
                mic_error: mic_err.as_deref(),
                system_error: sys_err.as_deref(),
                device_error: dev_err.as_deref(),
            },
        );
        if let Ok(mut guard) = self.health_state.lock() {
            *guard = health;
        }
    }
}

/// Active dual-track WASAPI meeting capture session (microphone + optional system loopback).
pub struct MeetingLoopbackSession {
    stop_flag: Arc<AtomicBool>,
    paused: Arc<AtomicBool>,
    mic_muted: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
    shared: Arc<LoopbackSharedState>,
    save_stereo_wav_path: Option<PathBuf>,
    mic_worker: Option<JoinHandle<()>>,
    system_worker: Option<JoinHandle<()>>,
    meter_worker: Option<JoinHandle<()>>,
    compaction_worker: Option<JoinHandle<()>>,
}

struct StartupShutdownGuard {
    stop_flag: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
    armed: bool,
}

impl StartupShutdownGuard {
    fn new(stop_flag: &Arc<AtomicBool>, running: &Arc<AtomicBool>) -> Self {
        Self {
            stop_flag: Arc::clone(stop_flag),
            running: Arc::clone(running),
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StartupShutdownGuard {
    fn drop(&mut self) {
        if self.armed {
            self.stop_flag.store(true, Ordering::SeqCst);
            self.running.store(false, Ordering::SeqCst);
        }
    }
}

const WORKER_RETIRE_BOUND: Duration = Duration::from_millis(250);
const SYSTEM_LOOPBACK_TIMEOUT_ERROR: &str = "Timed out starting system audio loopback";

enum InitWait<T> {
    Ready(Result<T>),
    Cancelled,
    TimedOut,
}

fn is_cancelled(cancel_flag: Option<&AtomicBool>) -> bool {
    cancel_flag.is_some_and(|f| f.load(Ordering::SeqCst))
}

fn is_start_cancelled(stop_flag: &AtomicBool, cancel_flag: Option<&AtomicBool>) -> bool {
    stop_flag.load(Ordering::SeqCst) || is_cancelled(cancel_flag)
}

fn retire_worker_bounded(handle: JoinHandle<()>, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        if handle.is_finished() {
            let _ = handle.join();
            return true;
        }
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        thread::sleep((deadline - now).min(Duration::from_millis(10)));
    }
}

fn wait_for_init<T>(
    rx: &std::sync::mpsc::Receiver<Result<T>>,
    timeout: Duration,
    cancel_flag: Option<&AtomicBool>,
) -> InitWait<T> {
    let deadline = Instant::now() + timeout;
    loop {
        if is_cancelled(cancel_flag) {
            return InitWait::Cancelled;
        }
        let now = Instant::now();
        if now >= deadline {
            return InitWait::TimedOut;
        }
        let step = (deadline - now).min(Duration::from_millis(25));
        match rx.recv_timeout(step) {
            Ok(res) => return InitWait::Ready(res),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                if is_cancelled(cancel_flag) {
                    return InitWait::Cancelled;
                }
                return InitWait::Ready(Err(anyhow!("Capture initialization thread exited")));
            }
        }
    }
}

impl MeetingLoopbackSession {
    /// Starts capturing microphone audio and (when `config.capture_system_audio` is true)
    /// Windows default render loopback audio simultaneously.
    pub fn start(
        config: LoopbackConfig,
        on_levels: Option<Arc<dyn Fn(MeetingLevels) + Send + Sync>>,
    ) -> Result<Self> {
        Self::start_with_cancel(config, on_levels, None)?
            .ok_or_else(|| anyhow!("Meeting capture cancelled during startup"))
    }

    /// Starts dual-track capture unless `cancel_flag` is signalled before or during device setup.
    /// Returns `Ok(None)` when cancelled cleanly without opening/keeping active streams.
    pub fn start_with_cancel(
        config: LoopbackConfig,
        on_levels: Option<Arc<dyn Fn(MeetingLevels) + Send + Sync>>,
        cancel_flag: Option<Arc<AtomicBool>>,
    ) -> Result<Option<Self>> {
        if is_cancelled(cancel_flag.as_deref()) {
            return Ok(None);
        }
        let stop_flag = Arc::new(AtomicBool::new(false));
        let paused = Arc::new(AtomicBool::new(false));
        let mic_muted = Arc::new(AtomicBool::new(false));
        let running = Arc::new(AtomicBool::new(true));
        let mut startup_guard = StartupShutdownGuard::new(&stop_flag, &running);

        let shared = Arc::new(LoopbackSharedState {
            mic_samples: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 8)),
            system_samples: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 8)),
            mixed_i16: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 30)),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(config.save_stereo_wav_path.clone()),
            system_active: AtomicBool::new(false),
            mic_buffer_count: AtomicU64::new(0),
            mic_has_non_zero: AtomicBool::new(false),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(0),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(None),
            device_error: Mutex::new(None),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: config.capture_system_audio,
            started_at: Instant::now(),
        });

        // 1. Spawn microphone capture thread.
        let (mic_tx, mic_rx) = std::sync::mpsc::channel::<Result<String>>();
        let mic_worker = {
            let stop_bg = Arc::clone(&stop_flag);
            let cancel_bg = cancel_flag.clone();
            let paused_bg = Arc::clone(&paused);
            let mic_muted_bg = Arc::clone(&mic_muted);
            let shared_bg = Arc::clone(&shared);
            let preferred_uid = config.mic_device_uid.clone();
            thread::Builder::new()
                .name("resonant-meeting-mic".to_string())
                .spawn(move || {
                    let _com = ComGuard::init_mta();
                    if let Err(err) = run_meeting_mic_loop(
                        preferred_uid.as_deref(),
                        &stop_bg,
                        cancel_bg.as_deref(),
                        &paused_bg,
                        &mic_muted_bg,
                        &shared_bg,
                        mic_tx,
                    ) {
                        warn!(error = %err, "Meeting mic capture ended with error");
                        if let Ok(mut e) = shared_bg.mic_capture_error.lock() {
                            if e.is_none() {
                                *e = Some(err.to_string());
                            }
                        }
                    }
                })
                .context("Failed to spawn meeting mic thread")?
        };

        let mic_init = match wait_for_init(&mic_rx, Duration::from_secs(5), cancel_flag.as_deref()) {
            InitWait::Ready(res) => res,
            InitWait::Cancelled => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                return Ok(None);
            }
            InitWait::TimedOut => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                if is_cancelled(cancel_flag.as_deref()) {
                    return Ok(None);
                }
                return Err(anyhow!("Timed out starting meeting microphone capture"));
            }
        };
        match mic_init {
            Ok(name) => {
                if let Ok(mut n) = shared.mic_device_name.lock() {
                    *n = Some(name);
                }
            }
            Err(err) => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                if is_cancelled(cancel_flag.as_deref()) {
                    return Ok(None);
                }
                return Err(err);
            }
        }
        if is_cancelled(cancel_flag.as_deref()) {
            stop_flag.store(true, Ordering::SeqCst);
            let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
            return Ok(None);
        }

        // 2. Spawn WASAPI loopback thread for default render endpoint (if Call Mode).
        let system_worker = if config.capture_system_audio {
            let (sys_tx, sys_rx) = std::sync::mpsc::channel::<Result<String>>();
            let stop_bg = Arc::clone(&stop_flag);
            let sys_abort_flag = Arc::new(AtomicBool::new(false));
            let sys_abort_bg = Arc::clone(&sys_abort_flag);
            let cancel_bg = cancel_flag.clone();
            let paused_bg = Arc::clone(&paused);
            let shared_bg = Arc::clone(&shared);
            let handle = match thread::Builder::new()
                .name("resonant-meeting-loopback".to_string())
                .spawn(move || {
                    let _com = ComGuard::init_mta();
                    if let Err(err) = run_wasapi_loopback_loop(
                        &stop_bg,
                        &sys_abort_bg,
                        cancel_bg.as_deref(),
                        &paused_bg,
                        &shared_bg,
                        sys_tx,
                    ) {
                        warn!(error = %err, "Meeting WASAPI loopback ended with error");
                        if let Ok(mut e) = shared_bg.system_capture_error.lock() {
                            if e.is_none() {
                                *e = Some(err.to_string());
                            }
                        }
                    }
                })
                .context("Failed to spawn meeting loopback thread")
            {
                Ok(h) => h,
                Err(err) => {
                    stop_flag.store(true, Ordering::SeqCst);
                    let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                    return Err(err);
                }
            };

            match wait_for_init(&sys_rx, Duration::from_secs(5), cancel_flag.as_deref()) {
                InitWait::Ready(Ok(name)) => {
                    shared.system_active.store(true, Ordering::SeqCst);
                    if let Ok(mut n) = shared.system_device_name.lock() {
                        *n = Some(name);
                    }
                    Some(handle)
                }
                InitWait::Cancelled => {
                    stop_flag.store(true, Ordering::SeqCst);
                    sys_abort_flag.store(true, Ordering::SeqCst);
                    let _ = retire_worker_bounded(handle, WORKER_RETIRE_BOUND);
                    let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                    return Ok(None);
                }
                InitWait::Ready(Err(err)) => {
                    if is_cancelled(cancel_flag.as_deref()) {
                        stop_flag.store(true, Ordering::SeqCst);
                        sys_abort_flag.store(true, Ordering::SeqCst);
                        let _ = retire_worker_bounded(handle, WORKER_RETIRE_BOUND);
                        let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                        return Ok(None);
                    }
                    // Record confirmed loopback capture failure while continuing mic capture
                    // so the indicator shows "Recording you, not others".
                    warn!(error = %err, "System loopback unavailable; continuing with mic only");
                    if let Ok(mut e) = shared.system_capture_error.lock() {
                        if e.is_none() {
                            *e = Some(err.to_string());
                        }
                    }
                    let _ = retire_worker_bounded(handle, WORKER_RETIRE_BOUND);
                    None
                }
                InitWait::TimedOut => {
                    sys_abort_flag.store(true, Ordering::SeqCst);
                    if is_cancelled(cancel_flag.as_deref()) {
                        stop_flag.store(true, Ordering::SeqCst);
                        let _ = retire_worker_bounded(handle, WORKER_RETIRE_BOUND);
                        let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
                        return Ok(None);
                    }
                    warn!("Timed out starting WASAPI loopback; continuing with mic only");
                    if let Ok(mut e) = shared.system_capture_error.lock() {
                        if e.is_none() {
                            *e = Some(SYSTEM_LOOPBACK_TIMEOUT_ERROR.to_string());
                        }
                    }
                    let _ = retire_worker_bounded(handle, WORKER_RETIRE_BOUND);
                    None
                }
            }
        } else {
            None
        };

        // 3. Optional 15Hz level emitter thread.
        let meter_worker = on_levels.map(|cb| {
            let stop_bg = Arc::clone(&stop_flag);
            let paused_bg = Arc::clone(&paused);
            let shared_bg = Arc::clone(&shared);
            let interval = Duration::from_millis(1000 / config.level_push_hz.clamp(1, 60) as u64);
            thread::Builder::new()
                .name("resonant-meeting-meters".to_string())
                .spawn(move || {
                    while !stop_bg.load(Ordering::SeqCst) {
                        let levels = if paused_bg.load(Ordering::SeqCst) {
                            MeetingLevels::default()
                        } else {
                            shared_bg.levels.lock().map(|g| *g).unwrap_or_default()
                        };
                        cb(levels);
                        thread::sleep(interval);
                    }
                    cb(MeetingLevels::default());
                })
                .ok()
        }).flatten();

        let compaction_worker = {
            let stop_bg = Arc::clone(&stop_flag);
            let paused_bg = Arc::clone(&paused);
            let mic_muted_bg = Arc::clone(&mic_muted);
            let shared_bg = Arc::clone(&shared);
            thread::Builder::new()
                .name("resonant-meeting-compact".to_string())
                .spawn(move || {
                    let mut ticks = 0u32;
                    let mut health_tracker = MeetingAudioHealthTracker::new();
                    let mut last_health_tick = Instant::now();
                    while !stop_bg.load(Ordering::SeqCst) {
                        thread::sleep(Duration::from_millis(100));
                        ticks = ticks.wrapping_add(1);
                        if ticks % 10 == 0 {
                            let _ = flush_shared_audio(&shared_bg, false);
                            let dt = last_health_tick.elapsed().as_secs_f64();
                            last_health_tick = Instant::now();
                            shared_bg.tick_health_tracker(
                                &mut health_tracker,
                                dt,
                                paused_bg.load(Ordering::SeqCst),
                                mic_muted_bg.load(Ordering::SeqCst),
                            );
                        }
                    }
                })
                .ok()
        };

        if is_cancelled(cancel_flag.as_deref()) {
            stop_flag.store(true, Ordering::SeqCst);
            let _ = retire_worker_bounded(mic_worker, WORKER_RETIRE_BOUND);
            if let Some(h) = system_worker {
                let _ = retire_worker_bounded(h, WORKER_RETIRE_BOUND);
            }
            if let Some(h) = compaction_worker {
                let _ = retire_worker_bounded(h, WORKER_RETIRE_BOUND);
            }
            if let Some(h) = meter_worker {
                let _ = retire_worker_bounded(h, WORKER_RETIRE_BOUND);
            }
            return Ok(None);
        }

        startup_guard.disarm();

        Ok(Some(Self {
            stop_flag,
            paused,
            mic_muted,
            running,
            shared,
            save_stereo_wav_path: config.save_stereo_wav_path,
            mic_worker: Some(mic_worker),
            system_worker,
            meter_worker,
            compaction_worker,
        }))
    }

    pub fn set_paused(&self, is_paused: bool) {
        self.paused.store(is_paused, Ordering::SeqCst);
    }

    pub fn is_paused(&self) -> bool {
        self.paused.load(Ordering::SeqCst)
    }

    /// Mutes/unmutes only the meeting microphone channel (for concurrent dictation) while keeping
    /// zero-filled sample alignment and system loopback capture active.
    pub fn set_mic_muted(&self, muted: bool) {
        self.mic_muted.store(muted, Ordering::SeqCst);
        if muted {
            if let Ok(mut lv) = self.shared.levels.lock() {
                lv.me = 0.0;
            }
        }
    }

    /// Seconds elapsed since either microphone or system playback last carried audible audio.
    pub fn seconds_since_last_audible(&self) -> f64 {
        let mic_secs = self.seconds_since_mic_audible();
        let sys_secs = self.seconds_since_system_audible();
        if self.shared.capture_system {
            mic_secs.min(sys_secs)
        } else {
            mic_secs
        }
    }

    fn elapsed_since_marker(&self, marker: &AtomicU64) -> f64 {
        let now_ms = self.shared.started_at.elapsed().as_millis() as u64;
        let recorded = marker.load(Ordering::Relaxed);
        if recorded == 0 {
            return (now_ms as f64) / 1000.0;
        }
        let recorded_ms = recorded.saturating_sub(1);
        (now_ms.saturating_sub(recorded_ms) as f64) / 1000.0
    }

    /// Seconds elapsed since the local microphone last carried audible speech/audio.
    pub fn seconds_since_mic_audible(&self) -> f64 {
        self.elapsed_since_marker(&self.shared.last_mic_audible_ms)
    }

    /// Seconds elapsed since system loopback last carried audible call audio (or mic if Room Mode).
    pub fn seconds_since_system_audible(&self) -> f64 {
        if !self.shared.capture_system {
            return self.seconds_since_mic_audible();
        }
        self.elapsed_since_marker(&self.shared.last_system_audible_ms)
    }

    pub fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    pub fn current_levels(&self) -> MeetingLevels {
        if self.is_paused() {
            return MeetingLevels::default();
        }
        self.shared.levels.lock().map(|g| *g).unwrap_or_default()
    }

    pub fn health(&self) -> MeetingAudioHealth {
        self.shared.compute_health()
    }

    /// Returns a cloned snapshot of `(mic_16k, system_16k)` captured so far for live
    /// incremental transcription / captions.
    pub fn snapshot_tracks(&self) -> (Vec<f32>, Vec<f32>) {
        let mic = self
            .shared
            .mic_samples
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sys = self
            .shared
            .system_samples
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        (mic, sys)
    }

    /// Stops all capture threads, finalizes optional stereo WAV, and returns `MeetingAudioCapture`.
    pub fn stop(mut self) -> Result<MeetingAudioCapture> {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(h) = self.mic_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.system_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.compaction_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.meter_worker.take() {
            let _ = h.join();
        }
        self.running.store(false, Ordering::SeqCst);

        let health = self.shared.compute_health();
        flush_shared_audio(&self.shared, true)?;

        let wav_path = if let Some(writer) = self
            .shared
            .wav_writer
            .lock()
            .ok()
            .and_then(|mut g| g.take())
        {
            match writer.finalize() {
                Ok(()) => self.save_stereo_wav_path.take(),
                Err(err) => {
                    tracing::warn!(error = %err, "Failed finalizing stereo meeting WAV; preserving transcript audio");
                    None
                }
            }
        } else {
            None
        };

        let mixed_i16 = self
            .shared
            .mixed_i16
            .lock()
            .map(|mut g| std::mem::take(&mut *g))
            .unwrap_or_default();
        let inv = 1.0f32 / i16::MAX as f32;
        let mixed_16k: Vec<f32> = mixed_i16.into_iter().map(|s| s as f32 * inv).collect();
        let duration_secs = mixed_16k.len() as f64 / TARGET_SAMPLE_RATE as f64;

        let mic_device_name = self.shared.mic_device_name.lock().ok().and_then(|g| g.clone());
        let system_device_name = self
            .shared
            .system_device_name
            .lock()
            .ok()
            .and_then(|g| g.clone());

        Ok(MeetingAudioCapture {
            mic_16k: Vec::new(),
            system_16k: Vec::new(),
            mixed_16k,
            duration_secs,
            wav_path,
            mic_device_name,
            system_device_name,
            health,
        })
    }
}

impl Drop for MeetingLoopbackSession {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(h) = self.mic_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.system_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.compaction_worker.take() {
            let _ = h.join();
        }
        if let Some(h) = self.meter_worker.take() {
            let _ = h.join();
        }
    }
}

fn run_meeting_mic_loop(
    preferred_uid: Option<&str>,
    stop_flag: &AtomicBool,
    cancel_flag: Option<&AtomicBool>,
    paused: &AtomicBool,
    mic_muted: &AtomicBool,
    shared: &LoopbackSharedState,
    ready_tx: std::sync::mpsc::Sender<Result<String>>,
) -> Result<()> {
    if is_start_cancelled(stop_flag, cancel_flag) {
        return Ok(());
    }
    let enumerator = match DeviceEnumerator::new() {
        Ok(e) => e,
        Err(err) => {
            let e = anyhow!("WASAPI enumerator failed: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let (device, _id, name) = match open_capture_device(&enumerator, preferred_uid) {
        Ok(v) => v,
        Err(err) => {
            let _ = ready_tx.send(Err(anyhow!("{err}")));
            return Err(err);
        }
    };

    let mut client = match device.get_iaudioclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to activate meeting mic client: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let mix_format = match client.get_mixformat() {
        Ok(f) => f,
        Err(err) => {
            let e = anyhow!("Failed to query meeting mic format: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let (default_period, _) = client.get_device_period().unwrap_or((100_000, 30_000));
    let buffer_hns = default_period.max(200_000);

    if let Err(err) = client.initialize_client(
        &mix_format,
        Direction::Capture,
        StreamMode::PollingShared {
            autoconvert: false,
            buffer_duration_hns: buffer_hns,
        },
        None,
    ) {
        let e = anyhow!("Failed to initialize meeting mic stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    let capture = match client.get_audiocaptureclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to acquire meeting mic capture client: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    if is_start_cancelled(stop_flag, cancel_flag) {
        return Ok(());
    }
    if let Err(err) = client.start_stream() {
        let e = anyhow!("Failed to start meeting mic stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    debug!(device = %name, format = %mix_format, "Meeting microphone stream started");
    if ready_tx.send(Ok(name)).is_err() || is_start_cancelled(stop_flag, cancel_flag) {
        let _ = client.stop_stream();
        return Ok(());
    }

    let src_rate = mix_format.get_samplespersec();
    let channels = mix_format.get_nchannels().max(1) as usize;
    let bits = mix_format.get_bitspersample();
    let valid_bits = mix_format.get_validbitspersample();
    let sample_type = wave_format_sample_type(&mix_format);

    let mut resampler = StreamingResampler::new(src_rate, TARGET_SAMPLE_RATE);
    let mut raw = VecDeque::with_capacity(32_768);
    let mut resampled = Vec::with_capacity(4096);

    while !stop_flag.load(Ordering::SeqCst) {
        thread::sleep(Duration::from_millis(10));
        let is_paused = paused.load(Ordering::SeqCst);

        loop {
            let frames = match capture.get_next_packet_size() {
                Ok(Some(n)) => n,
                Ok(None) => 0,
                Err(err) => {
                    let _ = client.stop_stream();
                    return Err(anyhow!("Meeting mic disconnected: {err}"));
                }
            };
            if frames == 0 {
                break;
            }
            raw.clear();
            capture
                .read_from_device_to_deque(&mut raw)
                .map_err(|e| anyhow!("Meeting mic read failed: {e}"))?;
            if is_paused {
                continue;
            }
            let mono = decode_wasapi_bytes_to_mono_f32(
                raw.make_contiguous(),
                channels,
                bits,
                valid_bits,
                sample_type,
            );
            resampled.clear();
            resampler.process_into(&mono, &mut resampled);
            if !resampled.is_empty() {
                if mic_muted.load(Ordering::Relaxed) {
                    if let Ok(mut lv) = shared.levels.lock() {
                        lv.me = 0.0;
                    }
                    if let Ok(mut buf) = shared.mic_samples.lock() {
                        let new_len = buf.len() + resampled.len();
                        buf.resize(new_len, 0.0);
                    }
                } else {
                    shared.mic_buffer_count.fetch_add(1, Ordering::Relaxed);
                    if resampled.iter().any(|s| s.abs() >= NON_ZERO_AUDIO_FLOOR) {
                        shared.mic_has_non_zero.store(true, Ordering::Relaxed);
                    }
                    let (_rms, db) = compute_rms_and_db(&resampled);
                    let norm = normalized_audio_power(db);
                    if norm >= 0.03 {
                        let offset_ms = (shared.started_at.elapsed().as_millis() as u64)
                            .saturating_add(1);
                        shared
                            .last_mic_audible_ms
                            .store(offset_ms, Ordering::Relaxed);
                    }
                    if let Ok(mut lv) = shared.levels.lock() {
                        lv.me = perceptual_mic_level(norm);
                    }
                    if let Ok(mut buf) = shared.mic_samples.lock() {
                        buf.extend_from_slice(&resampled);
                    }
                }
            }
        }
    }

    let _ = client.stop_stream();
    Ok(())
}

/// Captures Windows system playback audio via WASAPI loopback on the default render endpoint.
///
/// Uses `PollingShared` mode and pads silence frames during completely quiet intervals (when
/// Windows WASAPI loopback emits zero packets) so the system track stays time-aligned with
/// the microphone track.
fn run_wasapi_loopback_loop(
    stop_flag: &AtomicBool,
    sys_abort_flag: &AtomicBool,
    cancel_flag: Option<&AtomicBool>,
    paused: &AtomicBool,
    shared: &LoopbackSharedState,
    ready_tx: std::sync::mpsc::Sender<Result<String>>,
) -> Result<()> {
    if is_start_cancelled(stop_flag, cancel_flag) || sys_abort_flag.load(Ordering::SeqCst) {
        return Ok(());
    }
    let enumerator = match DeviceEnumerator::new() {
        Ok(e) => e,
        Err(err) => {
            let e = anyhow!("WASAPI enumerator failed for loopback: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let render_device = match enumerator.get_default_device(Direction::Render) {
        Ok(d) => d,
        Err(err) => {
            let e = anyhow!("No default render device for WASAPI loopback: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };
    let name = render_device
        .get_friendlyname()
        .unwrap_or_else(|_| "System Audio".to_string());

    let mut client = match render_device.get_iaudioclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to activate render client for loopback: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let mix_format = match client.get_mixformat() {
        Ok(f) => f,
        Err(err) => {
            let e = anyhow!("Failed to query render mix format for loopback: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let (default_period, _) = client.get_device_period().unwrap_or((100_000, 30_000));
    let buffer_hns = default_period.max(200_000);

    // Passing `Direction::Capture` to an `AudioClient` created from a `Direction::Render`
    // device instructs `wasapi 0.28` to set `AUDCLNT_STREAMFLAGS_LOOPBACK`!
    if let Err(err) = client.initialize_client(
        &mix_format,
        Direction::Capture,
        StreamMode::PollingShared {
            autoconvert: false,
            buffer_duration_hns: buffer_hns,
        },
        None,
    ) {
        let e = anyhow!("Failed to initialize WASAPI loopback stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    let capture = match client.get_audiocaptureclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to acquire loopback capture client: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    if is_start_cancelled(stop_flag, cancel_flag) || sys_abort_flag.load(Ordering::SeqCst) {
        return Ok(());
    }
    if let Err(err) = client.start_stream() {
        let e = anyhow!("Failed to start WASAPI loopback stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    debug!(device = %name, format = %mix_format, "WASAPI system loopback stream started");
    if ready_tx.send(Ok(name)).is_err()
        || is_start_cancelled(stop_flag, cancel_flag)
        || sys_abort_flag.load(Ordering::SeqCst)
    {
        let _ = client.stop_stream();
        return Ok(());
    }

    let src_rate = mix_format.get_samplespersec();
    let channels = mix_format.get_nchannels().max(1) as usize;
    let bits = mix_format.get_bitspersample();
    let valid_bits = mix_format.get_validbitspersample();
    let sample_type = wave_format_sample_type(&mix_format);

    let mut resampler = StreamingResampler::new(src_rate, TARGET_SAMPLE_RATE);
    let mut raw = VecDeque::with_capacity(32_768);
    let mut resampled = Vec::with_capacity(4096);
    let mut last_tick = Instant::now();

    while !stop_flag.load(Ordering::SeqCst) && !sys_abort_flag.load(Ordering::SeqCst) {
        thread::sleep(Duration::from_millis(10));
        let dt = last_tick.elapsed();
        last_tick = Instant::now();
        let is_paused = paused.load(Ordering::SeqCst);

        let mut received_any = false;
        loop {
            let frames = match capture.get_next_packet_size() {
                Ok(Some(n)) => n,
                Ok(None) => 0,
                Err(err) => {
                    let _ = client.stop_stream();
                    return Err(anyhow!("WASAPI loopback stream interrupted: {err}"));
                }
            };
            if frames == 0 {
                break;
            }
            raw.clear();
            capture
                .read_from_device_to_deque(&mut raw)
                .map_err(|e| anyhow!("WASAPI loopback read failed: {e}"))?;
            if is_paused {
                continue;
            }
            received_any = true;
            let mono = decode_wasapi_bytes_to_mono_f32(
                raw.make_contiguous(),
                channels,
                bits,
                valid_bits,
                sample_type,
            );
            resampled.clear();
            resampler.process_into(&mono, &mut resampled);
            if !resampled.is_empty() {
                if resampled.iter().any(|s| s.abs() >= NON_ZERO_AUDIO_FLOOR) {
                    shared.system_has_non_zero.store(true, Ordering::Relaxed);
                }
                let (_rms, db) = compute_rms_and_db(&resampled);
                let norm = normalized_audio_power(db);
                if norm >= 0.02 {
                    let offset_ms = (shared.started_at.elapsed().as_millis() as u64)
                        .saturating_add(1);
                    shared
                        .last_system_audible_ms
                        .store(offset_ms, Ordering::Relaxed);
                }
                if let Ok(mut lv) = shared.levels.lock() {
                    lv.them = perceptual_mic_level(norm);
                }
                if let Ok(mut buf) = shared.system_samples.lock() {
                    buf.extend_from_slice(&resampled);
                }
            }
        }

        // WASAPI loopback pauses packet delivery when no app is rendering sound.
        // Emit synchronized silence samples so `system_16k` stays aligned with `mic_16k`.
        if !received_any && !is_paused {
            let silent_samples = ((dt.as_secs_f64() * TARGET_SAMPLE_RATE as f64).round() as usize)
                .min(TARGET_SAMPLE_RATE as usize / 2);
            if silent_samples > 0 {
                if let Ok(mut buf) = shared.system_samples.lock() {
                    let new_len = buf.len() + silent_samples;
                    buf.resize(new_len, 0.0);
                }
            }
            if let Ok(mut lv) = shared.levels.lock() {
                lv.them *= 0.65;
                if lv.them < 0.005 {
                    lv.them = 0.0;
                }
            }
        }
    }

    let _ = client.stop_stream();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mix_tracks_balances_and_soft_clips() {
        let mic = vec![0.5, 0.8, -0.8];
        let sys = vec![0.2, 0.8, -0.8, 0.3];
        let mixed = mix_tracks(&mic, &sys);
        assert_eq!(mixed.len(), 4);
        assert!((mixed[0] - 0.7).abs() < 1e-5);
        assert!(mixed[1] > 0.9 && mixed[1] <= 1.0);
        assert!(mixed[2] < -0.9 && mixed[2] >= -1.0);
        assert!((mixed[3] - 0.3).abs() < 1e-5);
    }

    #[test]
    fn stereo_wav_writes_two_channels() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("meeting_stereo.wav");
        let mic = vec![0.25f32; 800];
        let sys = vec![-0.25f32; 800];
        write_stereo_wav(&path, &mic, &sys, TARGET_SAMPLE_RATE).unwrap();

        let mut reader = hound::WavReader::open(&path).unwrap();
        let spec = reader.spec();
        assert_eq!(spec.channels, 2);
        assert_eq!(spec.sample_rate, TARGET_SAMPLE_RATE);
        let samples: Vec<i16> = reader.samples::<i16>().map(|s| s.unwrap()).collect();
        assert_eq!(samples.len(), 1600);
        assert!(samples[0] > 7000 && samples[1] < -7000);
    }

    #[test]
    fn flush_preserves_mixed_audio_when_wav_write_fails() {
        let dir = tempfile::tempdir().unwrap();
        // Point WAV path at an existing directory so File/WavWriter::create fails deterministically.
        let bad_wav_path = dir.path().to_path_buf();
        let shared = LoopbackSharedState {
            mic_samples: Mutex::new(vec![0.5; 400]),
            system_samples: Mutex::new(vec![0.25; 400]),
            mixed_i16: Mutex::new(Vec::new()),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(Some(bad_wav_path)),
            system_active: AtomicBool::new(true),
            mic_buffer_count: AtomicU64::new(0),
            mic_has_non_zero: AtomicBool::new(false),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(0),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(None),
            device_error: Mutex::new(None),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: true,
            started_at: Instant::now(),
        };

        assert!(flush_shared_audio(&shared, false).is_ok());
        assert_eq!(shared.mixed_i16.lock().unwrap().len(), 400);
        assert!(shared.save_wav_path.lock().unwrap().is_none());
        assert!(shared.device_error.lock().unwrap().is_some());
    }

    #[test]
    fn flush_bounds_mic_skew_when_system_stalled() {
        let excess = 3200;
        let shared = LoopbackSharedState {
            mic_samples: Mutex::new(vec![0.25; MAX_TRACK_SKEW_SAMPLES + excess]),
            system_samples: Mutex::new(Vec::new()),
            mixed_i16: Mutex::new(Vec::new()),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(None),
            system_active: AtomicBool::new(true),
            mic_buffer_count: AtomicU64::new(0),
            mic_has_non_zero: AtomicBool::new(false),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(0),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(None),
            device_error: Mutex::new(None),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: true,
            started_at: Instant::now(),
        };

        assert!(flush_shared_audio(&shared, false).is_ok());
        assert_eq!(shared.mic_samples.lock().unwrap().len(), MAX_TRACK_SKEW_SAMPLES);
        assert_eq!(shared.mixed_i16.lock().unwrap().len(), excess);
    }

    #[test]
    fn flush_bounds_skew_when_slow_track_drips_samples() {
        let excess = 4000;
        let shared = LoopbackSharedState {
            mic_samples: Mutex::new(vec![0.25; MAX_TRACK_SKEW_SAMPLES + excess]),
            system_samples: Mutex::new(vec![0.1; 10]),
            mixed_i16: Mutex::new(Vec::new()),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(None),
            system_active: AtomicBool::new(true),
            mic_buffer_count: AtomicU64::new(0),
            mic_has_non_zero: AtomicBool::new(false),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(0),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(None),
            device_error: Mutex::new(None),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: true,
            started_at: Instant::now(),
        };

        assert!(flush_shared_audio(&shared, false).is_ok());
        assert_eq!(shared.mic_samples.lock().unwrap().len(), MAX_TRACK_SKEW_SAMPLES);
        assert_eq!(shared.system_samples.lock().unwrap().len(), 0);
        assert_eq!(shared.mixed_i16.lock().unwrap().len(), excess);
    }

    #[test]
    fn audio_health_tracker_enforces_startup_grace_and_sustained_speech_gate() {
        let mut tracker = MeetingAudioHealthTracker::new();
        let base = HealthTickInput {
            is_paused: false,
            is_mic_muted: false,
            capture_system: true,
            system_active: true,
            mic_buffer_count: 10,
            mic_has_non_zero: true,
            system_has_non_zero: false,
            mic_level: 0.08,
            system_level: 0.0,
            mic_device_name: Some("Shure MV7 (USB Audio)"),
            mic_error: None,
            system_error: None,
            device_error: None,
        };

        // Startup grace (< 8s) with active mic does not trip system silence.
        for i in 1..=7 {
            let mut input = base;
            input.mic_buffer_count = 10 + i;
            assert_eq!(tracker.tick(1.0, input), MeetingAudioHealth::Healthy);
        }

        // Ambient mic noise (< 0.04) never accumulates toward the 30s system warning.
        for i in 1..=40 {
            let mut input = base;
            input.mic_buffer_count = 20 + i;
            input.mic_level = 0.02;
            assert_eq!(tracker.tick(1.0, input), MeetingAudioHealth::Healthy);
        }

        // Sustained active speech >= 0.04 accumulates across brief pauses until 30s.
        for i in 1..=29 {
            let mut input = base;
            input.mic_buffer_count = 70 + i;
            assert_eq!(tracker.tick(1.0, input), MeetingAudioHealth::Healthy);
        }
        let mut trip_input = base;
        trip_input.mic_buffer_count = 120;
        assert_eq!(
            tracker.tick(1.0, trip_input),
            MeetingAudioHealth::SystemNoAudioDetected
        );

        // Any system audio clears the silence warning cleanly.
        let mut recovered = base;
        recovered.mic_buffer_count = 121;
        recovered.system_has_non_zero = true;
        assert_eq!(tracker.tick(1.0, recovered), MeetingAudioHealth::Healthy);
    }

    #[test]
    fn audio_health_tracker_distinguishes_stalled_mic_digital_silence_and_capture_failure() {
        // Stalled mic (0 buffers past 3s grace)
        let mut stalled_tracker = MeetingAudioHealthTracker::new();
        let stalled_in = HealthTickInput {
            is_paused: false,
            is_mic_muted: false,
            capture_system: false,
            system_active: false,
            mic_buffer_count: 0,
            mic_has_non_zero: false,
            system_has_non_zero: false,
            mic_level: 0.0,
            system_level: 0.0,
            mic_device_name: Some("MacBook Pro Microphone"),
            mic_error: None,
            system_error: None,
            device_error: None,
        };
        assert_eq!(stalled_tracker.tick(2.0, stalled_in), MeetingAudioHealth::Healthy);
        assert_eq!(
            stalled_tracker.tick(1.5, stalled_in),
            MeetingAudioHealth::MicNotResponding(Some("MacBook Pro Microphone".into()))
        );

        // Digital silence (buffers advance, all zeros >= 5s)
        let mut silent_tracker = MeetingAudioHealthTracker::new();
        for i in 1..=4 {
            let mut input = stalled_in;
            input.mic_buffer_count = i;
            assert_eq!(silent_tracker.tick(1.0, input), MeetingAudioHealth::Healthy);
        }
        let mut trip_silent = stalled_in;
        trip_silent.mic_buffer_count = 5;
        let health = silent_tracker.tick(1.0, trip_silent);
        assert_eq!(
            health,
            MeetingAudioHealth::MicSilent(Some("MacBook Pro Microphone".into()))
        );
        assert_eq!(
            health.indicator_warning(true),
            Some((
                "Still recording. No sound from MacBook Pro".to_string(),
                "microphone"
            ))
        );

        // System capture failed vs no audio detected copy
        let cap_fail = MeetingAudioHealth::SystemCaptureFailed("no render endpoint".into());
        assert_eq!(
            cap_fail.indicator_warning(true),
            Some(("Recording you, not others".to_string(), "meetingSystemAudio"))
        );
        assert_eq!(
            MeetingAudioHealth::SystemNoAudioDetected.indicator_warning(true),
            Some((
                "Still recording. No call audio detected".to_string(),
                "meetingSystemAudio"
            ))
        );
        assert_eq!(
            MeetingAudioHealth::SystemNoAudioDetected.indicator_warning(false),
            Some(("Not hearing the other side".to_string(), "meetingSystemAudio"))
        );

        // System error + mic stall/disconnect yields BothTracksFailed instead of "Recording you, not others".
        let mut both_tracker = MeetingAudioHealthTracker::new();
        let mut both_in = stalled_in;
        both_in.system_error = Some("loopback failed");
        assert_eq!(
            both_tracker.tick(1.0, both_in),
            MeetingAudioHealth::SystemCaptureFailed("loopback failed".into())
        );
        let both_health = both_tracker.tick(2.5, both_in);
        assert_eq!(
            both_health,
            MeetingAudioHealth::BothTracksFailed("loopback failed".into())
        );
        assert_eq!(
            both_health.indicator_warning(true),
            Some(("No audio capturing — check devices".to_string(), "microphone"))
        );
        assert_eq!(both_health.serialized_health_tag(), Some("both_tracks_failed"));

        let mut immediate_both = stalled_in;
        immediate_both.system_error = Some("loopback failed");
        immediate_both.mic_error = Some("mic disconnected");
        assert!(matches!(
            MeetingAudioHealthTracker::new().tick(0.5, immediate_both),
            MeetingAudioHealth::BothTracksFailed(_)
        ));

        // Stereo WAV storage failure (device_error) alongside system error must NOT report
        // BothTracksFailed while microphone buffers keep arriving cleanly in memory.
        let mut wav_plus_sys = stalled_in;
        wav_plus_sys.mic_buffer_count = 4;
        wav_plus_sys.mic_has_non_zero = true;
        wav_plus_sys.system_error = Some("loopback failed");
        wav_plus_sys.device_error = Some("Stereo WAV recording stopped (disk full)");
        assert_eq!(
            MeetingAudioHealthTracker::new().tick(1.0, wav_plus_sys),
            MeetingAudioHealth::SystemCaptureFailed("loopback failed".into())
        );

        let shared = LoopbackSharedState {
            mic_samples: Mutex::new(Vec::new()),
            system_samples: Mutex::new(Vec::new()),
            mixed_i16: Mutex::new(Vec::new()),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(None),
            system_active: AtomicBool::new(false),
            mic_buffer_count: AtomicU64::new(4),
            mic_has_non_zero: AtomicBool::new(true),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(0),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(Some("loopback failed".into())),
            device_error: Mutex::new(Some("Stereo WAV recording stopped (disk full)".into())),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: true,
            started_at: Instant::now(),
        };
        assert_eq!(
            shared.compute_health(),
            MeetingAudioHealth::SystemCaptureFailed("loopback failed".into())
        );
    }

    #[test]
    fn startup_shutdown_guard_signals_stop_unless_disarmed() {
        let stop_armed = Arc::new(AtomicBool::new(false));
        let running_armed = Arc::new(AtomicBool::new(true));
        {
            let _guard = StartupShutdownGuard::new(&stop_armed, &running_armed);
        }
        assert!(stop_armed.load(Ordering::SeqCst));
        assert!(!running_armed.load(Ordering::SeqCst));

        let stop_disarmed = Arc::new(AtomicBool::new(false));
        let running_disarmed = Arc::new(AtomicBool::new(true));
        {
            let mut guard = StartupShutdownGuard::new(&stop_disarmed, &running_disarmed);
            guard.disarm();
        }
        assert!(!stop_disarmed.load(Ordering::SeqCst));
        assert!(running_disarmed.load(Ordering::SeqCst));
    }

    #[test]
    fn start_with_cancel_returns_none_immediately_when_pre_cancelled() {
        let cancel_flag = Arc::new(AtomicBool::new(true));
        let res = MeetingLoopbackSession::start_with_cancel(
            LoopbackConfig {
                mic_device_uid: None,
                capture_system_audio: true,
                save_stereo_wav_path: None,
                level_push_hz: 15,
            },
            None,
            Some(cancel_flag),
        )
        .expect("pre-cancelled start should return Ok(None)");
        assert!(res.is_none());
    }

    #[test]
    fn wait_for_init_treats_disconnect_after_cancel_as_cancelled() {
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let (tx, rx) = std::sync::mpsc::channel::<Result<String>>();
        let flag_c = Arc::clone(&cancel_flag);
        let worker = thread::spawn(move || {
            flag_c.store(true, Ordering::SeqCst);
            drop(tx);
        });
        let outcome = wait_for_init(&rx, Duration::from_secs(1), Some(&cancel_flag));
        worker.join().unwrap();
        assert!(matches!(outcome, InitWait::Cancelled));
    }

    #[test]
    fn retire_worker_bounded_does_not_hang_on_blocked_worker() {
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let blocked = thread::spawn(move || {
            let _ = rx.recv();
        });
        let started = Instant::now();
        assert!(!retire_worker_bounded(blocked, Duration::from_millis(40)));
        assert!(started.elapsed() < Duration::from_millis(500));
        let _ = tx.send(());

        let quick = thread::spawn(|| {});
        assert!(retire_worker_bounded(quick, Duration::from_millis(250)));
    }

    #[test]
    fn system_loopback_timeout_records_system_capture_error_health() {
        let shared = LoopbackSharedState {
            mic_samples: Mutex::new(Vec::new()),
            system_samples: Mutex::new(Vec::new()),
            mixed_i16: Mutex::new(Vec::new()),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(None),
            system_active: AtomicBool::new(false),
            mic_buffer_count: AtomicU64::new(10),
            mic_has_non_zero: AtomicBool::new(true),
            system_has_non_zero: AtomicBool::new(false),
            last_mic_audible_ms: AtomicU64::new(100),
            last_system_audible_ms: AtomicU64::new(0),
            levels: Mutex::new(MeetingLevels::default()),
            mic_device_name: Mutex::new(Some("Mic".into())),
            system_device_name: Mutex::new(None),
            mic_capture_error: Mutex::new(None),
            system_capture_error: Mutex::new(Some(SYSTEM_LOOPBACK_TIMEOUT_ERROR.to_string())),
            device_error: Mutex::new(None),
            health_state: Mutex::new(MeetingAudioHealth::Healthy),
            capture_system: true,
            started_at: Instant::now(),
        };
        assert_eq!(
            shared.compute_health(),
            MeetingAudioHealth::SystemCaptureFailed(SYSTEM_LOOPBACK_TIMEOUT_ERROR.to_string())
        );
    }
}
