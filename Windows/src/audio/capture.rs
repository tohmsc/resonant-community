//! Real Windows WASAPI microphone capture, PCM/float/multi-channel decoding,
//! streaming 16kHz mono resampling, real-time RMS/dB level metering, and WAV I/O.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use tracing::{debug, warn};
use wasapi::{Device, DeviceEnumerator, Direction, SampleType, StreamMode, WaveFormat};

use crate::audio::ComGuard;

/// Target sample rate for Parakeet / ONNX STT and diarization pipelines.
pub const TARGET_SAMPLE_RATE: u32 = 16_000;
/// Target channel count for mono speech pipelines.
pub const TARGET_CHANNELS: u16 = 1;

/// Configuration for a WASAPI microphone capture session.
#[derive(Debug, Clone)]
pub struct CaptureConfig {
    /// Specific WASAPI endpoint ID, or `None` to use the current Windows default capture device.
    pub device_uid: Option<String>,
    /// Optional destination path to write a 16-bit PCM 16kHz mono WAV when capture stops.
    pub save_wav_path: Option<PathBuf>,
    /// Target UI level push cadence in Hz (default 15Hz).
    pub level_push_hz: u32,
    /// Optional hard safety limit in seconds.
    pub max_duration_secs: Option<f64>,
}

impl Default for CaptureConfig {
    fn default() -> Self {
        Self {
            device_uid: None,
            save_wav_path: None,
            level_push_hz: 15,
            max_duration_secs: None,
        }
    }
}

/// Real-time audio level snapshot emitted during capture.
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CaptureLevelSnapshot {
    /// Perceptual normalized level in `0.0..=1.0` suitable for WebUI meters.
    pub level: f64,
    /// Linear RMS amplitude in `0.0..=1.0`.
    pub rms: f32,
    /// Signal level in dBFS (`-120.0..=0.0`).
    pub db: f32,
    /// Elapsed recording duration in seconds.
    pub elapsed_secs: f64,
}

/// Result returned when an `AudioCaptureSession` stops normally.
#[derive(Debug, Clone)]
pub struct CaptureOutput {
    /// Captured mono audio resampled to 16kHz `f32` in `[-1.0, 1.0]`.
    pub samples_16k: Vec<f32>,
    /// Recording duration in seconds.
    pub duration_secs: f64,
    /// Peak signal level observed during capture in dBFS.
    pub peak_db: f32,
    /// Saved WAV path if `save_wav_path` was provided and written successfully.
    pub wav_path: Option<PathBuf>,
    /// Actual WASAPI device ID that captured audio.
    pub device_id: String,
    /// Friendly name of the capture device.
    pub device_name: String,
    /// The device stopped working before capture was asked to stop, so the audio is cut short.
    pub device_lost: bool,
    /// Sample rate of `samples_16k` (always `TARGET_SAMPLE_RATE` = 16000).
    pub sample_rate: u32,
}

/// Stateful streaming linear resampler preserving phase across arbitrary packet sizes.
#[derive(Debug, Clone)]
pub struct StreamingResampler {
    from_rate: u32,
    to_rate: u32,
    step: f64,
    /// Fractional position inside `[prev_sample, current_buffer...]`.
    /// Position `0.0` maps to `prev_sample` once primed, or `input[0]` on the first block.
    phase: f64,
    prev_sample: Option<f32>,
}

impl StreamingResampler {
    pub fn new(from_rate: u32, to_rate: u32) -> Self {
        let from = from_rate.max(1);
        let to = to_rate.max(1);
        Self {
            from_rate: from,
            to_rate: to,
            step: from as f64 / to as f64,
            phase: 0.0,
            prev_sample: None,
        }
    }

    /// Resamples a contiguous mono chunk and appends output samples to `out`.
    pub fn process_into(&mut self, input: &[f32], out: &mut Vec<f32>) {
        if input.is_empty() {
            return;
        }
        if self.from_rate == self.to_rate {
            out.extend_from_slice(input);
            self.prev_sample = input.last().copied();
            return;
        }

        // Virtual slice: index 0 is `prev_sample` (if primed), indices 1..=len are `input`.
        let (has_prev, total_len) = match self.prev_sample {
            Some(_) => (true, input.len() + 1),
            None => (false, input.len()),
        };

        let sample_at = |idx: usize| -> f32 {
            if has_prev {
                if idx == 0 {
                    self.prev_sample.unwrap_or(0.0)
                } else {
                    input[idx - 1]
                }
            } else {
                input[idx]
            }
        };

        let last_valid = (total_len - 1) as f64;
        while self.phase <= last_valid {
            let i0 = self.phase.floor() as usize;
            let frac = (self.phase - i0 as f64) as f32;
            let s0 = sample_at(i0);
            let s1 = if i0 + 1 < total_len {
                sample_at(i0 + 1)
            } else {
                s0
            };
            out.push((s0 + (s1 - s0) * frac).clamp(-1.0, 1.0));
            self.phase += self.step;
        }

        // Advance phase relative to the new last sample, which becomes index 0 next call.
        self.phase -= last_valid;
        self.prev_sample = input.last().copied();
    }

