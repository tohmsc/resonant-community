//! Real Windows WASAPI system loopback capture for meetings (`AUDCLNT_STREAMFLAGS_LOOPBACK`),
//! capturing synchronized 16kHz mono `mic` ("me") and `system` ("them") tracks, silence/health
//! diagnostics, 15Hz dual-meter level updates, and optional stereo WAV recording.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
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

/// Real-time audio health / silence diagnostic state for a meeting recording.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MeetingAudioHealth {
    Healthy,
    MicSilent,
    SystemSilent,
    BothSilent,
    DeviceLost(String),
}

impl MeetingAudioHealth {
    /// Returns an optional user-facing status string matching `LiveMeeting.audioHealth`.
    pub fn as_status_string(&self) -> Option<String> {
        match self {
            Self::Healthy => None,
            Self::MicSilent => Some("No microphone signal detected".to_string()),
            Self::SystemSilent => Some("No system audio detected yet".to_string()),
            Self::BothSilent => Some("No audio detected from microphone or system".to_string()),
            Self::DeviceLost(msg) => Some(format!("Audio device interrupted: {msg}")),
        }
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
    levels: Mutex<MeetingLevels>,
    last_mic_audible: Mutex<Option<Instant>>,
    last_system_audible: Mutex<Option<Instant>>,
    mic_device_name: Mutex<Option<String>>,
    system_device_name: Mutex<Option<String>>,
    device_error: Mutex<Option<String>>,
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
        if let Ok(err) = self.device_error.lock() {
            if let Some(msg) = err.as_ref() {
                return MeetingAudioHealth::DeviceLost(msg.clone());
            }
        }
        let elapsed = self.started_at.elapsed().as_secs_f64();
        if elapsed < 5.0 {
            return MeetingAudioHealth::Healthy;
        }
        let mic_recent = self
            .last_mic_audible
            .lock()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed().as_secs_f64() < 15.0)
            .unwrap_or(false);
        let sys_recent = !self.capture_system
            || self
                .last_system_audible
                .lock()
                .ok()
                .and_then(|g| *g)
                .map(|t| t.elapsed().as_secs_f64() < 30.0)
                .unwrap_or(false);

