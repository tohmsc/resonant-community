//! Local neural speaker diarization via `parakeet_rs::sortformer::Sortformer`
//! (NVIDIA Nemotron-3 Diarization / Sortformer v3, up to 8 speakers, 16kHz f32 mono),
//! acoustic voiceprint embedding extraction, and Voice ID enrollment management.

use std::collections::HashSet;
use std::f32::consts::PI;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use anyhow::{Context, Result, anyhow};
use chrono::Utc;
use parakeet_rs::sortformer::{DiarizationConfig, NUM_SPEAKERS, Sortformer, StreamingProfile};
use serde::{Deserialize, Serialize};
use tracing::warn;

use crate::audio::{
    AudioCaptureSession, CaptureConfig, TARGET_SAMPLE_RATE, read_wav_as_mono_16k,
};
use crate::models::catalog::{VoiceProfileStatusDTO, speaker_model_onnx_path};
use crate::models::stt::{ExecutionBackend, SttTimedToken, load_with_directml_fallback};

/// Dimensionality of Resonant's lightweight local acoustic speaker voiceprint vector.
pub const VOICEPRINT_DIM: usize = 64;
/// Minimum spoken duration (in seconds) required to save a Voice ID enrollment.
pub const MINIMUM_ENROLLMENT_DURATION_SECS: f64 = 10.0;
/// Recommended spoken duration (in seconds) for a full progress ring.
pub const RECOMMENDED_ENROLLMENT_DURATION_SECS: f64 = 20.0;

/// Single speaker turn emitted by Sortformer diarization.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct DiarizationTurn {
    /// Zero-based speaker slot (`0..NUM_SPEAKERS`).
    pub speaker_id: usize,
    /// Human-readable default speaker label (`"Speaker 1"`, `"Speaker 2"`, …).
    pub speaker_label: String,
    pub start_secs: f64,
    pub end_secs: f64,
}

/// Complete diarization result for a meeting or imported audio file.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct DiarizationOutput {
    pub turns: Vec<DiarizationTurn>,
    pub speaker_count: usize,
    pub backend: String,
}

struct LoadedSortformer {
    engine: Sortformer,
    backend: ExecutionBackend,
}

/// Thread-safe wrapper around `parakeet_rs::sortformer::Sortformer` (DirectML first, CPU fallback).
#[derive(Clone)]
pub struct LocalDiarizer {
    models_root: PathBuf,
    slot: Arc<Mutex<Option<LoadedSortformer>>>,
}

impl LocalDiarizer {
    pub fn new(models_root: PathBuf) -> Self {
        Self {
            models_root,
            slot: Arc::new(Mutex::new(None)),
        }
    }

    pub fn is_model_available(&self) -> bool {
        speaker_model_onnx_path(&self.models_root, "recording").is_some()
    }

    pub fn unload(&self) {
        if let Ok(mut g) = self.slot.lock() {
            *g = None;
        }
    }

    /// Loads the Sortformer v3 ONNX session with DirectML -> CPU automatic fallback.
    pub fn load(&self, profile: StreamingProfile) -> Result<ExecutionBackend> {
        let mut guard = self
            .slot
            .lock()
            .map_err(|_| anyhow!("Diarizer mutex poisoned"))?;
        if let Some(ref mut existing) = *guard {
            let _ = existing.engine.set_profile(profile);
            return Ok(existing.backend);
        }

        let onnx_path = speaker_model_onnx_path(&self.models_root, "recording").ok_or_else(|| {
            anyhow!(
                "Speaker diarization model (nemotron3_diar_v3.onnx) is not downloaded under {}",
                self.models_root.display()
            )
        })?;

        let diar_cfg = DiarizationConfig::custom(0.55, 0.45);
        let (mut engine, backend) = load_with_directml_fallback("sortformer-v3", |exec_cfg| {
            Sortformer::with_config(&onnx_path, Some(exec_cfg), diar_cfg.clone())
        })?;
        engine
            .set_profile(profile)
            .map_err(|e| anyhow!("Failed to apply Sortformer streaming profile: {e}"))?;

        *guard = Some(LoadedSortformer { engine, backend });
        Ok(backend)
    }

    /// Diarizes mono 16kHz `f32` samples into merged speaker turns (up to `NUM_SPEAKERS = 8`).
    pub fn diarize_samples(
        &self,
        samples_16k_mono: &[f32],
        profile: StreamingProfile,
    ) -> Result<DiarizationOutput> {
        if samples_16k_mono.len() < TARGET_SAMPLE_RATE as usize / 2 {
            return Ok(DiarizationOutput {
                turns: Vec::new(),
                speaker_count: 0,
                backend: "sortformer-v3 (idle)".to_string(),
            });
        }

        self.load(profile)?;
        let mut guard = self
            .slot
            .lock()
            .map_err(|_| anyhow!("Diarizer mutex poisoned"))?;
        let loaded = guard
            .as_mut()
            .ok_or_else(|| anyhow!("Diarizer session missing after load"))?;

        let raw_segments = loaded
            .engine
            .diarize(samples_16k_mono.to_vec(), TARGET_SAMPLE_RATE, 1)
            .map_err(|e| anyhow!("Sortformer diarization failed: {e}"))?;

        let mut turns: Vec<DiarizationTurn> = raw_segments
            .into_iter()
            .filter(|seg| seg.speaker_id < NUM_SPEAKERS && seg.end > seg.start)
            .map(|seg| DiarizationTurn {
                speaker_id: seg.speaker_id,
                speaker_label: format!("Speaker {}", seg.speaker_id + 1),
                start_secs: seg.start as f64 / TARGET_SAMPLE_RATE as f64,
                end_secs: seg.end as f64 / TARGET_SAMPLE_RATE as f64,
            })
            .collect();

        turns.sort_by(|a, b| {
            a.start_secs
                .partial_cmp(&b.start_secs)
                .unwrap_or(std::cmp::Ordering::Equal)
        });

        let merged = merge_adjacent_turns(turns, 0.25);
        let speakers: HashSet<usize> = merged.iter().map(|t| t.speaker_id).collect();

        Ok(DiarizationOutput {
            turns: merged,
            speaker_count: speakers.len(),
            backend: format!("sortformer-v3 ({})", loaded.backend),
        })
    }