    pub fn process(&mut self, input: &[f32]) -> Vec<f32> {
        let estimated = ((input.len() as f64 * self.to_rate as f64) / self.from_rate as f64).ceil()
            as usize
            + 2;
        let mut out = Vec::with_capacity(estimated);
        self.process_into(input, &mut out);
        out
    }
}

/// Resamples a full mono buffer from `from_rate` Hz to `to_rate` Hz using linear interpolation.
pub fn resample_linear(input: &[f32], from_rate: u32, to_rate: u32) -> Vec<f32> {
    if input.is_empty() || from_rate == 0 || to_rate == 0 {
        return Vec::new();
    }
    if from_rate == to_rate {
        return input.to_vec();
    }
    let ratio = from_rate as f64 / to_rate as f64;
    let out_len = ((input.len() as f64) / ratio).round().max(1.0) as usize;
    let mut output = Vec::with_capacity(out_len);
    let max_idx = input.len() - 1;

    for i in 0..out_len {
        let src_pos = i as f64 * ratio;
        let i0 = (src_pos.floor() as usize).min(max_idx);
        let i1 = (i0 + 1).min(max_idx);
        let frac = (src_pos - i0 as f64) as f32;
        let sample = input[i0] + (input[i1] - input[i0]) * frac;
        output.push(sample.clamp(-1.0, 1.0));
    }

    output
}

/// Downmixes interleaved multi-channel `f32` audio to mono by averaging channels.
pub fn downmix_to_mono(interleaved: &[f32], channels: usize) -> Vec<f32> {
    if interleaved.is_empty() || channels == 0 {
        return Vec::new();
    }
    if channels == 1 {
        return interleaved.to_vec();
    }
    let frames = interleaved.len() / channels;
    let inv = 1.0 / channels as f32;
    let mut mono = Vec::with_capacity(frames);
    for frame in interleaved.chunks_exact(channels) {
        let sum: f32 = frame.iter().copied().sum();
        mono.push((sum * inv).clamp(-1.0, 1.0));
    }
    mono
}

/// Decodes raw interleaved WASAPI capture bytes (IEEE float32/64 or PCM 8/16/24/32)
/// directly into mono `f32` samples in `[-1.0, 1.0]`.
pub fn decode_wasapi_bytes_to_mono_f32(
    bytes: &[u8],
    channels: usize,
    bits_per_sample: u16,
    valid_bits_per_sample: u16,
    sample_type: SampleType,
) -> Vec<f32> {
    if bytes.is_empty() || channels == 0 || bits_per_sample == 0 {
        return Vec::new();
    }
    let bytes_per_sample = (bits_per_sample as usize) / 8;
    if bytes_per_sample == 0 {
        return Vec::new();
    }
    let frame_bytes = bytes_per_sample * channels;
    if frame_bytes == 0 || bytes.len() < frame_bytes {
        return Vec::new();
    }

    let frame_count = bytes.len() / frame_bytes;
    let inv_ch = 1.0 / channels as f32;
    let mut mono = Vec::with_capacity(frame_count);

    for frame in bytes.chunks_exact(frame_bytes) {
        let mut acc = 0.0f32;
        for ch in 0..channels {
            let s_bytes = &frame[ch * bytes_per_sample..(ch + 1) * bytes_per_sample];
            let sample = match (sample_type, bits_per_sample) {
                (SampleType::Float, 32) => {
                    let v = f32::from_le_bytes([s_bytes[0], s_bytes[1], s_bytes[2], s_bytes[3]]);
                    if v.is_finite() { v } else { 0.0 }
                }
                (SampleType::Float, 64) => {
                    let v = f64::from_le_bytes([
                        s_bytes[0], s_bytes[1], s_bytes[2], s_bytes[3], s_bytes[4], s_bytes[5],
                        s_bytes[6], s_bytes[7],
                    ]) as f32;
                    if v.is_finite() { v } else { 0.0 }
                }
                (SampleType::Int, 8) => (s_bytes[0] as f32 - 128.0) / 128.0,
                (SampleType::Int, 16) => {
                    let v = i16::from_le_bytes([s_bytes[0], s_bytes[1]]);
                    v as f32 / 32768.0
                }
                (SampleType::Int, 24) => {
                    // 24-bit signed little-endian packed in 3 bytes; sign-extend via shift.
                    let raw = (s_bytes[0] as i32)
                        | ((s_bytes[1] as i32) << 8)
                        | ((s_bytes[2] as i32) << 16);
                    let signed = (raw << 8) >> 8;
                    signed as f32 / 8_388_608.0
                }
                (SampleType::Int, 32) => {
                    let v = i32::from_le_bytes([s_bytes[0], s_bytes[1], s_bytes[2], s_bytes[3]]);
                    // WASAPI 24-in-32 container is MSB-justified in the upper 24 bits, so dividing
                    // by 2^31 works accurately for both 24-valid-in-32 and full 32-bit PCM.
                    let _ = valid_bits_per_sample;
                    (v as f64 / 2_147_483_648.0) as f32
                }
                _ => 0.0,
            };
            acc += sample;
        }
        mono.push((acc * inv_ch).clamp(-1.0, 1.0));
    }

    mono
}