        match (mic_recent, sys_recent) {
            (true, true) => MeetingAudioHealth::Healthy,
            (false, true) => MeetingAudioHealth::MicSilent,
            (true, false) => MeetingAudioHealth::SystemSilent,
            (false, false) => MeetingAudioHealth::BothSilent,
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

impl MeetingLoopbackSession {
    /// Starts capturing microphone audio and (when `config.capture_system_audio` is true)
    /// Windows default render loopback audio simultaneously.
    pub fn start(
        config: LoopbackConfig,
        on_levels: Option<Arc<dyn Fn(MeetingLevels) + Send + Sync>>,
    ) -> Result<Self> {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let paused = Arc::new(AtomicBool::new(false));
        let mic_muted = Arc::new(AtomicBool::new(false));
        let running = Arc::new(AtomicBool::new(true));

        let shared = Arc::new(LoopbackSharedState {
            mic_samples: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 8)),
            system_samples: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 8)),
            mixed_i16: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 30)),
            wav_writer: Mutex::new(None),
            save_wav_path: Mutex::new(config.save_stereo_wav_path.clone()),
            system_active: AtomicBool::new(false),
            levels: Mutex::new(MeetingLevels::default()),
            last_mic_audible: Mutex::new(None),
            last_system_audible: Mutex::new(None),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            device_error: Mutex::new(None),
            capture_system: config.capture_system_audio,
            started_at: Instant::now(),
        });

        // 1. Spawn microphone capture thread.
        let (mic_tx, mic_rx) = std::sync::mpsc::channel::<Result<String>>();
        let mic_worker = {
            let stop_bg = Arc::clone(&stop_flag);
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
                        &paused_bg,
                        &mic_muted_bg,
                        &shared_bg,
                        mic_tx,
                    ) {
                        warn!(error = %err, "Meeting mic capture ended with error");
                        if let Ok(mut e) = shared_bg.device_error.lock() {
                            if e.is_none() {
                                *e = Some(err.to_string());
                            }
                        }
                    }
                })
                .context("Failed to spawn meeting mic thread")?
        };

        let mic_init = mic_rx
            .recv_timeout(Duration::from_secs(5))
            .map_err(|_| anyhow!("Timed out starting meeting microphone capture"))?;
        match mic_init {
            Ok(name) => {
                if let Ok(mut n) = shared.mic_device_name.lock() {
                    *n = Some(name);
                }
            }
            Err(err) => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = mic_worker.join();
                return Err(err);
            }
        }

        // 2. Spawn WASAPI loopback thread for default render endpoint (if Call Mode).
        let system_worker = if config.capture_system_audio {
            let (sys_tx, sys_rx) = std::sync::mpsc::channel::<Result<String>>();
            let stop_bg = Arc::clone(&stop_flag);
            let paused_bg = Arc::clone(&paused);
            let shared_bg = Arc::clone(&shared);
            let handle = thread::Builder::new()
                .name("resonant-meeting-loopback".to_string())
                .spawn(move || {
                    let _com = ComGuard::init_mta();
                    if let Err(err) =
                        run_wasapi_loopback_loop(&stop_bg, &paused_bg, &shared_bg, sys_tx)
                    {
                        warn!(error = %err, "Meeting WASAPI loopback ended with error");
                        if let Ok(mut e) = shared_bg.device_error.lock() {
                            if e.is_none() {
                                *e = Some(err.to_string());
                            }
                        }
                    }
                })
                .context("Failed to spawn meeting loopback thread")?;

            match sys_rx.recv_timeout(Duration::from_secs(5)) {
                Ok(Ok(name)) => {
                    shared.system_active.store(true, Ordering::SeqCst);
                    if let Ok(mut n) = shared.system_device_name.lock() {
                        *n = Some(name);
                    }
                    Some(handle)
                }
                Ok(Err(err)) => {
                    // Degrade cleanly to mic-only if no render endpoint exists (e.g. headless PC),
                    // recording the issue in health diagnostics without killing the meeting.
                    warn!(error = %err, "System loopback unavailable; continuing with mic only");
                    let _ = handle.join();
                    None
                }
                Err(_) => {
                    warn!("Timed out starting WASAPI loopback; continuing with mic only");
                    Some(handle)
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
            let shared_bg = Arc::clone(&shared);
            thread::Builder::new()
                .name("resonant-meeting-compact".to_string())
                .spawn(move || {
                    let mut ticks = 0u32;
                    while !stop_bg.load(Ordering::SeqCst) {
                        thread::sleep(Duration::from_millis(100));
                        ticks = ticks.wrapping_add(1);
                        if ticks % 10 == 0 {
                            let _ = flush_shared_audio(&shared_bg, false);
                        }
                    }
                })
                .ok()
        };

        Ok(Self {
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
        })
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
        let mic_secs = self
            .shared
            .last_mic_audible
            .lock()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed().as_secs_f64())
            .unwrap_or_else(|| self.shared.started_at.elapsed().as_secs_f64());
        let sys_secs = self.seconds_since_system_audible();
        if self.shared.capture_system {
            mic_secs.min(sys_secs)
        } else {
            mic_secs
        }
    }

    /// Seconds elapsed since the local microphone last carried audible speech/audio.
    pub fn seconds_since_mic_audible(&self) -> f64 {
        self.shared
            .last_mic_audible
            .lock()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed().as_secs_f64())
            .unwrap_or_else(|| self.shared.started_at.elapsed().as_secs_f64())
    }

    /// Seconds elapsed since system loopback last carried audible call audio (or mic if Room Mode).
    pub fn seconds_since_system_audible(&self) -> f64 {
        if !self.shared.capture_system {
            return self
                .shared
                .last_mic_audible
                .lock()
                .ok()
                .and_then(|g| *g)
                .map(|t| t.elapsed().as_secs_f64())
                .unwrap_or_else(|| self.shared.started_at.elapsed().as_secs_f64());
        }
        self.shared
            .last_system_audible
            .lock()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed().as_secs_f64())
            .unwrap_or_else(|| self.shared.started_at.elapsed().as_secs_f64())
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
    paused: &AtomicBool,
    mic_muted: &AtomicBool,
    shared: &LoopbackSharedState,
    ready_tx: std::sync::mpsc::Sender<Result<String>>,
) -> Result<()> {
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

    if let Err(err) = client.start_stream() {
        let e = anyhow!("Failed to start meeting mic stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    debug!(device = %name, format = %mix_format, "Meeting microphone stream started");
    let _ = ready_tx.send(Ok(name));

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
                    let (_rms, db) = compute_rms_and_db(&resampled);
                    let norm = normalized_audio_power(db);
                    if norm >= 0.03 {
                        if let Ok(mut t) = shared.last_mic_audible.lock() {
                            *t = Some(Instant::now());
                        }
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
    paused: &AtomicBool,
    shared: &LoopbackSharedState,
    ready_tx: std::sync::mpsc::Sender<Result<String>>,
) -> Result<()> {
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

    if let Err(err) = client.start_stream() {
        let e = anyhow!("Failed to start WASAPI loopback stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    debug!(device = %name, format = %mix_format, "WASAPI system loopback stream started");
    let _ = ready_tx.send(Ok(name));

    let src_rate = mix_format.get_samplespersec();
    let channels = mix_format.get_nchannels().max(1) as usize;
    let bits = mix_format.get_bitspersample();
    let valid_bits = mix_format.get_validbitspersample();
    let sample_type = wave_format_sample_type(&mix_format);

    let mut resampler = StreamingResampler::new(src_rate, TARGET_SAMPLE_RATE);
    let mut raw = VecDeque::with_capacity(32_768);
    let mut resampled = Vec::with_capacity(4096);
    let mut last_tick = Instant::now();

    while !stop_flag.load(Ordering::SeqCst) {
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
                let (_rms, db) = compute_rms_and_db(&resampled);
                let norm = normalized_audio_power(db);
                if norm >= 0.02 {
                    if let Ok(mut t) = shared.last_system_audible.lock() {
                        *t = Some(Instant::now());
                    }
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
            levels: Mutex::new(MeetingLevels::default()),
            last_mic_audible: Mutex::new(None),
            last_system_audible: Mutex::new(None),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            device_error: Mutex::new(None),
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
            levels: Mutex::new(MeetingLevels::default()),
            last_mic_audible: Mutex::new(None),
            last_system_audible: Mutex::new(None),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            device_error: Mutex::new(None),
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
            levels: Mutex::new(MeetingLevels::default()),
            last_mic_audible: Mutex::new(None),
            last_system_audible: Mutex::new(None),
            mic_device_name: Mutex::new(None),
            system_device_name: Mutex::new(None),
            device_error: Mutex::new(None),
            capture_system: true,
            started_at: Instant::now(),
        };

        assert!(flush_shared_audio(&shared, false).is_ok());
        assert_eq!(shared.mic_samples.lock().unwrap().len(), MAX_TRACK_SKEW_SAMPLES);
        assert_eq!(shared.system_samples.lock().unwrap().len(), 0);
        assert_eq!(shared.mixed_i16.lock().unwrap().len(), excess);
    }
}