    /// Convenience helper to diarize any WAV file directly.
    pub fn diarize_wav_file(
        &self,
        wav_path: &Path,
        profile: StreamingProfile,
    ) -> Result<DiarizationOutput> {
        let samples = read_wav_as_mono_16k(wav_path)?;
        self.diarize_samples(&samples, profile)
    }
}

/// Merges consecutive turns from the same speaker separated by less than `max_gap_secs`.
pub fn merge_adjacent_turns(
    turns: Vec<DiarizationTurn>,
    max_gap_secs: f64,
) -> Vec<DiarizationTurn> {
    let mut merged: Vec<DiarizationTurn> = Vec::with_capacity(turns.len());
    for turn in turns {
        if let Some(prev) = merged.last_mut() {
            if prev.speaker_id == turn.speaker_id
                && (turn.start_secs - prev.end_secs) <= max_gap_secs
            {
                prev.end_secs = prev.end_secs.max(turn.end_secs);
                continue;
            }
        }
        merged.push(turn);
    }
    merged
}

/// Aligns word-level STT timestamps with Sortformer speaker turns, returning
/// `(speaker_label, start_secs, end_secs, text)` speaker-attributed paragraphs.
pub fn assign_speakers_to_tokens(
    tokens: &[SttTimedToken],
    turns: &[DiarizationTurn],
) -> Vec<(String, f64, f64, String)> {
    if tokens.is_empty() {
        return Vec::new();
    }
    let mut out: Vec<(String, f64, f64, String)> = Vec::new();

    for token in tokens {
        let mid = (token.start as f64 + token.end as f64) * 0.5;
        let speaker = turns
            .iter()
            .find(|t| mid >= t.start_secs && mid <= t.end_secs)
            .or_else(|| {
                turns.iter().min_by(|a, b| {
                    let da = (mid - a.start_secs).abs().min((mid - a.end_secs).abs());
                    let db = (mid - b.start_secs).abs().min((mid - b.end_secs).abs());
                    da.partial_cmp(&db).unwrap_or(std::cmp::Ordering::Equal)
                })
            })
            .map(|t| t.speaker_label.clone())
            .unwrap_or_else(|| "Speaker 1".to_string());

        let word = token.text.trim();
        if word.is_empty() {
            continue;
        }

        if let Some(last) = out.last_mut() {
            if last.0 == speaker {
                if !last.3.is_empty() {
                    last.3.push(' ');
                }
                last.3.push_str(word);
                last.2 = last.2.max(token.end as f64);
                continue;
            }
        }
        out.push((speaker, token.start as f64, token.end as f64, word.to_string()));
    }
    out
}

// MARK: - Lightweight Local Acoustic Voiceprint Extractor & Voice Enrollment

/// Extracts a deterministic, L2-normalized `VOICEPRINT_DIM` (64-D) acoustic speaker
/// embedding from 16kHz mono speech using voiced-frame filterbank spectral statistics
/// (32 mel-spaced Goertzel/DFT band means + 32 band standard deviations).
pub fn extract_acoustic_voiceprint(samples_16k_mono: &[f32]) -> Result<Vec<f32>> {
    const NUM_BANDS: usize = 32;
    const FRAME_LEN: usize = 400; // 25ms @ 16kHz
    const HOP_LEN: usize = 160; // 10ms @ 16kHz

    if samples_16k_mono.len() < FRAME_LEN {
        return Err(anyhow!(
            "Audio too short to extract voiceprint ({} samples)",
            samples_16k_mono.len()
        ));
    }

    // Precompute Hann window and 32 mel-spaced center frequencies between 100 Hz and 7200 Hz.
    let window: Vec<f32> = (0..FRAME_LEN)
        .map(|i| 0.5 * (1.0 - (2.0 * PI * i as f32 / (FRAME_LEN - 1) as f32).cos()))
        .collect();

    let mel_lo = hz_to_mel(100.0);
    let mel_hi = hz_to_mel(7200.0);
    let goertzel_coeffs: Vec<f32> = (0..NUM_BANDS)
        .map(|b| {
            let mel = mel_lo + (mel_hi - mel_lo) * (b as f32 / (NUM_BANDS - 1) as f32);
            let hz = mel_to_hz(mel);
            let omega = 2.0 * PI * hz / TARGET_SAMPLE_RATE as f32;
            2.0 * omega.cos()
        })
        .collect();

    // Compute per-frame RMS to filter out silence (simple adaptive energy VAD).
    let mut frame_starts = Vec::new();
    let mut frame_rms = Vec::new();
    let mut pos = 0usize;
    while pos + FRAME_LEN <= samples_16k_mono.len() {
        let frame = &samples_16k_mono[pos..pos + FRAME_LEN];
        let rms = (frame.iter().map(|&s| s * s).sum::<f32>() / FRAME_LEN as f32).sqrt();
        frame_starts.push(pos);
        frame_rms.push(rms);
        pos += HOP_LEN;
    }

    let max_rms = frame_rms.iter().copied().fold(0.0f32, f32::max);
    let vad_threshold = (max_rms * 0.12).max(0.002);

    let mut band_sum = [0.0f64; NUM_BANDS];
    let mut band_sq_sum = [0.0f64; NUM_BANDS];
    let mut voiced_frames = 0usize;

    let accumulate = |start: usize,
                          sum: &mut [f64; NUM_BANDS],
                          sq_sum: &mut [f64; NUM_BANDS]| {
        let frame = &samples_16k_mono[start..start + FRAME_LEN];
        for (b, &coeff) in goertzel_coeffs.iter().enumerate() {
            let mut s1 = 0.0f32;
            let mut s2 = 0.0f32;
            for (i, &sample) in frame.iter().enumerate() {
                let x = sample * window[i];
                let s0 = x + coeff * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            let power = (s1 * s1 + s2 * s2 - coeff * s1 * s2).max(1e-10);
            let log_e = (power.ln() as f64) * 0.5;
            sum[b] += log_e;
            sq_sum[b] += log_e * log_e;
        }
    };

    for (&start, &rms) in frame_starts.iter().zip(frame_rms.iter()) {
        if rms >= vad_threshold {
            accumulate(start, &mut band_sum, &mut band_sq_sum);
            voiced_frames += 1;
        }
    }

    // If audio was very quiet (e.g. synthetic test), fall back to using all frames.
    if voiced_frames < 5 {
        band_sum = [0.0; NUM_BANDS];
        band_sq_sum = [0.0; NUM_BANDS];
        voiced_frames = 0;
        for &start in &frame_starts {
            accumulate(start, &mut band_sum, &mut band_sq_sum);
            voiced_frames += 1;
        }
    }

    if voiced_frames == 0 {
        return Err(anyhow!("No usable speech frames found for voiceprint"));
    }

    let n = voiced_frames as f64;
    let mut features = Vec::with_capacity(VOICEPRINT_DIM);

    // Mean-normalize band energies across frequency (cepstral mean subtraction analogue)
    // so microphone gain differences cancel out.
    let mut means = [0.0f64; NUM_BANDS];
    let mut global_mean = 0.0f64;
    for b in 0..NUM_BANDS {
        means[b] = band_sum[b] / n;
        global_mean += means[b];
    }
    global_mean /= NUM_BANDS as f64;

    for b in 0..NUM_BANDS {
        features.push((means[b] - global_mean) as f32);
    }
    for b in 0..NUM_BANDS {
        let var = (band_sq_sum[b] / n - means[b] * means[b]).max(0.0);
        features.push(var.sqrt() as f32);
    }

    l2_normalize(&mut features);
    Ok(features)
}

fn hz_to_mel(hz: f32) -> f32 {
    2595.0 * (1.0 + hz / 700.0).log10()
}

fn mel_to_hz(mel: f32) -> f32 {
    700.0 * (10.0f32.powf(mel / 2595.0) - 1.0)
}

pub(crate) fn l2_normalize(vec: &mut [f32]) {
    let norm = vec.iter().map(|&v| v * v).sum::<f32>().sqrt();
    if norm > 1e-8 {
        for v in vec.iter_mut() {
            *v /= norm;
        }
    }
}

/// Computes cosine similarity in `[-1.0, 1.0]` between two speaker embeddings.
pub fn cosine_similarity(a: &[f32], b: &[f32]) -> f32 {
    if a.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let mut dot = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for (&x, &y) in a.iter().zip(b.iter()) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    let denom = na.sqrt() * nb.sqrt();
    if denom > 1e-8 {
        (dot / denom).clamp(-1.0, 1.0)
    } else {
        0.0
    }
}

/// Persisted acoustic voiceprint for a known participant or the local user ("me").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SpeakerVoiceprint {
    pub person_key: String,
    pub display_name: String,
    pub email: Option<String>,
    pub embedding: Vec<f32>,
    pub sample_count: usize,
    pub total_speech_secs: f64,
    pub updated_at: String,
}