/// Computes `(rms, db_fs)` for a slice of normalized `f32` samples.
/// Silence returns `(0.0, -120.0)`.
pub fn compute_rms_and_db(samples: &[f32]) -> (f32, f32) {
    if samples.is_empty() {
        return (0.0, -120.0);
    }
    let sum_sq: f64 = samples
        .iter()
        .map(|&s| {
            let v = if s.is_finite() { s as f64 } else { 0.0 };
            v * v
        })
        .sum();
    let rms = (sum_sq / samples.len() as f64).sqrt() as f32;
    let db = if rms > 1e-6 {
        (20.0 * rms.log10()).clamp(-120.0, 0.0)
    } else {
        -120.0
    };
    (rms, db)
}

/// Normalizes dBFS (`-60 dB..0 dB`) into `0.0..=1.0`, matching `AudioRecorder.normalizedAudioPower`.
pub fn normalized_audio_power(db: f32) -> f32 {
    if !db.is_finite() || db <= -60.0 {
        return 0.0;
    }
    ((db + 60.0) / 60.0).clamp(0.0, 1.0)
}

/// Applies a smooth perceptual curve to a `0.0..=1.0` linear power level for WebUI meters.
pub fn perceptual_mic_level(normalized: f32) -> f64 {
    let clamped = normalized.clamp(0.0, 1.0) as f64;
    clamped.powf(0.65).clamp(0.0, 1.0)
}

/// Writes mono `f32` samples as a 16-bit PCM WAV file using `hound`.
pub fn write_mono_wav(path: &Path, samples: &[f32], sample_rate: u32) -> Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("Failed to create WAV directory {}", parent.display()))?;
        }
    }
    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: sample_rate.max(1),
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    let mut writer = hound::WavWriter::create(path, spec)
        .with_context(|| format!("Failed to create WAV file {}", path.display()))?;
    for &sample in samples {
        let clamped = if sample.is_finite() {
            sample.clamp(-1.0, 1.0)
        } else {
            0.0
        };
        let s16 = (clamped * i16::MAX as f32).round() as i16;
        writer.write_sample(s16)?;
    }
    writer.finalize()?;
    Ok(())
}

/// Reads any PCM or IEEE-float WAV file and converts it to 16kHz mono `f32` samples.
pub fn read_wav_as_mono_16k(path: &Path) -> Result<Vec<f32>> {
    let mut reader = hound::WavReader::open(path)
        .with_context(|| format!("Failed to open WAV file {}", path.display()))?;
    let spec = reader.spec();
    let channels = spec.channels.max(1) as usize;

    let interleaved: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => reader
            .samples::<f32>()
            .collect::<std::result::Result<Vec<_>, _>>()?,
        hound::SampleFormat::Int => {
            let max_val = (1i64 << spec.bits_per_sample.saturating_sub(1).max(1)) as f32;
            reader
                .samples::<i32>()
                .map(|s| s.map(|v| (v as f32 / max_val).clamp(-1.0, 1.0)))
                .collect::<std::result::Result<Vec<_>, _>>()?
        }
    };

    let mono = downmix_to_mono(&interleaved, channels);
    Ok(resample_linear(&mono, spec.sample_rate, TARGET_SAMPLE_RATE))
}

