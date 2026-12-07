//! Thread-safe local ONNX speech-to-text engine backed by `parakeet-rs`
//! (`ParakeetTDT`, `ParakeetUnified`, `Nemotron`, `CohereASR`) with DirectML GPU
//! acceleration and automatic CPU fallback.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use anyhow::{Context, Result, anyhow};
use parakeet_rs::{
    CohereASR, ExecutionConfig, ExecutionProvider, Nemotron, NemotronMode, ParakeetTDT,
    ParakeetUnified, TimestampMode, Transcriber,
};
use serde::{Deserialize, Serialize};
use tracing::{info, warn};

use crate::audio::{TARGET_SAMPLE_RATE, read_wav_as_mono_16k};
use crate::models::catalog::{
    SttEngineKind, dictation_model_spec, is_dictation_model_downloaded, model_dir_for,
};

static ORT_ENV: OnceLock<std::result::Result<parakeet_rs::ort::environment::Environment, String>> =
    OnceLock::new();

/// Returns a clone of the process-wide shared ONNX Runtime environment.
///
/// `parakeet-rs 0.4.4` requires an explicit `ort::environment::Environment` attached
/// via `ExecutionConfig::new().with_environment(env)` for every ONNX Runtime session.
pub fn shared_ort_environment() -> Result<parakeet_rs::ort::environment::Environment> {
    let res = ORT_ENV.get_or_init(|| {
        parakeet_rs::ort::init()
            .build()
            .map_err(|e| format!("Failed to initialize ONNX Runtime environment: {e}"))
    });
    match res {
        Ok(env) => Ok(env.clone()),
        Err(msg) => Err(anyhow!("{msg}")),
    }
}

/// Active hardware execution provider selected for a loaded model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ExecutionBackend {
    DirectML,
    Vulkan,
    Cpu,
}

impl std::fmt::Display for ExecutionBackend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::DirectML => write!(f, "DirectML"),
            Self::Vulkan => write!(f, "Vulkan"),
            Self::Cpu => write!(f, "CPU"),
        }
    }
}

/// Word/token timestamp emitted by the local STT engine.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SttTimedToken {
    pub text: String,
    pub start: f32,
    pub end: f32,
}

/// Standardized transcription result returned for both dictation and meeting pipelines.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptionOutput {
    pub text: String,
    pub tokens: Vec<SttTimedToken>,
    pub duration_seconds: f64,
    pub backend: String,
    pub model_id: String,
    pub execution_backend: ExecutionBackend,
}

/// Builds an ONNX `ExecutionConfig` for the requested execution provider with a shared environment.
pub(crate) fn build_execution_config(provider: ExecutionProvider) -> Result<ExecutionConfig> {
    let env = shared_ort_environment()?;
    let threads = std::thread::available_parallelism()
        .map(|n| n.get().clamp(2, 8))
        .unwrap_or(4);
    Ok(ExecutionConfig::new()
        .with_environment(env)
        .with_execution_provider(provider)
        .with_intra_threads(threads)
        .with_inter_threads(1))
}

/// Attempts to load an ONNX model on `ExecutionProvider::DirectML` first and
/// automatically falls back to `ExecutionProvider::Cpu` if DirectML initialization fails.
pub(crate) fn load_with_directml_fallback<T, E, F>(
    label: &str,
    mut loader: F,
) -> Result<(T, ExecutionBackend)>
where
    E: std::fmt::Display,
    F: FnMut(ExecutionConfig) -> std::result::Result<T, E>,
{
    let dml_cfg = build_execution_config(ExecutionProvider::DirectML)?;
    match loader(dml_cfg) {
        Ok(model) => {
            info!(model = %label, backend = "DirectML", "Loaded ONNX model");
            Ok((model, ExecutionBackend::DirectML))
        }
        Err(dml_err) => {
            warn!(
                model = %label,
                error = %dml_err,
                "DirectML session creation failed; falling back to CPU execution provider"
            );
            let cpu_cfg = build_execution_config(ExecutionProvider::Cpu)?;
            let model = loader(cpu_cfg).map_err(|cpu_err| {
                anyhow!(
                    "Failed to load {label} on DirectML ({dml_err}) and CPU ({cpu_err})"
                )
            })?;
            info!(model = %label, backend = "CPU", "Loaded ONNX model on CPU fallback");
            Ok((model, ExecutionBackend::Cpu))
        }
    }
}