/// Sample-weighted mean of the embeddings that share one size, plus which entries went into it.
/// Voiceprints from a different model can't be averaged, so they are left out and must not be
/// counted. `preferred_dim` (the surviving person's own size) wins over the first one found.
pub(crate) fn combine_embeddings(
    entries: &[(&[f32], usize)],
    preferred_dim: Option<usize>,
) -> (Vec<f32>, Vec<bool>) {
    let dim = preferred_dim
        .filter(|&d| d > 0)
        .or_else(|| entries.iter().map(|(e, _)| e.len()).find(|&d| d > 0))
        .unwrap_or(0);
    let used: Vec<bool> = entries
        .iter()
        .map(|(e, _)| dim > 0 && e.len() == dim)
        .collect();
    let mut mean = vec![0.0f32; dim];
    for ((emb, samples), _) in entries.iter().zip(&used).filter(|(_, used)| **used) {
        let weight = (*samples).max(1) as f32;
        for (dst, src) in mean.iter_mut().zip(emb.iter()) {
            *dst += src * weight;
        }
    }
    if dim > 0 {
        l2_normalize(&mut mean);
    }
    (mean, used)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct VoiceprintVaultFile {
    version: u32,
    voiceprints: Vec<SpeakerVoiceprint>,
}

/// Live enrollment state tracked while the user reads the Voice ID prompt.
#[derive(Debug, Clone, Default)]
pub struct VoiceEnrollmentState {
    pub is_recording: bool,
    pub is_saving: bool,
    pub level: f64,
    pub elapsed: f64,
    pub error_message: Option<String>,
}

impl VoiceEnrollmentState {
    pub fn progress(&self) -> f64 {
        (self.elapsed / RECOMMENDED_ENROLLMENT_DURATION_SECS).clamp(0.0, 1.0)
    }

    pub fn can_stop_and_save(&self) -> bool {
        self.elapsed >= MINIMUM_ENROLLMENT_DURATION_SECS
    }
}

struct EnrollmentInner {
    state: VoiceEnrollmentState,
    session: Option<AudioCaptureSession>,
    started_at: Option<Instant>,
}

/// Manages local Voice ID enrollment (`voice.enrollStart` / `voice.enrollSave` / `voice.enrollCancel`),
/// the user's own voice profile, and learned speaker voiceprints stored locally on disk.
#[derive(Debug, Clone)]
pub struct VaultMergeUndoSnapshot {
    pub primary_key: String,
    pub source_keys: Vec<String>,
    pub previous_entries: Vec<SpeakerVoiceprint>,
    pub had_primary_before: bool,
    pub post_merge_primary: SpeakerVoiceprint,
}

#[derive(Clone)]
pub struct VoiceEnrollmentManager {
    profile_dir: PathBuf,
    inner: Arc<Mutex<EnrollmentInner>>,
    vault_lock: Arc<Mutex<()>>,
}

impl VoiceEnrollmentManager {
    pub fn new(profile_dir: PathBuf) -> Self {
        Self {
            profile_dir,
            inner: Arc::new(Mutex::new(EnrollmentInner {
                state: VoiceEnrollmentState::default(),
                session: None,
                started_at: None,
            })),
            vault_lock: Arc::new(Mutex::new(())),
        }
    }

    fn self_profile_path(&self) -> PathBuf {
        self.profile_dir.join("self_voice_profile.json")
    }

    fn vault_path(&self) -> PathBuf {
        self.profile_dir.join("voiceprints.json")
    }

    pub fn has_self_profile(&self) -> bool {
        self.load_self_profile().is_some()
    }

    pub fn load_self_profile(&self) -> Option<SpeakerVoiceprint> {
        let data = std::fs::read_to_string(self.self_profile_path()).ok()?;
        serde_json::from_str(&data).ok()
    }

    fn load_vault(&self) -> (Vec<SpeakerVoiceprint>, bool) {
        let path = self.vault_path();
        if !path.exists() {
            return (Vec::new(), false);
        }
        match std::fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<VoiceprintVaultFile>(&s).ok())
        {
            Some(file) => (file.voiceprints, false),
            None => (Vec::new(), true),
        }
    }

    fn save_vault(&self, voiceprints: &[SpeakerVoiceprint]) -> Result<()> {
        use std::os::windows::ffi::OsStrExt;
        use windows::core::PCWSTR;
        use windows::Win32::Storage::FileSystem::{
            MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
        };

        std::fs::create_dir_all(&self.profile_dir)?;
        let payload = VoiceprintVaultFile {
            version: 1,
            voiceprints: voiceprints.to_vec(),
        };
        let json = serde_json::to_string_pretty(&payload)?;
        let tmp = self.profile_dir.join("voiceprints.json.tmp");
        std::fs::write(&tmp, json)?;
        let dest = self.vault_path();
        let tmp_w: Vec<u16> = tmp
            .as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let dest_w: Vec<u16> = dest
            .as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let moved = unsafe {
            MoveFileExW(
                PCWSTR(tmp_w.as_ptr()),
                PCWSTR(dest_w.as_ptr()),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        };
        if let Err(err) = moved {
            let _ = std::fs::remove_file(&tmp);
            return Err(anyhow!(
                "Failed to atomically replace {}: {err}",
                dest.display()
            ));
        }
        Ok(())
    }

    /// Starts capturing microphone audio for Voice ID enrollment (`>= 10s` required).
    pub fn start_enrollment(&self, device_uid: Option<String>) -> Result<()> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| anyhow!("VoiceEnrollmentManager mutex poisoned"))?;
        if guard.state.is_recording || guard.state.is_saving {
            return Ok(());
        }

        let config = CaptureConfig {
            device_uid,
            save_wav_path: None,
            level_push_hz: 15,
            max_duration_secs: Some(60.0),
        };
        let session = AudioCaptureSession::start(config, None, None)?;
        guard.session = Some(session);
        guard.started_at = Some(Instant::now());
        guard.state = VoiceEnrollmentState {
            is_recording: true,
            is_saving: false,
            level: 0.0,
            elapsed: 0.0,
            error_message: None,
        };
        Ok(())
    }

    /// Stops enrollment recording, validates `duration >= 10s`, extracts the user's voiceprint,
    /// and persists it locally.
    pub fn stop_and_save_enrollment(&self) -> Result<SpeakerVoiceprint> {
        let (session, elapsed) = {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| anyhow!("VoiceEnrollmentManager mutex poisoned"))?;
            if !guard.state.is_recording {
                return Err(anyhow!("Voice enrollment is not currently recording."));
            }
            let elapsed = guard
                .started_at
                .map(|t| t.elapsed().as_secs_f64())
                .unwrap_or(guard.state.elapsed);
            if elapsed < MINIMUM_ENROLLMENT_DURATION_SECS {
                let msg = "Keep speaking until the ring reaches the first mark (10 seconds).";
                guard.state.error_message = Some(msg.to_string());
                return Err(anyhow!("{msg}"));
            }
            guard.state.is_recording = false;
            guard.state.is_saving = true;
            guard.state.elapsed = elapsed;
            (guard.session.take(), elapsed)
        };

        let result = (|| -> Result<SpeakerVoiceprint> {
            let session = session.ok_or_else(|| anyhow!("No active enrollment capture session"))?;
            let output = session.stop()?;
            if output.duration_secs < MINIMUM_ENROLLMENT_DURATION_SECS - 0.5 {
                return Err(anyhow!(
                    "Captured audio was too short ({:.1}s). Record at least 10 seconds.",
                    output.duration_secs
                ));
            }
            self.save_self_profile_from_samples(&output.samples_16k)
        })();

        if let Ok(mut guard) = self.inner.lock() {
            guard.state.is_saving = false;
            guard.state.level = 0.0;
            guard.started_at = None;
            match &result {
                Ok(_) => {
                    guard.state.elapsed = elapsed.max(MINIMUM_ENROLLMENT_DURATION_SECS);
                    guard.state.error_message = None;
                }
                Err(err) => {
                    guard.state.error_message = Some(err.to_string());
                }
            }
        }

        result
    }

    /// Persists the local user's self Voice ID profile directly from 16kHz mono samples.
    pub fn save_self_profile_from_samples(&self, samples_16k: &[f32]) -> Result<SpeakerVoiceprint> {
        let duration = samples_16k.len() as f64 / TARGET_SAMPLE_RATE as f64;
        if duration < MINIMUM_ENROLLMENT_DURATION_SECS - 0.5 {
            return Err(anyhow!(
                "Voice profile needs at least {MINIMUM_ENROLLMENT_DURATION_SECS:.0} seconds of audio."
            ));
        }
        let embedding = extract_acoustic_voiceprint(samples_16k)?;
        let profile = SpeakerVoiceprint {
            person_key: "self".to_string(),
            display_name: "Me".to_string(),
            email: None,
            embedding,
            sample_count: 1,
            total_speech_secs: duration,
            updated_at: Utc::now().to_rfc3339(),
        };
        std::fs::create_dir_all(&self.profile_dir)?;
        let json = serde_json::to_string_pretty(&profile)?;
        let tmp = self.profile_dir.join("self_voice_profile.json.tmp");
        std::fs::write(&tmp, json)?;
        let dest = self.self_profile_path();
        if dest.exists() {
            let _ = std::fs::remove_file(&dest);
        }
        std::fs::rename(&tmp, &dest)?;
        Ok(profile)
    }

    /// Cancels any active enrollment capture without saving.
    pub fn cancel_enrollment(&self) {
        let session = {
            let Ok(mut guard) = self.inner.lock() else {
                return;
            };
            guard.state.is_recording = false;
            guard.state.is_saving = false;
            guard.state.level = 0.0;
            guard.state.elapsed = 0.0;
            guard.started_at = None;
            guard.session.take()
        };
        if let Some(s) = session {
            s.cancel();
        }
    }

    /// Deletes the user's enrolled Voice ID profile.
    pub fn delete_self_profile(&self) -> Result<()> {
        let path = self.self_profile_path();
        if path.exists() {
            std::fs::remove_file(&path)
                .with_context(|| format!("Failed to delete {}", path.display()))?;
        }
        Ok(())
    }

    /// Learns or updates a participant's speaker voiceprint centroid from 16kHz mono speech.
    pub fn learn_speaker_voiceprint(
        &self,
        person_key: &str,
        display_name: &str,
        email: Option<&str>,
        samples_16k: &[f32],
    ) -> Result<SpeakerVoiceprint> {
        let _vault_guard = self
            .vault_lock
            .lock()
            .map_err(|_| anyhow!("VoiceEnrollmentManager vault mutex poisoned"))?;
        let embedding = extract_acoustic_voiceprint(samples_16k)?;
        let speech_secs = samples_16k.len() as f64 / TARGET_SAMPLE_RATE as f64;
        let (mut list, is_corrupt) = self.load_vault();
        if is_corrupt {
            warn!("Overwriting corrupt local voiceprints vault on explicit learn");
        }

        let key = person_key.trim().to_ascii_lowercase();
        let now = Utc::now().to_rfc3339();

        let updated = if let Some(existing) = list.iter_mut().find(|v| v.person_key == key) {
            // Running weighted centroid update, re-normalized to unit L2 length.
            let old_w = existing.sample_count as f32;
            for (dst, &src) in existing.embedding.iter_mut().zip(embedding.iter()) {
                *dst = (*dst * old_w + src) / (old_w + 1.0);
            }
            l2_normalize(&mut existing.embedding);
            existing.sample_count += 1;
            existing.total_speech_secs += speech_secs;
            existing.display_name = display_name.to_string();
            if email.is_some() {
                existing.email = email.map(|s| s.to_string());
            }
            existing.updated_at = now;
            existing.clone()
        } else {
            let vp = SpeakerVoiceprint {
                person_key: key,
                display_name: display_name.to_string(),
                email: email.map(|s| s.to_string()),
                embedding,
                sample_count: 1,
                total_speech_secs: speech_secs,
                updated_at: now,
            };
            list.push(vp.clone());
            vp
        };

        self.save_vault(&list)?;
        Ok(updated)
    }

    /// Matches a speech snippet against the enrolled self profile and learned speaker vault.
    /// Returns `Some((person_key, display_name, similarity))` if the best match meets `threshold`.
    pub fn match_speaker(
        &self,
        samples_16k: &[f32],
        threshold: f32,
    ) -> Option<(String, String, f32)> {
        let query = extract_acoustic_voiceprint(samples_16k).ok()?;
        let mut best: Option<(String, String, f32)> = None;

        let mut consider = |vp: &SpeakerVoiceprint| {
            let sim = cosine_similarity(&query, &vp.embedding);
            if sim >= threshold {
                if best.as_ref().map(|b| sim > b.2).unwrap_or(true) {
                    best = Some((vp.person_key.clone(), vp.display_name.clone(), sim));
                }
            }
        };

        if let Some(self_vp) = self.load_self_profile() {
            consider(&self_vp);
        }
        let (vault, _) = self.load_vault();
        for vp in &vault {
            consider(vp);
        }
        best
    }

    /// Removes all learned participant voiceprints (`voice.resetVoiceprints`).
    pub fn clear_voiceprints(&self) -> Result<()> {
        let _vault_guard = self
            .vault_lock
            .lock()
            .map_err(|_| anyhow!("VoiceEnrollmentManager vault mutex poisoned"))?;
        let path = self.vault_path();
        if path.exists() {
            std::fs::remove_file(&path)
                .with_context(|| format!("Failed to delete {}", path.display()))?;
        }
        Ok(())
    }

    fn key_variants(raw: &str) -> HashSet<String> {
        crate::person_merges::person_key_variants(raw)
            .into_iter()
            .collect()
    }

    fn matches_any_variant(vp: &SpeakerVoiceprint, variants: &HashSet<String>) -> bool {
        crate::person_merges::voiceprint_belongs_to(
            &vp.person_key,
            vp.email.as_deref(),
            &vp.display_name,
            variants,
        )
    }

    /// Acquires exclusive ownership of the local voiceprint vault across multi-store transactions.
    pub fn lock_vault_exclusive(&self) -> Result<VaultExclusiveGuard<'_>> {
        let lock = self
            .vault_lock
            .lock()
            .map_err(|_| anyhow!("VoiceEnrollmentManager vault mutex poisoned"))?;
        Ok(VaultExclusiveGuard {
            mgr: self,
            _lock: lock,
        })
    }

    /// Merges any learned speaker voiceprints belonging to `primary_key` or `source_keys`
    /// into a single canonical voiceprint under `primary_key`. Returns `Some(snapshot)`
    /// for reversible undo if any voiceprint changed, or `None` if no matching voiceprints exist.
    pub fn merge_voiceprints(
        &self,
        primary_key: &str,
        source_keys: &[String],
        display_name: Option<&str>,
    ) -> Result<Option<VaultMergeUndoSnapshot>> {
        self.lock_vault_exclusive()?
            .merge_voiceprints(primary_key, source_keys, display_name)
    }

    fn merge_voiceprints_locked(
        &self,
        primary_key: &str,
        source_keys: &[String],
        display_name: Option<&str>,
    ) -> Result<Option<VaultMergeUndoSnapshot>> {
        let norm_primary = primary_key.trim().to_ascii_lowercase();
        if norm_primary.is_empty() {
            return Ok(None);
        }
        let (vault, is_corrupt) = self.load_vault();
        if is_corrupt {
            return Err(anyhow!("Voiceprint vault is unreadable"));
        }
        if vault.is_empty() {
            return Ok(None);
        }

        let primary_vars = Self::key_variants(&norm_primary);
        let mut source_vars = HashSet::new();
        let mut clean_sources = Vec::new();
        for s in source_keys {
            let sn = s.trim().to_ascii_lowercase();
            if !sn.is_empty() && sn != norm_primary {
                clean_sources.push(sn.clone());
                source_vars.extend(Self::key_variants(&sn));
            }
        }
        if source_vars.is_empty() {
            return Ok(None);
        }

        let mut matched: Vec<SpeakerVoiceprint> = Vec::new();
        let mut untouched: Vec<SpeakerVoiceprint> = Vec::with_capacity(vault.len());
        let mut had_primary_before = false;
        let mut had_source_match = false;
        for vp in vault {
            let is_primary = Self::matches_any_variant(&vp, &primary_vars);
            let is_source = Self::matches_any_variant(&vp, &source_vars);
            if is_primary || is_source {
                if is_primary {
                    had_primary_before = true;
                }
                if is_source {
                    had_source_match = true;
                }
                matched.push(vp);
            } else {
                untouched.push(vp);
            }
        }

        if matched.is_empty()
            || (!had_source_match && matched.len() == 1 && matched[0].person_key == norm_primary)
        {
            return Ok(None);
        }

        matched.sort_by(|a, b| a.person_key.cmp(&b.person_key));
        let primary_before = matched
            .iter()
            .find(|v| v.person_key == norm_primary)
            .or_else(|| matched.iter().find(|v| Self::matches_any_variant(v, &primary_vars)));
        let (combined_emb, used) = combine_embeddings(
            &matched
                .iter()
                .map(|v| (v.embedding.as_slice(), v.sample_count))
                .collect::<Vec<_>>(),
            primary_before.map(|v| v.embedding.len()),
        );
        let (total_samples, total_secs) = matched
            .iter()
            .zip(&used)
            .filter(|(_, used)| **used)
            .fold((0usize, 0.0f64), |(n, secs), (v, _)| {
                (n.saturating_add(v.sample_count), secs + v.total_speech_secs)
            });
        let chosen_name = display_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| primary_before.map(|v| v.display_name.clone()))
            .or_else(|| {
                matched
                    .iter()
                    .find(|v| !v.display_name.trim().is_empty())
                    .map(|v| v.display_name.clone())
            })
            .unwrap_or_else(|| norm_primary.clone());
        let chosen_email = if norm_primary.contains('@') && !norm_primary.starts_with("name:") {
            Some(norm_primary.clone())
        } else {
            primary_before
                .and_then(|v| v.email.clone())
                .or_else(|| matched.iter().find_map(|v| v.email.clone()))
        };

        let merged_vp = SpeakerVoiceprint {
            person_key: norm_primary.clone(),
            display_name: chosen_name,
            email: chosen_email,
            embedding: combined_emb,
            sample_count: total_samples.max(1),
            total_speech_secs: total_secs,
            updated_at: Utc::now().to_rfc3339(),
        };

        let mut next_vault = untouched;
        next_vault.push(merged_vp.clone());
        self.save_vault(&next_vault)?;

        Ok(Some(VaultMergeUndoSnapshot {
            primary_key: norm_primary,
            source_keys: clean_sources,
            previous_entries: matched,
            had_primary_before,
            post_merge_primary: merged_vp,
        }))
    }

    fn can_restore_snapshot_in_vault(
        vault: &[SpeakerVoiceprint],
        snap: &VaultMergeUndoSnapshot,
    ) -> bool {
        let source_vars: HashSet<String> = snap
            .source_keys
            .iter()
            .flat_map(|s| Self::key_variants(s))
            .collect();
        let primary_vars = Self::key_variants(&snap.primary_key);
        let mut found_primary = false;
        for vp in vault {
            if Self::matches_any_variant(vp, &source_vars)
                && !Self::matches_any_variant(vp, &primary_vars)
            {
                return false;
            }
            // Something learned since the merge took back a key that undo has to restore.
            if vp.person_key != snap.primary_key
                && snap.previous_entries.iter().any(|prev| prev.person_key == vp.person_key)
            {
                return false;
            }
            if vp.person_key == snap.primary_key {
                if vp != &snap.post_merge_primary {
                    return false;
                }
                found_primary = true;
            }
        }
        found_primary
    }

    /// Whether `vp` is one of the exact entries `snap` covers. Never by name or email: undo must
    /// not remove somebody else who happens to share one.
    fn is_snapshot_entry(snap: &VaultMergeUndoSnapshot, vp: &SpeakerVoiceprint) -> bool {
        vp.person_key == snap.primary_key
            || snap.previous_entries.iter().any(|prev| prev.person_key == vp.person_key)
    }

    pub fn can_restore_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> bool {
        let Ok(guard) = self.lock_vault_exclusive() else {
            return false;
        };
        guard.can_restore_merge_snapshot(snap)
    }

    /// Restores `voiceprints.json` back to `snap.previous_entries` if nothing modified
    /// the merged voiceprint since `merge_voiceprints` ran. Returns `Ok(false)` if refused.
    pub fn restore_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> Result<bool> {
        self.lock_vault_exclusive()?.restore_merge_snapshot(snap)
    }

    fn restore_merge_snapshot_locked(&self, snap: &VaultMergeUndoSnapshot) -> Result<bool> {
        let (vault, is_corrupt) = self.load_vault();
        if is_corrupt || !Self::can_restore_snapshot_in_vault(&vault, snap) {
            return Ok(false);
        }
        let mut rebuilt: Vec<SpeakerVoiceprint> = vault
            .into_iter()
            .filter(|vp| !Self::is_snapshot_entry(snap, vp))
            .collect();
        rebuilt.extend(snap.previous_entries.iter().cloned());
        self.save_vault(&rebuilt)?;
        Ok(true)
    }

    /// Re-applies `snap.post_merge_primary` if an atomic undo restored the vault but
    /// SQLite failed to commit afterward.
    pub fn reapply_post_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> Result<()> {
        self.lock_vault_exclusive()?
            .reapply_post_merge_snapshot(snap)
    }

    fn reapply_post_merge_snapshot_locked(&self, snap: &VaultMergeUndoSnapshot) -> Result<()> {
        let (vault, is_corrupt) = self.load_vault();
        if is_corrupt {
            return Err(anyhow!("Voiceprint vault is unreadable"));
        }
        let mut rebuilt: Vec<SpeakerVoiceprint> = vault
            .into_iter()
            .filter(|vp| !Self::is_snapshot_entry(snap, vp))
            .collect();
        rebuilt.push(snap.post_merge_primary.clone());
        self.save_vault(&rebuilt)?;
        Ok(())
    }

    /// Builds the `VoiceProfileStatusDTO` matching `WebUIBridge+Models.swift` & `WebUI/src/bridge.ts`.
    pub fn status(
        &self,
        learning_enabled: bool,
        save_audio_enabled: bool,
        speaker_model_ready: bool,
        selected_input_device_available: bool,
    ) -> VoiceProfileStatusDTO {
        let live = self
            .inner
            .lock()
            .map(|mut g| {
                if g.state.is_recording {
                    if let Some(started) = g.started_at {
                        g.state.elapsed = started.elapsed().as_secs_f64();
                    }
                    if let Some(ref session) = g.session {
                        g.state.level = session.current_level().level;
                    }
                }
                g.state.clone()
            })
            .unwrap_or_default();

        let (vault, is_vault_corrupt) = self.load_vault();

        VoiceProfileStatusDTO {
            has_voice_profile: self.has_self_profile(),
            is_recording: live.is_recording,
            is_saving: live.is_saving,
            level: live.level,
            elapsed: live.elapsed,
            progress: live.progress(),
            can_stop_and_save: live.can_stop_and_save(),
            minimum_duration: MINIMUM_ENROLLMENT_DURATION_SECS,
            error_message: live.error_message,
            voiceprint_count: vault.len(),
            is_vault_corrupt,
            learning_enabled,
            save_audio_enabled,
            speaker_model_ready,
            selected_input_device_available,
        }
    }
}