/// Resolves a WASAPI capture `Device` by ID, falling back to the Windows default capture endpoint.
pub(crate) fn open_capture_device(
    enumerator: &DeviceEnumerator,
    preferred_uid: Option<&str>,
) -> Result<(Device, String, String)> {
    if let Some(uid) = preferred_uid.filter(|s| !s.trim().is_empty()) {
        if let Ok(dev) = enumerator.get_device(uid) {
            let id = dev.get_id().unwrap_or_else(|_| uid.to_string());
            let name = dev
                .get_friendlyname()
                .unwrap_or_else(|_| "Microphone".to_string());
            return Ok((dev, id, name));
        }
        warn!(uid = %uid, "Requested capture device unavailable, falling back to Windows default");
    }

    let dev = enumerator
        .get_default_device(Direction::Capture)
        .map_err(|e| anyhow!("No Windows microphone available: {e}"))?;
    let id = dev.get_id().unwrap_or_else(|_| "default".to_string());
    let name = dev
        .get_friendlyname()
        .unwrap_or_else(|_| "Default Microphone".to_string());
    Ok((dev, id, name))
}

/// Helper to read a WaveFormat's `SampleType` safely, defaulting to `Float` for 32-bit mix formats.
pub(crate) fn wave_format_sample_type(fmt: &WaveFormat) -> SampleType {
    fmt.get_subformat().unwrap_or_else(|_| {
        if fmt.get_bitspersample() == 32 {
            SampleType::Float
        } else {
            SampleType::Int
        }
    })
}

struct CaptureSharedState {
    samples_16k: Mutex<Vec<f32>>,
    level: Mutex<CaptureLevelSnapshot>,
    peak_db: Mutex<f32>,
    device_info: Mutex<(String, String)>,
    last_error: Mutex<Option<String>>,
}

/// Shareable non-blocking reader for tail snapshots of an active `AudioCaptureSession`.
#[derive(Clone)]
pub struct CaptureSampleBuffer(Arc<CaptureSharedState>);

impl CaptureSampleBuffer {
    pub fn try_tail_snapshot(&self, last_len: &mut usize) -> Option<(Vec<f32>, f64)> {
        let buf = self.0.samples_16k.try_lock().ok()?;
        let total = buf.len();
        if total < 9_600 || total.saturating_sub(*last_len) < 3_200 {
            return None;
        }
        *last_len = total;
        let start = total.saturating_sub(15 * 16_000);
        let slice = buf[start..].to_vec();
        let tail_rms_slice = &buf[total.saturating_sub(16_000)..];
        let sq_sum: f64 = tail_rms_slice
            .iter()
            .map(|&s| (s as f64) * (s as f64))
            .sum();
        let rms = (sq_sum / tail_rms_slice.len().max(1) as f64).sqrt();
        if rms < 0.008 {
            return None;
        }
        let level = (rms * 4.5).clamp(0.0, 1.0);
        Some((slice, level))
    }

    /// Reads newly captured 16 kHz mono samples starting at `read_offset` without blocking.
    /// Returns `None` if the capture mutex is currently held or no new samples have arrived.
    pub fn try_read_from_offset(&self, read_offset: &mut usize) -> Option<Vec<f32>> {
        let buf = self.0.samples_16k.try_lock().ok()?;
        if *read_offset >= buf.len() {
            return None;
        }
        let slice = buf[*read_offset..].to_vec();
        *read_offset = buf.len();
        Some(slice)
    }

    /// Reads the latest perceptual mic level without blocking.
    pub fn try_current_level(&self) -> f64 {
        self.0.level.try_lock().ok().map(|l| l.level).unwrap_or(0.0)
    }
}

/// Active WASAPI microphone capture handle.
///
/// Captures on a dedicated OS thread initialized in COM MTA mode, converts audio
/// continuously to 16kHz mono `f32`, computes real-time RMS/dB levels for 15Hz UI
/// updates, and optionally writes a WAV recording on stop.
pub struct AudioCaptureSession {
    stop_flag: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
    shared: Arc<CaptureSharedState>,
    save_wav_path: Option<PathBuf>,
    started_at: Instant,
    worker: Option<JoinHandle<()>>,
}