enum LoadedSttModel {
    ParakeetTdt(ParakeetTDT),
    ParakeetUnified(ParakeetUnified),
    Nemotron(Nemotron),
    Cohere(CohereASR),
    Cohere2(crate::models::transcribe_ffi::Cohere2Model),
}

struct CachedSttSlot {
    model_id: String,
    backend: ExecutionBackend,
    model: LoadedSttModel,
}

/// Thread-safe local ONNX speech-to-text engine with single-active-model caching.
#[derive(Clone)]
pub struct LocalSttEngine {
    models_root: PathBuf,
    slot: Arc<Mutex<Option<CachedSttSlot>>>,
}

impl LocalSttEngine {
    pub fn new(models_root: PathBuf) -> Self {
        Self {
            models_root,
            slot: Arc::new(Mutex::new(None)),
        }
    }

    pub fn models_root(&self) -> &Path {
        &self.models_root
    }

    /// Returns the ID of the currently loaded model, if any.
    pub fn loaded_model_id(&self) -> Option<String> {
        self.slot
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|s| s.model_id.clone()))
    }

    pub fn is_loaded(&self, model_id: &str) -> bool {
        self.loaded_model_id().as_deref() == Some(model_id)
    }

    pub fn active_backend(&self) -> Option<ExecutionBackend> {
        self.slot
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|s| s.backend))
    }

    /// Unloads any currently loaded model to release GPU/CPU memory.
    pub fn unload(&self) {
        if let Ok(mut guard) = self.slot.lock() {
            *guard = None;
        }
    }

    /// Unloads the cached model only if it matches `model_id`.
    pub fn unload_if(&self, model_id: &str) {
        if let Ok(mut guard) = self.slot.lock() {
            if guard.as_ref().map(|s| s.model_id.as_str()) == Some(model_id) {
                *guard = None;
            }
        }
    }

    /// Loads `model_id` into memory (if not already cached), preferring DirectML with CPU fallback.
    pub fn preload(&self, model_id: &str) -> Result<ExecutionBackend> {
        let mut guard = self
            .slot
            .lock()
            .map_err(|_| anyhow!("STT engine mutex poisoned"))?;
        if let Some(ref existing) = *guard {
            if existing.model_id == model_id {
                return Ok(existing.backend);
            }
        }
        // Release previous model before allocating new ONNX sessions to avoid peak RAM spikes.
        *guard = None;
        let loaded = load_model_slot(&self.models_root, model_id)?;
        let backend = loaded.backend;
        *guard = Some(loaded);
        Ok(backend)
    }

    /// Transcribes a WAV file of any sample rate or channel count using `model_id`.
    pub fn transcribe_wav_file(
        &self,
        model_id: &str,
        wav_path: &Path,
        language: Option<&str>,
    ) -> Result<TranscriptionOutput> {
        self.transcribe_wav_file_with_options(
            model_id,
            wav_path,
            language,
            &[],
            crate::models::transcribe_ffi::TranscriptStyle::Clean,
        )
    }

    pub fn transcribe_wav_file_with_options(
        &self,
        model_id: &str,
        wav_path: &Path,
        language: Option<&str>,
        primed_languages: &[String],
        style: crate::models::transcribe_ffi::TranscriptStyle,
    ) -> Result<TranscriptionOutput> {
        let samples = read_wav_as_mono_16k(wav_path)
            .with_context(|| format!("Failed to load WAV {}", wav_path.display()))?;
        self.transcribe_samples_with_options(
            model_id,
            &samples,
            language,
            primed_languages,
            style,
        )
    }

    /// Transcribes mono 16kHz `f32` audio samples using `model_id`.
    pub fn transcribe_samples(
        &self,
        model_id: &str,
        samples_16k_mono: &[f32],
        language: Option<&str>,
    ) -> Result<TranscriptionOutput> {
        self.transcribe_samples_with_options(
            model_id,
            samples_16k_mono,
            language,
            &[],
            crate::models::transcribe_ffi::TranscriptStyle::Clean,
        )
    }

    pub fn transcribe_samples_with_options(
        &self,
        model_id: &str,
        samples_16k_mono: &[f32],
        language: Option<&str>,
        primed_languages: &[String],
        style: crate::models::transcribe_ffi::TranscriptStyle,
    ) -> Result<TranscriptionOutput> {
        let duration_seconds = samples_16k_mono.len() as f64 / TARGET_SAMPLE_RATE as f64;
        if samples_16k_mono.len() < 400 {
            let backend = self.active_backend().unwrap_or(ExecutionBackend::Cpu);
            return Ok(TranscriptionOutput {
                text: String::new(),
                tokens: Vec::new(),
                duration_seconds,
                backend: format!("{model_id} ({backend})"),
                model_id: model_id.to_string(),
                execution_backend: backend,
            });
        }

        let mut guard = self
            .slot
            .lock()
            .map_err(|_| anyhow!("STT engine mutex poisoned"))?;

        let needs_load = guard
            .as_ref()
            .map(|s| s.model_id != model_id)
            .unwrap_or(true);
        if needs_load {
            *guard = None;
            *guard = Some(load_model_slot(&self.models_root, model_id)?);
        }

        let slot = guard
            .as_mut()
            .ok_or_else(|| anyhow!("Model slot unexpectedly empty after load"))?;
        let mut execution_backend = slot.backend;
        let mut backend_label = format!("{} ({})", slot.model_id, execution_backend);

        let (text, tokens) = match &mut slot.model {
            LoadedSttModel::ParakeetTdt(tdt) => {
                transcribe_parakeet_chunks(samples_16k_mono, |slice| {
                    let res = tdt
                        .transcribe_samples(
                            slice.to_vec(),
                            TARGET_SAMPLE_RATE,
                            1,
                            Some(TimestampMode::Words),
                        )
                        .map_err(|e| anyhow!("ParakeetTDT inference failed: {e}"))?;
                    let tokens = res
                        .tokens
                        .into_iter()
                        .map(|t| SttTimedToken {
                            text: t.text,
                            start: t.start,
                            end: t.end,
                        })
                        .collect();
                    Ok((res.text.trim().to_string(), tokens))
                })?
            }
            LoadedSttModel::ParakeetUnified(unified) => {
                if let Some(lang) = normalized_language_hint(language) {
                    // Best-effort language hint (only applies on multilingual Unified models).
                    let _ = unified.set_target_lang(lang);
                }
                transcribe_parakeet_chunks(samples_16k_mono, |slice| {
                    let res = unified
                        .transcribe_samples(
                            slice.to_vec(),
                            TARGET_SAMPLE_RATE,
                            1,
                            Some(TimestampMode::Words),
                        )
                        .map_err(|e| anyhow!("ParakeetUnified inference failed: {e}"))?;
                    let tokens = res
                        .tokens
                        .into_iter()
                        .map(|t| SttTimedToken {
                            text: t.text,
                            start: t.start,
                            end: t.end,
                        })
                        .collect();
                    Ok((res.text.trim().to_string(), tokens))
                })?
            }
            LoadedSttModel::Nemotron(nemotron) => {
                if nemotron.mode() == NemotronMode::Multilingual {
                    let lang = normalized_language_hint(language).unwrap_or("auto");
                    let _ = nemotron.set_target_lang(lang);
                }
                let res = nemotron
                    .transcribe_audio_with_timestamps(samples_16k_mono, Some(TimestampMode::Words))
                    .map_err(|e| anyhow!("Nemotron inference failed: {e}"))?;
                let tokens = res
                    .tokens
                    .into_iter()
                    .map(|t| SttTimedToken {
                        text: t.text,
                        start: t.start,
                        end: t.end,
                    })
                    .collect();
                (res.text.trim().to_string(), tokens)
            }
            LoadedSttModel::Cohere(cohere) => {
                let lang = resolve_cohere_language(cohere, language);
                let text = transcribe_cohere_chunked(cohere, samples_16k_mono, &lang)?;
                (text, Vec::new())
            }
            LoadedSttModel::Cohere2(cohere2) => {
                let res = cohere2.transcribe(
                    samples_16k_mono,
                    language,
                    primed_languages,
                    style,
                );
                let drop_slot = res.is_err() && !cohere2.is_usable();
                match res {
                    Ok((txt, toks, used_backend)) => {
                        execution_backend = used_backend;
                        slot.backend = used_backend;
                        backend_label = format!("{} ({})", slot.model_id, execution_backend);
                        (txt, toks)
                    }
                    Err(err) => {
                        if drop_slot {
                            *guard = None;
                        }
                        return Err(err);
                    }
                }
            }
        };

        Ok(TranscriptionOutput {
            text,
            tokens,
            duration_seconds,
            backend: backend_label,
            model_id: model_id.to_string(),
            execution_backend,
        })
    }
}