/// Exclusive vault lock guard keeping `voiceprints.json` locked across SQLite transactions.
pub struct VaultExclusiveGuard<'a> {
    mgr: &'a VoiceEnrollmentManager,
    _lock: std::sync::MutexGuard<'a, ()>,
}

impl VaultExclusiveGuard<'_> {
    pub fn merge_voiceprints(
        &self,
        primary_key: &str,
        source_keys: &[String],
        display_name: Option<&str>,
    ) -> Result<Option<VaultMergeUndoSnapshot>> {
        self.mgr
            .merge_voiceprints_locked(primary_key, source_keys, display_name)
    }

    pub fn can_restore_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> bool {
        let (vault, is_corrupt) = self.mgr.load_vault();
        !is_corrupt && VoiceEnrollmentManager::can_restore_snapshot_in_vault(&vault, snap)
    }

    pub fn restore_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> Result<bool> {
        self.mgr.restore_merge_snapshot_locked(snap)
    }

    pub fn reapply_post_merge_snapshot(&self, snap: &VaultMergeUndoSnapshot) -> Result<()> {
        self.mgr.reapply_post_merge_snapshot_locked(snap)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_voice(base_hz: f32, secs: f32) -> Vec<f32> {
        let n = (TARGET_SAMPLE_RATE as f32 * secs) as usize;
        (0..n)
            .map(|i| {
                let t = i as f32 / TARGET_SAMPLE_RATE as f32;
                let f1 = (2.0 * PI * base_hz * t).sin();
                let f2 = 0.5 * (2.0 * PI * base_hz * 2.0 * t).sin();
                let f3 = 0.25 * (2.0 * PI * base_hz * 3.0 * t).sin();
                (f1 + f2 + f3) * 0.25
            })
            .collect()
    }

    #[test]
    fn acoustic_voiceprint_distinguishes_different_voices() {
        let alice_a = synthetic_voice(185.0, 2.0);
        let alice_b = synthetic_voice(188.0, 2.0);
        let bob = synthetic_voice(640.0, 2.0);

        let emb_a = extract_acoustic_voiceprint(&alice_a).unwrap();
        let emb_b = extract_acoustic_voiceprint(&alice_b).unwrap();
        let emb_bob = extract_acoustic_voiceprint(&bob).unwrap();

        assert_eq!(emb_a.len(), VOICEPRINT_DIM);
        let same_sim = cosine_similarity(&emb_a, &emb_b);
        let diff_sim = cosine_similarity(&emb_a, &emb_bob);
        assert!(
            same_sim > diff_sim + 0.15,
            "expected same-speaker similarity ({same_sim}) > different ({diff_sim})"
        );
    }

    #[test]
    fn voice_enrollment_manager_enforces_duration_and_persists_voiceprints() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = VoiceEnrollmentManager::new(dir.path().to_path_buf());

        // Too short (<10s) must fail.
        let short = synthetic_voice(210.0, 3.0);
        assert!(mgr.save_self_profile_from_samples(&short).is_err());

        // >=10s succeeds and persists.
        let full = synthetic_voice(210.0, 10.5);
        mgr.save_self_profile_from_samples(&full).unwrap();
        assert!(mgr.has_self_profile());

        // Learn & match another speaker.
        let bob = synthetic_voice(520.0, 4.0);
        mgr.learn_speaker_voiceprint("bob@acme.com", "Bob", Some("bob@acme.com"), &bob)
            .unwrap();
        let matched = mgr.match_speaker(&bob, 0.7).unwrap();
        assert_eq!(matched.0, "bob@acme.com");
        assert_eq!(matched.1, "Bob");

        let status = mgr.status(true, true, false, true);
        assert!(status.has_voice_profile);
        assert_eq!(status.voiceprint_count, 1);
        assert!(!status.is_vault_corrupt);

        mgr.clear_voiceprints().unwrap();
        mgr.delete_self_profile().unwrap();
        assert!(!mgr.has_self_profile());
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 0);
    }

    #[test]
    fn assign_speakers_groups_tokens_by_diarization_turns() {
        let turns = vec![
            DiarizationTurn {
                speaker_id: 0,
                speaker_label: "Speaker 1".into(),
                start_secs: 0.0,
                end_secs: 2.0,
            },
            DiarizationTurn {
                speaker_id: 1,
                speaker_label: "Speaker 2".into(),
                start_secs: 2.0,
                end_secs: 4.0,
            },
        ];
        let tokens = vec![
            SttTimedToken { text: "Hello".into(), start: 0.2, end: 0.5 },
            SttTimedToken { text: "team".into(), start: 0.6, end: 1.0 },
            SttTimedToken { text: "Hi".into(), start: 2.2, end: 2.5 },
        ];
        let grouped = assign_speakers_to_tokens(&tokens, &turns);
        assert_eq!(grouped.len(), 2);
        assert_eq!(grouped[0].0, "Speaker 1");
        assert_eq!(grouped[0].3, "Hello team");
        assert_eq!(grouped[1].0, "Speaker 2");
        assert_eq!(grouped[1].3, "Hi");
    }

    #[test]
    fn undo_leaves_an_unrelated_person_with_the_same_name_alone() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = VoiceEnrollmentManager::new(dir.path().to_path_buf());
        let vp = |key: &str, email: Option<&str>| SpeakerVoiceprint {
            person_key: key.into(),
            display_name: "Alex".into(),
            email: email.map(str::to_string),
            embedding: vec![1.0, 0.0],
            sample_count: 1,
            total_speech_secs: 3.0,
            updated_at: "2026-12-01T00:00:00Z".into(),
        };
        let before = vec![
            vp("legacy-17", None),
            vp("alex@work.com", Some("alex@work.com")),
            vp("name:alex", Some("alex@home.com")),
        ];
        mgr.save_vault(&before).unwrap();
        let snap = mgr
            .merge_voiceprints("alex@work.com", &["alex@home.com".into()], None)
            .unwrap()
            .unwrap();
        assert_eq!(snap.previous_entries.len(), 2);
        assert!(mgr.restore_merge_snapshot(&snap).unwrap());
        let mut keys: Vec<String> =
            mgr.load_vault().0.into_iter().map(|v| v.person_key).collect();
        keys.sort();
        assert_eq!(keys, ["alex@work.com", "legacy-17", "name:alex"]);
        mgr.reapply_post_merge_snapshot(&snap).unwrap();
        assert!(mgr.load_vault().0.iter().any(|v| v.person_key == "legacy-17"));
    }

    #[test]
    fn combining_skips_embeddings_of_another_size() {
        let (a, b, old) = (vec![1.0f32, 0.0], vec![0.0f32, 1.0], vec![1.0f32; 3]);
        let entries = [(old.as_slice(), 9), (a.as_slice(), 1), (b.as_slice(), 1)];
        let (mean, used) = combine_embeddings(&entries, Some(2));
        assert_eq!(used, vec![false, true, true]);
        assert!((mean[0] - mean[1]).abs() < 1e-6 && mean.len() == 2);
        // Without a known primary size the first usable embedding decides.
        assert_eq!(combine_embeddings(&entries, None).1, vec![true, false, false]);
        assert_eq!(combine_embeddings(&[(&[], 4)], Some(0)), (vec![], vec![false]));
    }

    #[test]
    fn merge_and_restore_voiceprints_checks_drift_before_undo() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = VoiceEnrollmentManager::new(dir.path().to_path_buf());
        let alice_work = synthetic_voice(190.0, 3.0);
        let alice_personal = synthetic_voice(195.0, 3.0);

        mgr.learn_speaker_voiceprint("alice@work.com", "Alice", Some("alice@work.com"), &alice_work)
            .unwrap();
        mgr.learn_speaker_voiceprint("alice@gmail.com", "Alice G", Some("alice@gmail.com"), &alice_personal)
            .unwrap();

        let snap = mgr
            .merge_voiceprints(
                "alice@work.com",
                &["alice@gmail.com".to_string()],
                Some("Alice Smith"),
            )
            .unwrap()
            .expect("expected voiceprint merge snapshot");
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 1);
        assert!(mgr.can_restore_merge_snapshot(&snap));

        // Undo restores both exact voiceprints.
        assert!(mgr.restore_merge_snapshot(&snap).unwrap());
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 2);

        // Merge again, then mutate the primary voiceprint -> undo must refuse without corrupting!
        let snap2 = mgr
            .merge_voiceprints(
                "alice@work.com",
                &["alice@gmail.com".to_string()],
                Some("Alice Smith"),
            )
            .unwrap()
            .unwrap();
        mgr.learn_speaker_voiceprint("alice@work.com", "Alice Smith", Some("alice@work.com"), &alice_work)
            .unwrap();
        assert!(!mgr.can_restore_merge_snapshot(&snap2));
        assert!(!mgr.restore_merge_snapshot(&snap2).unwrap());
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 1);
    }

    #[test]
    fn save_vault_atomically_replaces_existing_file_and_keeps_original_on_move_error() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = VoiceEnrollmentManager::new(dir.path().to_path_buf());
        let bob = synthetic_voice(510.0, 2.0);
        mgr.learn_speaker_voiceprint("bob@acme.com", "Bob", Some("bob@acme.com"), &bob)
            .unwrap();
        let alice = synthetic_voice(210.0, 2.0);
        mgr.learn_speaker_voiceprint("alice@acme.com", "Alice", Some("alice@acme.com"), &alice)
            .unwrap();
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 2);
        assert!(!dir.path().join("voiceprints.json.tmp").exists());

        // Exclusive guard keeps vault lock held cleanly through merge and undo restore.
        let snap = {
            let guard = mgr.lock_vault_exclusive().unwrap();
            let s = guard
                .merge_voiceprints("alice@acme.com", &["bob@acme.com".into()], Some("Team"))
                .unwrap()
                .unwrap();
            assert!(guard.can_restore_merge_snapshot(&s));
            assert!(guard.restore_merge_snapshot(&s).unwrap());
            s
        };
        assert_eq!(snap.previous_entries.len(), 2);
        assert_eq!(mgr.status(true, true, false, true).voiceprint_count, 2);

        // When replacement fails (destination is a directory), MoveFileExW fails without orphan .tmp.
        let bad_dir = tempfile::tempdir().unwrap();
        let bad_mgr = VoiceEnrollmentManager::new(bad_dir.path().to_path_buf());
        std::fs::create_dir_all(bad_dir.path().join("voiceprints.json")).unwrap();
        assert!(bad_mgr.save_vault(&[]).is_err());
        assert!(!bad_dir.path().join("voiceprints.json.tmp").exists());
    }
}