impl AudioCaptureSession {
    /// Starts capturing microphone audio on a background WASAPI thread.
    ///
    /// - `on_level`: optional callback invoked at `config.level_push_hz` (~15Hz) with RMS/dB & perceptual level.
    /// - `on_chunk`: optional callback invoked with each newly captured 16kHz mono `f32` slice (for live streaming STT).
    pub fn start(
        config: CaptureConfig,
        on_level: Option<Arc<dyn Fn(CaptureLevelSnapshot) + Send + Sync>>,
        on_chunk: Option<Arc<dyn Fn(&[f32]) + Send + Sync>>,
    ) -> Result<Self> {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let running = Arc::new(AtomicBool::new(true));
        let shared = Arc::new(CaptureSharedState {
            samples_16k: Mutex::new(Vec::with_capacity(TARGET_SAMPLE_RATE as usize * 10)),
            level: Mutex::new(CaptureLevelSnapshot::default()),
            peak_db: Mutex::new(-120.0),
            device_info: Mutex::new((String::new(), String::new())),
            last_error: Mutex::new(None),
        });

        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(String, String)>>();

        let stop_bg = Arc::clone(&stop_flag);
        let running_bg = Arc::clone(&running);
        let shared_bg = Arc::clone(&shared);
        let preferred_uid = config.device_uid.clone();
        let level_interval = Duration::from_millis(1000 / config.level_push_hz.clamp(1, 60) as u64);
        let max_duration = config.max_duration_secs;

        let worker = thread::Builder::new()
            .name("resonant-mic-capture".to_string())
            .spawn(move || {
                let _com = ComGuard::init_mta();
                let res = run_wasapi_capture_loop(
                    preferred_uid.as_deref(),
                    level_interval,
                    max_duration,
                    &stop_bg,
                    &shared_bg,
                    on_level,
                    on_chunk,
                    ready_tx,
                );
                if let Err(err) = res {
                    warn!(error = %err, "WASAPI mic capture loop ended with error");
                    if let Ok(mut e) = shared_bg.last_error.lock() {
                        *e = Some(err.to_string());
                    }
                }
                running_bg.store(false, Ordering::SeqCst);
            })
            .context("Failed to spawn WASAPI capture thread")?;

        // Wait briefly for WASAPI stream initialization so start() returns an immediate error
        // if no microphone exists or access is denied.
        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok((dev_id, dev_name))) => {
                if let Ok(mut info) = shared.device_info.lock() {
                    *info = (dev_id, dev_name);
                }
                Ok(Self {
                    stop_flag,
                    running,
                    shared,
                    save_wav_path: config.save_wav_path,
                    started_at: Instant::now(),
                    worker: Some(worker),
                })
            }
            Ok(Err(err)) => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = worker.join();
                Err(err)
            }
            Err(_) => {
                stop_flag.store(true, Ordering::SeqCst);
                let _ = worker.join();
                Err(anyhow!("Timed out initializing WASAPI microphone capture"))
            }
        }
    }

    pub fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    pub fn new_for_test(samples_16k: Vec<f32>, device_id: &str, device_name: &str) -> Self {
        let shared = Arc::new(CaptureSharedState {
            samples_16k: Mutex::new(samples_16k),
            level: Mutex::new(CaptureLevelSnapshot::default()),
            peak_db: Mutex::new(-30.0),
            device_info: Mutex::new((device_id.to_string(), device_name.to_string())),
            last_error: Mutex::new(None),
        });
        Self {
            stop_flag: Arc::new(AtomicBool::new(false)),
            running: Arc::new(AtomicBool::new(true)),
            shared,
            save_wav_path: None,
            started_at: Instant::now(),
            worker: None,
        }
    }

    pub fn current_level(&self) -> CaptureLevelSnapshot {
        self.shared
            .level
            .lock()
            .map(|g| *g)
            .unwrap_or_default()
    }

    pub fn current_peak_db(&self) -> f32 {
        self.shared
            .peak_db
            .lock()
            .map(|g| *g)
            .unwrap_or(-120.0)
    }

    /// Signals the background WASAPI capture loop to exit without blocking on thread join.
    pub fn signal_stop(&self) {
        self.stop_flag.store(true, Ordering::SeqCst);
    }

    pub fn device_name(&self) -> String {
        self.shared
            .device_info
            .lock()
            .map(|g| g.1.clone())
            .unwrap_or_default()
    }

    pub fn device_id(&self) -> String {
        self.shared
            .device_info
            .lock()
            .map(|g| g.0.clone())
            .unwrap_or_default()
    }

    pub fn last_error(&self) -> Option<String> {
        self.shared.last_error.lock().ok().and_then(|g| g.clone())
    }

    /// Returns a cloned snapshot of all 16kHz mono samples captured so far.
    pub fn snapshot_samples(&self) -> Vec<f32> {
        self.shared
            .samples_16k
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Returns a shareable handle to the live 16kHz sample buffer for non-blocking preview snapshots.
    pub fn sample_buffer_handle(&self) -> CaptureSampleBuffer {
        CaptureSampleBuffer(Arc::clone(&self.shared))
    }

    /// Stops capture cleanly, writes WAV if configured, and returns `CaptureOutput`.
    pub fn stop(mut self) -> Result<CaptureOutput> {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        self.running.store(false, Ordering::SeqCst);
        let device_lost = self.last_error().is_some();

        let samples_16k = self
            .shared
            .samples_16k
            .lock()
            .map(|mut g| std::mem::take(&mut *g))
            .unwrap_or_default();
        let peak_db = self
            .shared
            .peak_db
            .lock()
            .map(|g| *g)
            .unwrap_or(-120.0);
        let (device_id, device_name) = self
            .shared
            .device_info
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();

        let duration_secs = if !samples_16k.is_empty() {
            samples_16k.len() as f64 / TARGET_SAMPLE_RATE as f64
        } else {
            self.started_at.elapsed().as_secs_f64()
        };

        let wav_path = if let Some(path) = self.save_wav_path.take() {
            if !samples_16k.is_empty() {
                write_mono_wav(&path, &samples_16k, TARGET_SAMPLE_RATE)?;
                Some(path)
            } else {
                None
            }
        } else {
            None
        };

        Ok(CaptureOutput {
            samples_16k,
            duration_secs,
            peak_db,
            wav_path,
            device_id,
            device_name,
            device_lost,
            sample_rate: TARGET_SAMPLE_RATE,
        })
    }

    /// Cancels capture and discards buffered audio without writing any WAV file.
    pub fn cancel(mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        self.running.store(false, Ordering::SeqCst);
    }
}