fn load_model_slot(models_root: &Path, model_id: &str) -> Result<CachedSttSlot> {
    let spec = dictation_model_spec(model_id)
        .ok_or_else(|| anyhow!("Unknown dictation model '{model_id}'"))?;
    let model_dir = model_dir_for(models_root, model_id);

    if !is_dictation_model_downloaded(models_root, model_id) {
        return Err(anyhow!(
            "Model '{model_id}' is not downloaded in {}",
            model_dir.display()
        ));
    }

    let (model, backend) = match spec.engine {
        SttEngineKind::ParakeetTdt | SttEngineKind::Qwen3Fallback => {
            let (m, b) = load_with_directml_fallback(model_id, |cfg| {
                ParakeetTDT::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::ParakeetTdt(m), b)
        }
        SttEngineKind::ParakeetUnified => {
            let (m, b) = load_with_directml_fallback(model_id, |cfg| {
                ParakeetUnified::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::ParakeetUnified(m), b)
        }
        SttEngineKind::NemotronStreaming => {
            let (m, b) = load_with_directml_fallback(model_id, |cfg| {
                Nemotron::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::Nemotron(m), b)
        }
        SttEngineKind::CohereTranscribe => {
            let (m, b) = load_with_directml_fallback(model_id, |cfg| {
                CohereASR::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::Cohere(m), b)
        }
        SttEngineKind::CohereTranscribe2 => {
            let model_file = spec
                .files
                .first()
                .ok_or_else(|| anyhow!("Missing GGUF file spec for '{model_id}'"))?;
            let gguf_path = model_dir.join(&model_file.relative_path);
            let (m, b) =
                crate::models::transcribe_ffi::Cohere2Model::load(&gguf_path, models_root)?;
            (LoadedSttModel::Cohere2(m), b)
        }
    };

    Ok(CachedSttSlot {
        model_id: model_id.to_string(),
        backend,
        model,
    })
}

fn normalized_language_hint(language: Option<&str>) -> Option<&str> {
    let raw = language?.trim();
    if raw.is_empty() || raw.eq_ignore_ascii_case("auto") {
        return None;
    }
    Some(raw)
}

fn resolve_cohere_language(cohere: &CohereASR, language: Option<&str>) -> String {
    let supported = cohere.supported_languages();
    if let Some(raw) = normalized_language_hint(language) {
        let base = raw
            .split(['-', '_'])
            .next()
            .unwrap_or(raw)
            .to_ascii_lowercase();
        if supported.iter().any(|l| l == &base) {
            return base;
        }
    }
    "en".to_string()
}

fn chunk_ranges_silent(
    samples: &[f32],
    max_secs: usize,
    lookback_secs: usize,
) -> Vec<(usize, usize)> {
    let max_chunk = (TARGET_SAMPLE_RATE as usize) * max_secs;
    let search_tail = (TARGET_SAMPLE_RATE as usize) * lookback_secs;
    let mut ranges = Vec::new();
    let mut offset = 0usize;
    while offset < samples.len() {
        let remaining = samples.len() - offset;
        let end = if remaining <= max_chunk {
            samples.len()
        } else {
            let window_end = offset + max_chunk;
            let search_start = window_end.saturating_sub(search_tail);
            find_quietest_split(&samples[search_start..window_end]) + search_start
        };
        if end <= offset {
            break;
        }
        ranges.push((offset, end));
        offset = end;
    }
    ranges
}

fn transcribe_parakeet_chunks<F>(
    samples: &[f32],
    mut transcribe_slice: F,
) -> Result<(String, Vec<SttTimedToken>)>
where
    F: FnMut(&[f32]) -> Result<(String, Vec<SttTimedToken>)>,
{
    if samples.len() <= (TARGET_SAMPLE_RATE as usize) * 60 {
        return transcribe_slice(samples);
    }
    let ranges = chunk_ranges_silent(samples, 50, 5);
    let mut text_parts = Vec::with_capacity(ranges.len());
    let mut tokens = Vec::new();
    for (start, end) in ranges {
        let offset_secs = start as f32 / TARGET_SAMPLE_RATE as f32;
        let (piece, piece_tokens) = transcribe_slice(&samples[start..end])?;
        let trimmed = piece.trim();
        if !trimmed.is_empty() {
            text_parts.push(trimmed.to_string());
        }
        for mut tok in piece_tokens {
            tok.start += offset_secs;
            tok.end += offset_secs;
            tokens.push(tok);
        }
    }
    Ok((text_parts.join(" "), tokens))
}

/// Splits long audio into <=30s segments at quietest points in the trailing 5s window so
/// `CohereASR` stays within its 35s training range cleanly.
fn transcribe_cohere_chunked(
    cohere: &mut CohereASR,
    samples: &[f32],
    language: &str,
) -> Result<String> {
    let joiner = if language == "ja" || language == "zh" {
        ""
    } else {
        " "
    };

    let ranges = chunk_ranges_silent(samples, 30, 5);
    let mut parts = Vec::with_capacity(ranges.len());
    for (offset, end) in ranges {
        let piece = cohere
            .transcribe_audio(&samples[offset..end], language, true, true)
            .map_err(|e| anyhow!("CohereASR inference failed: {e}"))?;
        let trimmed = piece.trim();
        if !trimmed.is_empty() {
            parts.push(trimmed.to_string());
        }
    }

    Ok(parts.join(joiner))
}

/// Finds the sample offset with minimum local RMS energy inside a search slice.
fn find_quietest_split(slice: &[f32]) -> usize {
    let win = 320usize; // 20ms at 16kHz
    if slice.len() <= win {
        return slice.len();
    }
    let mut best_pos = slice.len() / 2;
    let mut best_energy = f64::MAX;
    let mut pos = 0usize;
    while pos + win <= slice.len() {
        let energy: f64 = slice[pos..pos + win]
            .iter()
            .map(|&s| (s as f64) * (s as f64))
            .sum();
        if energy < best_energy {
            best_energy = energy;
            best_pos = pos + win / 2;
        }
        pos += win / 2;
    }
    best_pos
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stt_engine_handles_empty_audio_and_unloaded_state() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        assert!(engine.loaded_model_id().is_none());
        assert!(!engine.is_loaded("parakeet-tdt-0.6b-v3"));

        // Very short audio returns empty transcript cleanly without needing weights on disk.
        let out = engine
            .transcribe_samples("parakeet-tdt-0.6b-v3", &[0.0; 100], Some("en"))
            .unwrap();
        assert!(out.text.is_empty());
        assert!(out.tokens.is_empty());

        // Missing weights for real audio yields a clear error rather than panicking.
        let err = engine
            .transcribe_samples("parakeet-tdt-0.6b-v3", &[0.0; 16_000], Some("en"))
            .unwrap_err();
        assert!(err.to_string().contains("not downloaded"));
    }

    #[test]
    fn find_quietest_split_locates_silent_gap() {
        let mut audio = vec![0.5f32; 3200];
        for s in &mut audio[1200..1800] {
            *s = 0.0;
        }
        let split = find_quietest_split(&audio);
        assert!(
            (1200..=1800).contains(&split),
            "expected split inside silent gap, got {split}"
        );
    }

    #[test]
    fn long_parakeet_chunks_preserve_token_offsets() {
        let samples = vec![0.01f32; (TARGET_SAMPLE_RATE as usize) * 65];
        let mut seen = 0usize;
        let (txt, tokens) = transcribe_parakeet_chunks(&samples, |_slice| {
            seen += 1;
            Ok((
                format!("chunk{seen}"),
                vec![SttTimedToken {
                    text: format!("w{seen}"),
                    start: 0.5,
                    end: 1.0,
                }],
            ))
        })
        .unwrap();
        assert_eq!(seen, 2);
        assert_eq!(txt, "chunk1 chunk2");
        assert_eq!(tokens.len(), 2);
        assert!((tokens[0].start - 0.5).abs() < 1e-4);
        assert!(tokens[1].start > 45.0, "second chunk start={}", tokens[1].start);
    }
}