impl Drop for AudioCaptureSession {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_wasapi_capture_loop(
    preferred_uid: Option<&str>,
    level_interval: Duration,
    max_duration_secs: Option<f64>,
    stop_flag: &AtomicBool,
    shared: &CaptureSharedState,
    on_level: Option<Arc<dyn Fn(CaptureLevelSnapshot) + Send + Sync>>,
    on_chunk: Option<Arc<dyn Fn(&[f32]) + Send + Sync>>,
    ready_tx: std::sync::mpsc::Sender<Result<(String, String)>>,
) -> Result<()> {
    let enumerator = match DeviceEnumerator::new() {
        Ok(e) => e,
        Err(err) => {
            let e = anyhow!("Failed to initialize WASAPI DeviceEnumerator: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let (device, dev_id, dev_name) = match open_capture_device(&enumerator, preferred_uid) {
        Ok(v) => v,
        Err(err) => {
            let _ = ready_tx.send(Err(anyhow!("{err}")));
            return Err(err);
        }
    };

    let mut audio_client = match device.get_iaudioclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to activate WASAPI AudioClient for {dev_name}: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let mix_format = match audio_client.get_mixformat() {
        Ok(f) => f,
        Err(err) => {
            let e = anyhow!("Failed to query mix format for {dev_name}: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    let (default_period, _min_period) = audio_client
        .get_device_period()
        .unwrap_or((100_000, 30_000));
    let buffer_hns = default_period.max(200_000); // >= 20ms

    // Try event-driven shared mode first; fall back to polling shared mode if a driver rejects events.
    let event_handle = match audio_client.initialize_client(
        &mix_format,
        Direction::Capture,
        StreamMode::EventsShared {
            autoconvert: false,
            buffer_duration_hns: buffer_hns,
        },
        None,
    ) {
        Ok(()) => audio_client.set_get_eventhandle().ok(),
        Err(ev_err) => {
            debug!(error = %ev_err, "EventsShared capture init failed, retrying PollingShared");
            audio_client = device
                .get_iaudioclient()
                .map_err(|e| anyhow!("Failed to re-activate AudioClient: {e}"))?;
            if let Err(poll_err) = audio_client.initialize_client(
                &mix_format,
                Direction::Capture,
                StreamMode::PollingShared {
                    autoconvert: false,
                    buffer_duration_hns: buffer_hns,
                },
                None,
            ) {
                let e = anyhow!("Failed to initialize WASAPI capture stream: {poll_err}");
                let _ = ready_tx.send(Err(anyhow!("{e}")));
                return Err(e);
            }
            None
        }
    };

    let capture_client = match audio_client.get_audiocaptureclient() {
        Ok(c) => c,
        Err(err) => {
            let e = anyhow!("Failed to acquire IAudioCaptureClient: {err}");
            let _ = ready_tx.send(Err(anyhow!("{e}")));
            return Err(e);
        }
    };

    if let Err(err) = audio_client.start_stream() {
        let e = anyhow!("Failed to start WASAPI capture stream: {err}");
        let _ = ready_tx.send(Err(anyhow!("{e}")));
        return Err(e);
    }

    debug!(
        device = %dev_name,
        format = %mix_format,
        "Started WASAPI microphone capture"
    );
    let _ = ready_tx.send(Ok((dev_id, dev_name)));

    let src_rate = mix_format.get_samplespersec();
    let channels = mix_format.get_nchannels().max(1) as usize;
    let bits = mix_format.get_bitspersample();
    let valid_bits = mix_format.get_validbitspersample();
    let sample_type = wave_format_sample_type(&mix_format);

    let mut resampler = StreamingResampler::new(src_rate, TARGET_SAMPLE_RATE);
    let mut raw_deque: VecDeque<u8> = VecDeque::with_capacity(32_768);
    let mut resampled_scratch: Vec<f32> = Vec::with_capacity(4096);
    let mut level_window: Vec<f32> = Vec::with_capacity(2048);

    let started_at = Instant::now();
    let mut last_level_push = Instant::now() - level_interval;

    let mut drain_packets = |level_window: &mut Vec<f32>| -> Result<()> {
        // Drain all queued packets from WASAPI.
        loop {
            let next_frames = match capture_client.get_next_packet_size() {
                Ok(Some(n)) => n,
                Ok(None) => 0,
                Err(err) => {
                    return Err(anyhow!("WASAPI capture device lost: {err}"));
                }
            };
            if next_frames == 0 {
                break;
            }

            raw_deque.clear();
            if let Err(err) = capture_client.read_from_device_to_deque(&mut raw_deque) {
                return Err(anyhow!("WASAPI read_from_device failed: {err}"));
            }

            let contiguous = raw_deque.make_contiguous();
            if contiguous.is_empty() {
                continue;
            }

            let mono = decode_wasapi_bytes_to_mono_f32(
                contiguous,
                channels,
                bits,
                valid_bits,
                sample_type,
            );
            if mono.is_empty() {
                continue;
            }

            resampled_scratch.clear();
            resampler.process_into(&mono, &mut resampled_scratch);

            if !resampled_scratch.is_empty() {
                level_window.extend_from_slice(&resampled_scratch);
                if let Ok(mut buf) = shared.samples_16k.lock() {
                    buf.extend_from_slice(&resampled_scratch);
                }
                if let Some(ref cb) = on_chunk {
                    cb(&resampled_scratch);
                }
            }
        }
        Ok(())
    };

    while !stop_flag.load(Ordering::SeqCst) {
        if let Some(max_secs) = max_duration_secs {
            if started_at.elapsed().as_secs_f64() >= max_secs {
                break;
            }
        }

        if let Some(ref handle) = event_handle {
            // Short timeout ensures responsive stop even if the device stops firing events.
            let _ = handle.wait_for_event(40);
        } else {
            thread::sleep(Duration::from_millis(10));
        }

        if let Err(err) = drain_packets(&mut level_window) {
            let _ = audio_client.stop_stream();
            return Err(err);
        }

        if last_level_push.elapsed() >= level_interval {
            let (rms, db) = compute_rms_and_db(&level_window);
            level_window.clear();
            let norm = normalized_audio_power(db);
            let snapshot = CaptureLevelSnapshot {
                level: perceptual_mic_level(norm),
                rms,
                db,
                elapsed_secs: started_at.elapsed().as_secs_f64(),
            };
            if let Ok(mut lv) = shared.level.lock() {
                *lv = snapshot;
            }
            if let Ok(mut peak) = shared.peak_db.lock() {
                if db > *peak {
                    *peak = db;
                }
            }
            if let Some(ref cb) = on_level {
                cb(snapshot);
            }
            last_level_push = Instant::now();
        }
    }

    // Drain any buffered WASAPI packets once more before stopping so short early-released captures keep audio.
    if let Err(err) = drain_packets(&mut level_window) {
        let _ = audio_client.stop_stream();
        return Err(err);
    }

    let _ = audio_client.stop_stream();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    #[test]
    fn resample_48k_to_16k_preserves_length_and_tone() {
        let from_rate = 48_000u32;
        let duration_secs = 0.5f32;
        let n = (from_rate as f32 * duration_secs) as usize;
        let freq = 440.0f32;
        let input: Vec<f32> = (0..n)
            .map(|i| (2.0 * PI * freq * i as f32 / from_rate as f32).sin() * 0.5)
            .collect();

        let out = resample_linear(&input, from_rate, TARGET_SAMPLE_RATE);
        assert_eq!(out.len(), 8_000);

        // RMS should remain ~0.5 / sqrt(2) ≈ 0.3535
        let (rms, _db) = compute_rms_and_db(&out);
        assert!((rms - 0.3535).abs() < 0.02, "unexpected rms {rms}");
    }

    #[test]
    fn streaming_resampler_matches_batch_length() {
        let input: Vec<f32> = (0..4800)
            .map(|i| (2.0 * PI * 300.0 * i as f32 / 48_000.0).sin() * 0.7)
            .collect();
        let mut resampler = StreamingResampler::new(48_000, 16_000);
        let mut streamed = Vec::new();
        for chunk in input.chunks(480) {
            resampler.process_into(chunk, &mut streamed);
        }
        assert!(
            (streamed.len() as isize - 1600).abs() <= 2,
            "got {} samples",
            streamed.len()
        );
        let (rms, _) = compute_rms_and_db(&streamed);
        assert!((rms - 0.7 / 2.0f32.sqrt()).abs() < 0.03, "rms={rms}");
    }

    #[test]
    fn decode_stereo_int16_and_float32_to_mono() {
        // Stereo float32: L=0.5, R=-0.1 -> mono=0.2
        let mut f32_bytes = Vec::new();
        f32_bytes.extend_from_slice(&0.5f32.to_le_bytes());
        f32_bytes.extend_from_slice(&(-0.1f32).to_le_bytes());
        let mono = decode_wasapi_bytes_to_mono_f32(&f32_bytes, 2, 32, 32, SampleType::Float);
        assert_eq!(mono.len(), 1);
        assert!((mono[0] - 0.2).abs() < 1e-6);

        // Stereo int16: L=16384 (0.5), R=16384 (0.5) -> mono=0.5
        let mut i16_bytes = Vec::new();
        i16_bytes.extend_from_slice(&16384i16.to_le_bytes());
        i16_bytes.extend_from_slice(&16384i16.to_le_bytes());
        let mono_i16 = decode_wasapi_bytes_to_mono_f32(&i16_bytes, 2, 16, 16, SampleType::Int);
        assert_eq!(mono_i16.len(), 1);
        assert!((mono_i16[0] - 0.5).abs() < 1e-4);
    }

    #[test]
    fn wav_write_and_read_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let wav_path = dir.path().join("test_mono.wav");
        let original: Vec<f32> = (0..1600)
            .map(|i| (2.0 * PI * 440.0 * i as f32 / 16_000.0).sin() * 0.6)
            .collect();

        write_mono_wav(&wav_path, &original, TARGET_SAMPLE_RATE).unwrap();
        let loaded = read_wav_as_mono_16k(&wav_path).unwrap();
        assert_eq!(loaded.len(), original.len());
        for (a, b) in original.iter().zip(loaded.iter()) {
            assert!((a - b).abs() < 0.001, "mismatch {a} vs {b}");
        }
    }

    #[test]
    fn try_read_from_offset_reads_incrementally_and_skips_when_locked() {
        let sess = AudioCaptureSession::new_for_test(vec![0.1, 0.2, 0.3], "mic-1", "Mic");
        let handle = sess.sample_buffer_handle();
        let mut offset = 0;

        let first = handle.try_read_from_offset(&mut offset).unwrap();
        assert_eq!(first, vec![0.1, 0.2, 0.3]);
        assert_eq!(offset, 3);
        assert!(handle.try_read_from_offset(&mut offset).is_none());

        {
            let mut guard = sess.shared.samples_16k.lock().unwrap();
            guard.extend_from_slice(&[0.4, 0.5]);
            assert!(handle.try_read_from_offset(&mut offset).is_none());
            assert_eq!(offset, 3);
        }

        let second = handle.try_read_from_offset(&mut offset).unwrap();
        assert_eq!(second, vec![0.4, 0.5]);
        assert_eq!(offset, 5);
        assert!(handle.try_read_from_offset(&mut offset).is_none());
    }
}
