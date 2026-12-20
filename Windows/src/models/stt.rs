//! Thread-safe local ONNX speech-to-text engine backed by `parakeet-rs`
//! (`ParakeetTDT`, `ParakeetUnified`, `Nemotron`, `CohereASR`) with DirectML GPU
//! acceleration and automatic CPU fallback.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

use anyhow::{Context, Result, anyhow};
use parakeet_rs::{
    CohereASR, ExecutionConfig, ExecutionProvider, Nemotron, NemotronMode, ParakeetTDT,
    ParakeetUnified, TimestampMode, Transcriber,
};
use serde::{Deserialize, Serialize};
use tracing::{debug, info, warn};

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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detected_language: Option<String>,
}

static OPTIMAL_CPU_THREADS: OnceLock<usize> = OnceLock::new();

pub(crate) fn resolve_cpu_thread_count(
    performance_cores: Option<usize>,
    physical_cores: Option<usize>,
    logical_cores: usize,
) -> usize {
    let preferred = performance_cores
        .filter(|&n| n > 0)
        .or_else(|| physical_cores.filter(|&n| n > 0))
        .unwrap_or_else(|| {
            if logical_cores > 2 {
                logical_cores / 2
            } else {
                logical_cores.max(1)
            }
        });
    preferred.clamp(1, 8)
}

#[cfg(any(target_os = "windows", test))]
const RELATION_PROCESSOR_CORE: i32 = 0;
#[cfg(any(target_os = "windows", test))]
const LOGICAL_PROCESSOR_INFO_HEADER_SIZE: usize = 8;
#[cfg(any(target_os = "windows", test))]
const PROCESSOR_EFFICIENCY_CLASS_OFFSET: usize = 9;

#[cfg(any(target_os = "windows", test))]
fn parse_processor_core_topology(bytes: &[u8]) -> (Option<usize>, Option<usize>) {
    let mut offset = 0usize;
    let mut physical_cores = 0usize;
    let mut max_eff = 0u8;
    let mut min_eff = u8::MAX;
    let mut max_eff_count = 0usize;

    while offset + LOGICAL_PROCESSOR_INFO_HEADER_SIZE <= bytes.len() {
        let relationship = i32::from_le_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]);
        let size = u32::from_le_bytes([
            bytes[offset + 4],
            bytes[offset + 5],
            bytes[offset + 6],
            bytes[offset + 7],
        ]) as usize;
        if size < LOGICAL_PROCESSOR_INFO_HEADER_SIZE
            || offset.checked_add(size).is_none_or(|end| end > bytes.len())
        {
            break;
        }
        if relationship == RELATION_PROCESSOR_CORE && size > PROCESSOR_EFFICIENCY_CLASS_OFFSET {
            let eff = bytes[offset + PROCESSOR_EFFICIENCY_CLASS_OFFSET];
            physical_cores += 1;
            if physical_cores == 1 || eff > max_eff {
                max_eff = eff;
                max_eff_count = 1;
            } else if eff == max_eff {
                max_eff_count += 1;
            }
            min_eff = min_eff.min(eff);
        }
        offset += size;
    }

    let perf_cores = (physical_cores > 0 && max_eff > min_eff).then_some(max_eff_count);
    (perf_cores, (physical_cores > 0).then_some(physical_cores))
}

#[cfg(target_os = "windows")]
fn query_windows_core_topology() -> (Option<usize>, Option<usize>) {
    use windows::Win32::System::SystemInformation::{
        GetLogicalProcessorInformationEx, RelationProcessorCore,
        SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX,
    };

    let mut len: u32 = 0;
    // SAFETY: probing required buffer size with `None` and stack `len`.
    let _ = unsafe { GetLogicalProcessorInformationEx(RelationProcessorCore, None, &mut len) };
    if len == 0 {
        return (None, None);
    }

    let word_count = (len as usize).div_ceil(std::mem::size_of::<u64>());
    let mut buffer = vec![0u64; word_count];
    // SAFETY: `buffer` is 8-byte aligned and at least `len` bytes long.
    let ok = unsafe {
        GetLogicalProcessorInformationEx(
            RelationProcessorCore,
            Some(buffer.as_mut_ptr().cast::<SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX>()),
            &mut len,
        )
    };
    if ok.is_err() || len == 0 {
        return (None, None);
    }

    let byte_len = (len as usize).min(buffer.len() * std::mem::size_of::<u64>());
    // SAFETY: `buffer` is initialized for at least `byte_len` bytes.
    let bytes = unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), byte_len) };
    parse_processor_core_topology(bytes)
}

#[cfg(not(target_os = "windows"))]
fn query_windows_core_topology() -> (Option<usize>, Option<usize>) {
    (None, None)
}

pub(crate) fn optimal_cpu_thread_count() -> usize {
    *OPTIMAL_CPU_THREADS.get_or_init(|| {
        let logical = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(4);
        let (perf_cores, phys_cores) = query_windows_core_topology();
        resolve_cpu_thread_count(perf_cores, phys_cores, logical)
    })
}

/// Builds an ONNX `ExecutionConfig` for the requested execution provider with a shared environment.
pub(crate) fn build_execution_config(provider: ExecutionProvider) -> Result<ExecutionConfig> {
    let env = shared_ort_environment()?;
    let threads = optimal_cpu_thread_count();
    Ok(ExecutionConfig::new()
        .with_environment(env)
        .with_execution_provider(provider)
        .with_intra_threads(threads)
        .with_inter_threads(1))
}

/// Loads an ONNX model preferring `ExecutionProvider::DirectML` when `prefer_gpu` is true
/// and falling back to `ExecutionProvider::Cpu`, or directly on CPU when `prefer_gpu` is false.
pub(crate) fn load_with_provider_preference<T, E, F>(
    label: &str,
    prefer_gpu: bool,
    mut loader: F,
) -> Result<(T, ExecutionBackend)>
where
    E: std::fmt::Display,
    F: FnMut(ExecutionConfig) -> std::result::Result<T, E>,
{
    if !prefer_gpu {
        let cpu_cfg = build_execution_config(ExecutionProvider::Cpu)?;
        let model = loader(cpu_cfg)
            .map_err(|cpu_err| anyhow!("Failed to load {label} on CPU ({cpu_err})"))?;
        info!(model = %label, backend = "CPU", "Loaded ONNX model with CPU preference");
        return Ok((model, ExecutionBackend::Cpu));
    }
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

/// Attempts to load an ONNX model on `ExecutionProvider::DirectML` first and
/// automatically falls back to `ExecutionProvider::Cpu` if DirectML initialization fails.
pub(crate) fn load_with_directml_fallback<T, E, F>(
    label: &str,
    loader: F,
) -> Result<(T, ExecutionBackend)>
where
    E: std::fmt::Display,
    F: FnMut(ExecutionConfig) -> std::result::Result<T, E>,
{
    load_with_provider_preference(label, true, loader)
}

const MAX_IN_FLIGHT_NATIVE_LOADS: usize = 2;
/// How long a finished recording waits for a load someone else started. After that it gives up
/// on that load and starts its own, so a stuck GPU load cannot hold the words for good.
const TRANSCRIPTION_JOIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(90);

/// Outcome of atomically reserving or joining a model load under `slot_meta`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreloadReservation {
    /// Model is already cached on this backend; no load needed.
    AlreadyLoaded(ExecutionBackend),
    /// Caller owns this attempt ID and must invoke `preload_attempt`.
    Start { attempt_id: u64, prefer_gpu: bool },
    /// Another caller is already loading the same model; wait via `wait_for_attempt`.
    Join { attempt_id: u64 },
}

#[cfg(test)]
struct TestDropHook(Option<Box<dyn FnOnce() + Send>>);

#[cfg(test)]
impl Drop for TestDropHook {
    fn drop(&mut self) {
        if let Some(f) = self.0.take() {
            f();
        }
    }
}

enum LoadedSttModel {
    ParakeetTdt(ParakeetTDT),
    ParakeetUnified(ParakeetUnified),
    Nemotron(Nemotron),
    Cohere(CohereASR),
    Cohere2(crate::models::transcribe_ffi::Cohere2Model),
    #[cfg(test)]
    #[allow(dead_code)]
    Stub(Option<TestDropHook>),
}

struct CachedSttSlot {
    model_id: String,
    backend: ExecutionBackend,
    model: LoadedSttModel,
}

#[derive(Default)]
struct SttSlotMeta {
    loaded: Option<(String, ExecutionBackend)>,
    slot_generation: u64,
    pending_attempt: Option<(u64, String)>,
    transcription_attempt: Option<(u64, String)>,
    active_transcriptions: usize,
    in_flight_native_loads: usize,
}

fn is_attempt_active(meta: &SttSlotMeta, attempt_id: u64, model_id: &str) -> bool {
    meta.pending_attempt
        .as_ref()
        .is_some_and(|(id, m)| *id == attempt_id && m == model_id)
        || meta
            .transcription_attempt
            .as_ref()
            .is_some_and(|(id, m)| *id == attempt_id && m == model_id)
}

struct InFlightLoadGuard {
    slot_meta: Arc<Mutex<SttSlotMeta>>,
    load_cv: Arc<Condvar>,
    attempt_id: u64,
    disarmed: bool,
}

impl Drop for InFlightLoadGuard {
    fn drop(&mut self) {
        if let Ok(mut meta) = self.slot_meta.lock() {
            meta.in_flight_native_loads = meta.in_flight_native_loads.saturating_sub(1);
            if !self.disarmed {
                if meta
                    .pending_attempt
                    .as_ref()
                    .is_some_and(|(id, _)| *id == self.attempt_id)
                {
                    meta.pending_attempt = None;
                }
                if meta
                    .transcription_attempt
                    .as_ref()
                    .is_some_and(|(id, _)| *id == self.attempt_id)
                {
                    meta.transcription_attempt = None;
                }
            }
        }
        self.load_cv.notify_all();
    }
}

struct ActiveTranscriptionGuard {
    slot_meta: Arc<Mutex<SttSlotMeta>>,
    load_cv: Arc<Condvar>,
}

impl Drop for ActiveTranscriptionGuard {
    fn drop(&mut self) {
        if let Ok(mut meta) = self.slot_meta.lock() {
            meta.active_transcriptions = meta.active_transcriptions.saturating_sub(1);
        }
        self.load_cv.notify_all();
    }
}

/// Thread-safe local ONNX speech-to-text engine with single-active-model caching.
#[derive(Clone)]
pub struct LocalSttEngine {
    models_root: PathBuf,
    slot: Arc<Mutex<Option<CachedSttSlot>>>,
    slot_meta: Arc<Mutex<SttSlotMeta>>,
    load_cv: Arc<Condvar>,
    transcription_serialize: Arc<Mutex<()>>,
    next_attempt_id: Arc<AtomicU64>,
}

impl LocalSttEngine {
    pub fn new(models_root: PathBuf) -> Self {
        Self {
            models_root,
            slot: Arc::new(Mutex::new(None)),
            slot_meta: Arc::new(Mutex::new(SttSlotMeta::default())),
            load_cv: Arc::new(Condvar::new()),
            transcription_serialize: Arc::new(Mutex::new(())),
            next_attempt_id: Arc::new(AtomicU64::new(1)),
        }
    }

    pub fn models_root(&self) -> &Path {
        &self.models_root
    }

    fn update_meta(&self, f: impl FnOnce(&mut SttSlotMeta)) {
        if let Ok(mut meta) = self.slot_meta.lock() {
            f(&mut meta);
        }
    }

    /// Returns the ID of the currently loaded model without blocking on an in-flight `preload`.
    pub fn loaded_model_id(&self) -> Option<String> {
        self.slot_meta
            .lock()
            .ok()
            .and_then(|m| m.loaded.as_ref().map(|(id, _)| id.clone()))
    }

    pub fn is_loaded(&self, model_id: &str) -> bool {
        self.loaded_model_id().as_deref() == Some(model_id)
    }

    /// Returns `(model_id, slot_generation)` for the currently loaded slot, incrementing
    /// `slot_generation` whenever the slot is loaded, replaced, unloaded, or changes backend.
    pub fn loaded_slot_token(&self) -> Option<(String, u64)> {
        self.slot_meta
            .lock()
            .ok()
            .and_then(|m| m.loaded.as_ref().map(|(id, _)| (id.clone(), m.slot_generation)))
    }

    #[cfg(test)]
    pub(crate) fn mark_loaded_stub_for_test(&self, model_id: &str) {
        if let Ok(mut meta) = self.slot_meta.lock() {
            meta.loaded = Some((model_id.to_string(), ExecutionBackend::Cpu));
            meta.slot_generation = meta.slot_generation.wrapping_add(1);
        }
    }

    pub fn active_backend(&self) -> Option<ExecutionBackend> {
        self.slot_meta
            .lock()
            .ok()
            .and_then(|m| m.loaded.as_ref().map(|(_, backend)| *backend))
    }

    /// Atomically returns the already-loaded backend, joins an in-flight load of the same model,
    /// or reserves a new background preload attempt ID while bounding stuck native loads.
    /// Background preloads never supersede an in-flight transcription load or active transcription.
    /// Retries started while another native attempt is stuck skip GPU (`prefer_gpu = false`).
    pub fn reserve_or_join_preload(&self, model_id: &str) -> Result<PreloadReservation> {
        let mut meta = self
            .slot_meta
            .lock()
            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
        if let Some((loaded_id, backend)) = meta.loaded.as_ref() {
            if loaded_id == model_id {
                return Ok(PreloadReservation::AlreadyLoaded(*backend));
            }
        }
        if let Some((tx_id, tx_model)) = meta.transcription_attempt.as_ref() {
            if tx_model == model_id {
                return Ok(PreloadReservation::Join { attempt_id: *tx_id });
            }
        }
        if let Some((pending_id, pending_model)) = meta.pending_attempt.as_ref() {
            if pending_model == model_id {
                return Ok(PreloadReservation::Join {
                    attempt_id: *pending_id,
                });
            }
        }
        if meta.in_flight_native_loads >= MAX_IN_FLIGHT_NATIVE_LOADS {
            return Err(anyhow!(
                "Previous model load attempts are still finishing in the background. Restart Resonant and try again."
            ));
        }
        let attempt_id = self.next_attempt_id.fetch_add(1, Ordering::AcqRel);
        let prefer_gpu = meta.in_flight_native_loads == 0;
        let replaced_other = meta
            .pending_attempt
            .replace((attempt_id, model_id.to_string()))
            .is_some();
        if replaced_other {
            self.load_cv.notify_all();
        }
        Ok(PreloadReservation::Start {
            attempt_id,
            prefer_gpu,
        })
    }

    fn begin_active_transcription(&self) -> Result<ActiveTranscriptionGuard> {
        let mut meta = self
            .slot_meta
            .lock()
            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
        meta.active_transcriptions += 1;
        Ok(ActiveTranscriptionGuard {
            slot_meta: Arc::clone(&self.slot_meta),
            load_cv: Arc::clone(&self.load_cv),
        })
    }

    fn reserve_or_join_transcription(&self, model_id: &str) -> Result<PreloadReservation> {
        let mut meta = self
            .slot_meta
            .lock()
            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
        while meta
            .transcription_attempt
            .as_ref()
            .is_some_and(|(_, m)| m != model_id)
        {
            meta = self
                .load_cv
                .wait(meta)
                .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
        }
        if let Some((loaded_id, backend)) = meta.loaded.as_ref() {
            if loaded_id == model_id {
                return Ok(PreloadReservation::AlreadyLoaded(*backend));
            }
        }
        if let Some((tx_id, tx_model)) = meta.transcription_attempt.as_ref() {
            if tx_model == model_id {
                return Ok(PreloadReservation::Join { attempt_id: *tx_id });
            }
        }
        if let Some((pending_id, pending_model)) = meta.pending_attempt.as_ref() {
            if pending_model == model_id {
                let attempt_id = *pending_id;
                meta.transcription_attempt = Some((attempt_id, model_id.to_string()));
                self.load_cv.notify_all();
                return Ok(PreloadReservation::Join { attempt_id });
            }
        }
        if meta.in_flight_native_loads >= MAX_IN_FLIGHT_NATIVE_LOADS {
            return Err(anyhow!(
                "Previous model load attempts are still finishing in the background. Restart Resonant and try again."
            ));
        }
        let attempt_id = self.next_attempt_id.fetch_add(1, Ordering::AcqRel);
        let prefer_gpu = meta.in_flight_native_loads == 0;
        meta.transcription_attempt = Some((attempt_id, model_id.to_string()));
        self.load_cv.notify_all();
        Ok(PreloadReservation::Start {
            attempt_id,
            prefer_gpu,
        })
    }

    fn wait_for_attempt_inner(
        &self,
        model_id: &str,
        attempt_id: u64,
        timeout: Option<std::time::Duration>,
    ) -> Result<ExecutionBackend> {
        let mut meta = self
            .slot_meta
            .lock()
            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
        let deadline = timeout.map(|d| std::time::Instant::now() + d);
        while is_attempt_active(&meta, attempt_id, model_id) {
            if let Some(dl) = deadline {
                let Some(remaining) = dl.checked_duration_since(std::time::Instant::now()) else {
                    return Err(anyhow!("Timed out waiting for model '{model_id}' to load"));
                };
                let (next_meta, res) = self
                    .load_cv
                    .wait_timeout(meta, remaining)
                    .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
                meta = next_meta;
                if res.timed_out() && is_attempt_active(&meta, attempt_id, model_id) {
                    return Err(anyhow!("Timed out waiting for model '{model_id}' to load"));
                }
            } else {
                meta = self
                    .load_cv
                    .wait(meta)
                    .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
            }
        }
        if let Some((loaded_id, backend)) = meta.loaded.as_ref() {
            if loaded_id == model_id {
                return Ok(*backend);
            }
        }
        Err(anyhow!("Model '{model_id}' failed to finish loading"))
    }

    /// Waits for an already-reserved load attempt of `model_id` to finish or fail/cancel.
    pub fn wait_for_attempt(&self, model_id: &str, attempt_id: u64) -> Result<ExecutionBackend> {
        self.wait_for_attempt_inner(model_id, attempt_id, None)
    }

    /// Bounded variant of `wait_for_attempt` used by background preloads that may join a transcription attempt.
    pub fn wait_for_attempt_timeout(
        &self,
        model_id: &str,
        attempt_id: u64,
        timeout: std::time::Duration,
    ) -> Result<ExecutionBackend> {
        self.wait_for_attempt_inner(model_id, attempt_id, Some(timeout))
    }

    /// Cancels only the specified preload attempt without clobbering any newer selection.
    pub fn cancel_preload_attempt(&self, attempt_id: u64) {
        let mut changed = false;
        self.update_meta(|m| {
            if m.pending_attempt.as_ref().is_some_and(|(id, _)| *id == attempt_id) {
                m.pending_attempt = None;
                changed = true;
            }
        });
        if changed {
            self.load_cv.notify_all();
        }
    }

    /// Whether someone still waits for this load.
    pub fn is_attempt_active(&self, attempt_id: u64) -> bool {
        let mut active = false;
        self.update_meta(|m| {
            active = [&m.pending_attempt, &m.transcription_attempt]
                .into_iter()
                .any(|slot| slot.as_ref().is_some_and(|(id, _)| *id == attempt_id));
        });
        active
    }

    /// Gives up on a load that is still running, for whoever was waiting on it. Its result is
    /// discarded if it ever arrives. Returns false when the attempt had already ended.
    fn abandon_attempt(&self, attempt_id: u64) -> bool {
        let mut was_active = false;
        self.update_meta(|m| {
            for slot in [&mut m.pending_attempt, &mut m.transcription_attempt] {
                if slot.as_ref().is_some_and(|(id, _)| *id == attempt_id) {
                    *slot = None;
                    was_active = true;
                }
            }
        });
        self.load_cv.notify_all();
        was_active
    }

    /// Unloads any currently loaded model to release GPU/CPU memory outside mutexes.
    pub fn unload(&self) {
        let evicted = if let Ok(mut guard) = self.slot.lock() {
            let prev = guard.take();
            let had_prev = prev.is_some();
            self.update_meta(|m| {
                if had_prev || m.loaded.is_some() {
                    m.slot_generation = m.slot_generation.wrapping_add(1);
                }
                m.loaded = None;
                m.pending_attempt = None;
                m.transcription_attempt = None;
            });
            self.load_cv.notify_all();
            prev
        } else {
            None
        };
        drop(evicted);
    }

    /// Unloads the cached model only if it matches `model_id`, and cancels matching attempts.
    pub fn unload_if(&self, model_id: &str) {
        let evicted = if let Ok(mut guard) = self.slot.lock() {
            let prev = if guard.as_ref().map(|s| s.model_id.as_str()) == Some(model_id) {
                guard.take()
            } else {
                None
            };
            let had_prev = prev.is_some();
            self.update_meta(|m| {
                if m.loaded.as_ref().map(|(id, _)| id.as_str()) == Some(model_id) {
                    m.loaded = None;
                    m.slot_generation = m.slot_generation.wrapping_add(1);
                } else if had_prev {
                    m.slot_generation = m.slot_generation.wrapping_add(1);
                }
                if m.pending_attempt.as_ref().is_some_and(|(_, id)| id == model_id) {
                    m.pending_attempt = None;
                }
                if m.transcription_attempt.as_ref().is_some_and(|(_, id)| id == model_id) {
                    m.transcription_attempt = None;
                }
            });
            self.load_cv.notify_all();
            prev
        } else {
            None
        };
        drop(evicted);
    }

    /// Loads `model_id` into memory (if not already cached), preferring DirectML with CPU fallback.
    pub fn preload(&self, model_id: &str) -> Result<ExecutionBackend> {
        match self.reserve_or_join_preload(model_id)? {
            PreloadReservation::AlreadyLoaded(backend) => Ok(backend),
            PreloadReservation::Join { attempt_id } => self.wait_for_attempt(model_id, attempt_id),
            PreloadReservation::Start {
                attempt_id,
                prefer_gpu,
            } => self.preload_attempt(model_id, attempt_id, prefer_gpu),
        }
    }

    /// Executes a previously reserved preload attempt without holding `slot` during native session init.
    pub fn preload_attempt(
        &self,
        model_id: &str,
        attempt_id: u64,
        prefer_gpu: bool,
    ) -> Result<ExecutionBackend> {
        self.preload_attempt_with(model_id, attempt_id, prefer_gpu, false, load_model_slot)
    }

    fn preload_attempt_with<F>(
        &self,
        model_id: &str,
        attempt_id: u64,
        prefer_gpu: bool,
        is_transcription: bool,
        loader: F,
    ) -> Result<ExecutionBackend>
    where
        F: FnOnce(&Path, &str, bool) -> Result<CachedSttSlot>,
    {
        let mut waited_for_transcription = false;
        let (evicted, mut in_flight_guard, effective_prefer_gpu) = loop {
            {
                let mut meta = self
                    .slot_meta
                    .lock()
                    .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
                loop {
                    if !is_attempt_active(&meta, attempt_id, model_id) {
                        return Err(anyhow!("Model load cancelled or superseded"));
                    }
                    let self_is_tx = is_transcription
                        || meta
                            .transcription_attempt
                            .as_ref()
                            .is_some_and(|(id, m)| *id == attempt_id && m == model_id);
                    if !self_is_tx
                        && (meta.transcription_attempt.is_some() || meta.active_transcriptions > 0)
                    {
                        waited_for_transcription = true;
                        meta = self
                            .load_cv
                            .wait(meta)
                            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
                        continue;
                    }
                    break;
                }
            }

            let mut guard = self
                .slot
                .lock()
                .map_err(|_| anyhow!("STT engine mutex poisoned"))?;
            let mut meta = self
                .slot_meta
                .lock()
                .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
            if !is_attempt_active(&meta, attempt_id, model_id) {
                return Err(anyhow!("Model load cancelled or superseded"));
            }
            let self_is_tx = is_transcription
                || meta
                    .transcription_attempt
                    .as_ref()
                    .is_some_and(|(id, m)| *id == attempt_id && m == model_id);
            if !self_is_tx && (meta.transcription_attempt.is_some() || meta.active_transcriptions > 0)
            {
                waited_for_transcription = true;
                continue;
            }
            if let Some(ref existing) = *guard {
                if existing.model_id == model_id {
                    let backend = existing.backend;
                    meta.loaded = Some((model_id.to_string(), backend));
                    if meta
                        .pending_attempt
                        .as_ref()
                        .is_some_and(|(id, _)| *id == attempt_id)
                    {
                        meta.pending_attempt = None;
                    }
                    if meta
                        .transcription_attempt
                        .as_ref()
                        .is_some_and(|(id, _)| *id == attempt_id)
                    {
                        meta.transcription_attempt = None;
                    }
                    self.load_cv.notify_all();
                    return Ok(backend);
                }
            }
            if meta.in_flight_native_loads >= MAX_IN_FLIGHT_NATIVE_LOADS {
                if meta
                    .pending_attempt
                    .as_ref()
                    .is_some_and(|(id, _)| *id == attempt_id)
                {
                    meta.pending_attempt = None;
                }
                if meta
                    .transcription_attempt
                    .as_ref()
                    .is_some_and(|(id, _)| *id == attempt_id)
                {
                    meta.transcription_attempt = None;
                }
                self.load_cv.notify_all();
                return Err(anyhow!(
                    "Previous model load attempts are still finishing in the background. Restart Resonant and try again."
                ));
            }
            let effective_prefer_gpu = if waited_for_transcription {
                meta.in_flight_native_loads == 0
            } else {
                prefer_gpu
            };
            // Take any previous model out of `slot` and drop it after releasing `slot` + `slot_meta`
            // so slow destructors never stall status queries or timeout cancellation.
            let prev = guard.take();
            if prev.is_some() || meta.loaded.is_some() {
                meta.slot_generation = meta.slot_generation.wrapping_add(1);
            }
            meta.loaded = None;
            meta.in_flight_native_loads += 1;
            break (
                prev,
                InFlightLoadGuard {
                    slot_meta: Arc::clone(&self.slot_meta),
                    load_cv: Arc::clone(&self.load_cv),
                    attempt_id,
                    disarmed: false,
                },
                effective_prefer_gpu,
            );
        };
        drop(evicted);

        let load_res = loader(&self.models_root, model_id, effective_prefer_gpu);
        let loaded = match load_res {
            Ok(loaded) => {
                in_flight_guard.disarmed = true;
                drop(in_flight_guard);
                loaded
            }
            Err(err) => {
                // Drop guard while still armed so `in_flight_native_loads` decrements,
                // matching `pending_attempt` / `transcription_attempt` clears, and `load_cv` wakes waiters atomically.
                drop(in_flight_guard);
                return Err(err);
            }
        };

        loop {
            {
                let mut meta = self
                    .slot_meta
                    .lock()
                    .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
                loop {
                    if !is_attempt_active(&meta, attempt_id, model_id) {
                        drop(meta);
                        drop(loaded);
                        return Err(anyhow!("Model load cancelled or superseded"));
                    }
                    let self_is_tx = is_transcription
                        || meta
                            .transcription_attempt
                            .as_ref()
                            .is_some_and(|(id, m)| *id == attempt_id && m == model_id);
                    if !self_is_tx
                        && (meta.transcription_attempt.is_some() || meta.active_transcriptions > 0)
                    {
                        meta = self
                            .load_cv
                            .wait(meta)
                            .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
                        continue;
                    }
                    break;
                }
            }

            let mut guard = self
                .slot
                .lock()
                .map_err(|_| anyhow!("STT engine mutex poisoned"))?;
            let mut meta = self
                .slot_meta
                .lock()
                .map_err(|_| anyhow!("STT engine metadata mutex poisoned"))?;
            if !is_attempt_active(&meta, attempt_id, model_id) {
                drop(meta);
                drop(guard);
                drop(loaded);
                return Err(anyhow!("Model load cancelled or superseded"));
            }
            let self_is_tx = is_transcription
                || meta
                    .transcription_attempt
                    .as_ref()
                    .is_some_and(|(id, m)| *id == attempt_id && m == model_id);
            if !self_is_tx && (meta.transcription_attempt.is_some() || meta.active_transcriptions > 0)
            {
                continue;
            }
            let backend = loaded.backend;
            let replaced = guard.replace(loaded);
            meta.loaded = Some((model_id.to_string(), backend));
            meta.slot_generation = meta.slot_generation.wrapping_add(1);
            if meta
                .pending_attempt
                .as_ref()
                .is_some_and(|(id, _)| *id == attempt_id)
            {
                meta.pending_attempt = None;
            }
            if meta
                .transcription_attempt
                .as_ref()
                .is_some_and(|(id, _)| *id == attempt_id)
            {
                meta.transcription_attempt = None;
            }
            self.load_cv.notify_all();
            drop(meta);
            drop(guard);
            drop(replaced);
            return Ok(backend);
        }
    }

    fn ensure_loaded_for_transcription(&self, model_id: &str) -> Result<()> {
        self.ensure_loaded_for_transcription_with(model_id, TRANSCRIPTION_JOIN_TIMEOUT, load_model_slot)
    }

    fn ensure_loaded_for_transcription_with<F>(
        &self,
        model_id: &str,
        join_timeout: std::time::Duration,
        loader: F,
    ) -> Result<()>
    where
        F: FnOnce(&Path, &str, bool) -> Result<CachedSttSlot>,
    {
        let mut reservation = self.reserve_or_join_transcription(model_id)?;
        if let PreloadReservation::Join { attempt_id } = reservation {
            match self.wait_for_attempt_timeout(model_id, attempt_id, join_timeout) {
                Ok(_) => return Ok(()),
                Err(err) if !self.abandon_attempt(attempt_id) => return Err(err),
                Err(_) => reservation = self.reserve_or_join_transcription(model_id)?,
            }
        }
        match reservation {
            PreloadReservation::AlreadyLoaded(_) => Ok(()),
            PreloadReservation::Join { attempt_id } => self
                .wait_for_attempt_timeout(model_id, attempt_id, join_timeout)
                .map(|_| ()),
            PreloadReservation::Start {
                attempt_id,
                prefer_gpu,
            } => self
                .preload_attempt_with(model_id, attempt_id, prefer_gpu, true, loader)
                .map(|_| ()),
        }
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
                detected_language: None,
            });
        }

        let _tx_serialize = self
            .transcription_serialize
            .lock()
            .map_err(|_| anyhow!("STT transcription mutex poisoned"))?;
        let _tx_guard = self.begin_active_transcription()?;
        let mut guard = {
            let mut acquired = None;
            for _ in 0..2 {
                self.ensure_loaded_for_transcription(model_id)?;
                let g = self
                    .slot
                    .lock()
                    .map_err(|_| anyhow!("STT engine mutex poisoned"))?;
                if g.as_ref().is_some_and(|s| s.model_id == model_id) {
                    acquired = Some(g);
                    break;
                }
            }
            acquired.ok_or_else(|| anyhow!("Model slot changed while preparing '{model_id}'"))?
        };

        let slot = guard
            .as_mut()
            .ok_or_else(|| anyhow!("Model slot unexpectedly empty after load"))?;
        let mut execution_backend = slot.backend;
        let mut backend_label = format!("{} ({})", slot.model_id, execution_backend);

        let mut detected_language: Option<String> = None;
        let (text, tokens) = match &mut slot.model {
            LoadedSttModel::ParakeetTdt(tdt) => {
                transcribe_parakeet_chunks(samples_16k_mono, 60, 50, |slice| {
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
                transcribe_parakeet_chunks(samples_16k_mono, 60, 50, |slice| {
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
                transcribe_parakeet_chunks(samples_16k_mono, 50, 50, |slice| {
                    let res = nemotron
                        .transcribe_audio_with_timestamps(slice, Some(TimestampMode::Words))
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
                    Ok((res.text.trim().to_string(), tokens))
                })?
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
                    Ok((txt, toks, used_backend, det_lang)) => {
                        let backend_changed = slot.backend != used_backend;
                        execution_backend = used_backend;
                        slot.backend = used_backend;
                        backend_label = format!("{} ({})", slot.model_id, execution_backend);
                        detected_language = det_lang;
                        self.update_meta(|m| {
                            if backend_changed {
                                m.slot_generation = m.slot_generation.wrapping_add(1);
                            }
                            m.loaded = Some((model_id.to_string(), used_backend));
                        });
                        (txt, toks)
                    }
                    Err(err) => {
                        let evicted = if drop_slot {
                            let prev = guard.take();
                            self.update_meta(|m| {
                                if prev.is_some() || m.loaded.is_some() {
                                    m.slot_generation = m.slot_generation.wrapping_add(1);
                                }
                                m.loaded = None;
                            });
                            self.load_cv.notify_all();
                            prev
                        } else {
                            None
                        };
                        drop(guard);
                        drop(evicted);
                        return Err(err);
                    }
                }
            }
            #[cfg(test)]
            LoadedSttModel::Stub(_) => unreachable!("Stub model only used in preload state-machine tests"),
        };

        Ok(TranscriptionOutput {
            text,
            tokens,
            duration_seconds,
            backend: backend_label,
            model_id: model_id.to_string(),
            execution_backend,
            detected_language,
        })
    }
}

fn load_model_slot(models_root: &Path, model_id: &str, prefer_gpu: bool) -> Result<CachedSttSlot> {
    let spec = dictation_model_spec(model_id)
        .ok_or_else(|| anyhow!("Unknown dictation model '{model_id}'"))?;
    let model_dir = model_dir_for(models_root, model_id);

    if !is_dictation_model_downloaded(models_root, model_id) {
        return Err(anyhow!(
            "Model '{model_id}' is not downloaded in {}",
            model_dir.display()
        ));
    }

    let (mut model, backend) = match spec.engine {
        SttEngineKind::ParakeetTdt | SttEngineKind::Qwen3Fallback => {
            let (m, b) = load_with_provider_preference(model_id, prefer_gpu, |cfg| {
                ParakeetTDT::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::ParakeetTdt(m), b)
        }
        SttEngineKind::ParakeetUnified => {
            let (m, b) = load_with_provider_preference(model_id, prefer_gpu, |cfg| {
                ParakeetUnified::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::ParakeetUnified(m), b)
        }
        SttEngineKind::NemotronStreaming => {
            let (m, b) = load_with_provider_preference(model_id, prefer_gpu, |cfg| {
                Nemotron::from_pretrained(&model_dir, Some(cfg))
            })?;
            (LoadedSttModel::Nemotron(m), b)
        }
        SttEngineKind::CohereTranscribe => {
            let (m, b) = load_with_provider_preference(model_id, prefer_gpu, |cfg| {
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
            let (m, b) = crate::models::transcribe_ffi::Cohere2Model::load_with_gpu_preference(
                &gguf_path,
                models_root,
                prefer_gpu,
            )?;
            (LoadedSttModel::Cohere2(m), b)
        }
    };

    prewarm_loaded_model(model_id, &mut model);

    Ok(CachedSttSlot {
        model_id: model_id.to_string(),
        backend,
        model,
    })
}

/// Runs a 0.5s silent forward pass immediately after model load so the first real
/// dictation avoids DirectML/GGUF kernel compilation latency (`#199`).
fn prewarm_loaded_model(model_id: &str, model: &mut LoadedSttModel) {
    let silence = vec![0.0_f32; (TARGET_SAMPLE_RATE as usize) / 2];
    match model {
        LoadedSttModel::ParakeetTdt(tdt) => {
            if let Err(err) = tdt.transcribe_samples(silence, TARGET_SAMPLE_RATE, 1, None) {
                debug!(model = %model_id, error = %err, "Silence prewarm skipped");
            }
        }
        LoadedSttModel::ParakeetUnified(unified) => {
            if let Err(err) = unified.transcribe_samples(silence, TARGET_SAMPLE_RATE, 1, None) {
                debug!(model = %model_id, error = %err, "Silence prewarm skipped");
            }
        }
        LoadedSttModel::Nemotron(nemotron) => {
            if let Err(err) = nemotron.transcribe_audio_with_timestamps(&silence, None) {
                debug!(model = %model_id, error = %err, "Silence prewarm skipped");
            }
        }
        LoadedSttModel::Cohere(cohere) => {
            let lang = resolve_cohere_language(cohere, None);
            if let Err(err) = transcribe_cohere_chunked(cohere, &silence, &lang) {
                debug!(model = %model_id, error = %err, "Silence prewarm skipped");
            }
        }
        LoadedSttModel::Cohere2(cohere2) => {
            if let Err(err) = cohere2.transcribe(
                &silence,
                Some("en"),
                &[],
                crate::models::transcribe_ffi::TranscriptStyle::Clean,
            ) {
                debug!(model = %model_id, error = %err, "Silence prewarm skipped");
            }
        }
        #[cfg(test)]
        LoadedSttModel::Stub(_) => {}
    }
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
    max_single_secs: usize,
    chunk_secs: usize,
    mut transcribe_slice: F,
) -> Result<(String, Vec<SttTimedToken>)>
where
    F: FnMut(&[f32]) -> Result<(String, Vec<SttTimedToken>)>,
{
    if samples.len() <= (TARGET_SAMPLE_RATE as usize) * max_single_secs {
        return transcribe_slice(samples);
    }
    let ranges = chunk_ranges_silent(samples, chunk_secs, 5);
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
        let (txt, tokens) = transcribe_parakeet_chunks(&samples, 60, 50, |_slice| {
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

    #[test]
    fn status_queries_do_not_block_while_slot_mutex_is_held() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let _held_slot = engine.slot.lock().unwrap();

        assert!(engine.loaded_model_id().is_none());
        assert!(!engine.is_loaded("cohere-transcribe-2-nano-q8"));
        assert!(engine.active_backend().is_none());

        let PreloadReservation::Start {
            attempt_id,
            prefer_gpu,
        } = engine.reserve_or_join_preload("cohere-transcribe-2-nano-q8").unwrap()
        else {
            panic!("expected Start reservation");
        };
        assert!(prefer_gpu);
        engine.cancel_preload_attempt(attempt_id);
        assert!(engine.slot_meta.lock().unwrap().pending_attempt.is_none());
    }

    #[test]
    fn timeout_of_older_attempt_does_not_cancel_newer_selection() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let PreloadReservation::Start {
            attempt_id: attempt_a,
            prefer_gpu: gpu_a,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation for model-a");
        };

        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let engine_a = engine.clone();
        let handle_a = std::thread::spawn(move || {
            engine_a.preload_attempt_with("model-a", attempt_a, gpu_a, false, |_root, id, _gpu| {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });

        entered_rx.recv().unwrap();
        let PreloadReservation::Start {
            attempt_id: attempt_b,
            prefer_gpu: gpu_b,
        } = engine.reserve_or_join_preload("model-b").unwrap()
        else {
            panic!("expected Start reservation for model-b");
        };
        engine.cancel_preload_attempt(attempt_a);

        let res_b = engine.preload_attempt_with("model-b", attempt_b, gpu_b, false, |_root, id, _gpu| {
            Ok(CachedSttSlot {
                model_id: id.to_string(),
                backend: ExecutionBackend::Cpu,
                model: LoadedSttModel::Stub(None),
            })
        });
        assert!(matches!(res_b, Ok(ExecutionBackend::Cpu)));
        assert!(engine.is_loaded("model-b"));

        release_tx.send(()).unwrap();
        assert!(handle_a.join().unwrap().is_err());
        assert_eq!(engine.loaded_model_id().as_deref(), Some("model-b"));
    }

    #[test]
    fn timed_out_attempt_waiting_on_slot_never_loads_or_installs() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let held_slot = engine.slot.lock().unwrap();
        let PreloadReservation::Start {
            attempt_id: attempt_a,
            prefer_gpu: gpu_a,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation");
        };
        let loader_called = Arc::new(std::sync::atomic::AtomicBool::new(false));

        let engine_a = engine.clone();
        let called_flag = Arc::clone(&loader_called);
        let handle_a = std::thread::spawn(move || {
            engine_a.preload_attempt_with("model-a", attempt_a, gpu_a, false, move |_root, id, _gpu| {
                called_flag.store(true, Ordering::Release);
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });

        // Give worker thread a moment to block on `slot.lock()`, then cancel before releasing `slot`.
        std::thread::sleep(std::time::Duration::from_millis(20));
        engine.cancel_preload_attempt(attempt_a);
        drop(held_slot);

        assert!(handle_a.join().unwrap().is_err());
        assert!(!loader_called.load(Ordering::Acquire));
        assert!(engine.loaded_model_id().is_none());
    }

    #[test]
    fn retry_while_abandoned_native_load_is_stuck_falls_back_to_cpu_and_caps_concurrency() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());

        let PreloadReservation::Start {
            attempt_id: a1,
            prefer_gpu: gpu1,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation a1");
        };
        assert!(gpu1);
        let (tx1_in, rx1_in) = std::sync::mpsc::channel();
        let (tx1_out, rx1_out) = std::sync::mpsc::channel();
        let eng1 = engine.clone();
        let h1 = std::thread::spawn(move || {
            eng1.preload_attempt_with("model-a", a1, gpu1, false, |_root, id, _gpu| {
                tx1_in.send(()).unwrap();
                rx1_out.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::DirectML,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        rx1_in.recv().unwrap();
        engine.cancel_preload_attempt(a1);

        // Retry #1 while stuck attempt 1 is still running skips GPU (`gpu2 == false`).
        let PreloadReservation::Start {
            attempt_id: a2,
            prefer_gpu: gpu2,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation a2");
        };
        assert!(!gpu2);
        let (tx2_in, rx2_in) = std::sync::mpsc::channel();
        let (tx2_out, rx2_out) = std::sync::mpsc::channel();
        let eng2 = engine.clone();
        let h2 = std::thread::spawn(move || {
            eng2.preload_attempt_with("model-a", a2, gpu2, false, |_root, id, _gpu| {
                tx2_in.send(()).unwrap();
                rx2_out.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        rx2_in.recv().unwrap();
        engine.cancel_preload_attempt(a2);

        // Concurrency cap reached with 2 stuck native loads in flight.
        assert!(engine.reserve_or_join_preload("model-a").is_err());

        tx1_out.send(()).unwrap();
        tx2_out.send(()).unwrap();
        let _ = h1.join().unwrap();
        let _ = h2.join().unwrap();

        let PreloadReservation::Start {
            prefer_gpu: gpu3, ..
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation a3");
        };
        assert!(gpu3);
    }

    #[test]
    fn transcription_joins_in_flight_preload_instead_of_starting_duplicate_load() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let PreloadReservation::Start {
            attempt_id: attempt_a,
            prefer_gpu: gpu_a,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation");
        };
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        let eng_preload = engine.clone();
        let preload_thread = std::thread::spawn(move || {
            eng_preload.preload_attempt_with("model-a", attempt_a, gpu_a, false, |_root, id, _gpu| {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::DirectML,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        entered_rx.recv().unwrap();

        let eng_tx = engine.clone();
        let tx_thread = std::thread::spawn(move || {
            eng_tx.ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, |_root, _id, _gpu| {
                panic!("transcription must join in-flight preload rather than loading again");
            })
        });

        std::thread::sleep(std::time::Duration::from_millis(20));
        release_tx.send(()).unwrap();
        assert!(preload_thread.join().unwrap().is_ok());
        assert!(tx_thread.join().unwrap().is_ok());
        assert!(engine.is_loaded("model-a"));
    }

    #[test]
    fn preload_joins_active_dictation_load_without_superseding_it() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let load_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));

        let eng_tx = engine.clone();
        let count_tx = Arc::clone(&load_count);
        let tx_thread = std::thread::spawn(move || {
            eng_tx.ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, move |_root, id, _gpu| {
                count_tx.fetch_add(1, Ordering::AcqRel);
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::DirectML,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        entered_rx.recv().unwrap();

        let PreloadReservation::Join { attempt_id } = engine
            .reserve_or_join_preload("model-a")
            .expect("preload must join active dictation load")
        else {
            panic!("expected Join reservation when dictation load is already active");
        };
        let eng_wait = engine.clone();
        let wait_thread = std::thread::spawn(move || eng_wait.wait_for_attempt("model-a", attempt_id));

        std::thread::sleep(std::time::Duration::from_millis(20));
        release_tx.send(()).unwrap();
        assert!(tx_thread.join().unwrap().is_ok());
        assert_eq!(
            wait_thread.join().unwrap().unwrap(),
            ExecutionBackend::DirectML
        );
        assert_eq!(load_count.load(Ordering::Acquire), 1);
        assert!(engine.is_loaded("model-a"));
    }

    #[test]
    fn panic_inside_native_loader_clears_pending_attempt_and_wakes_waiters() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let PreloadReservation::Start {
            attempt_id,
            prefer_gpu,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation");
        };
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (panic_tx, panic_rx) = std::sync::mpsc::channel();

        let eng_load = engine.clone();
        let loader_thread = std::thread::spawn(move || {
            eng_load.preload_attempt_with("model-a", attempt_id, prefer_gpu, false, |_root, _id, _gpu| {
                entered_tx.send(()).unwrap();
                panic_rx.recv().unwrap();
                panic!("simulated native loader panic");
            })
        });
        entered_rx.recv().unwrap();

        let PreloadReservation::Join { attempt_id: joined_id } =
            engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Join reservation");
        };
        assert_eq!(joined_id, attempt_id);

        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let eng_wait = engine.clone();
        let waiter_thread = std::thread::spawn(move || {
            let res = eng_wait.wait_for_attempt("model-a", joined_id);
            let _ = done_tx.send(res);
        });

        std::thread::sleep(std::time::Duration::from_millis(20));
        panic_tx.send(()).unwrap();
        assert!(loader_thread.join().is_err());

        let waiter_res = done_rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .expect("waiter must wake up when loader unwinds");
        assert!(waiter_res.is_err());
        waiter_thread.join().unwrap();

        {
            let meta = engine.slot_meta.lock().unwrap();
            assert!(meta.pending_attempt.is_none());
            assert_eq!(meta.in_flight_native_loads, 0);
        }
        assert!(matches!(
            engine.reserve_or_join_preload("model-a").unwrap(),
            PreloadReservation::Start {
                prefer_gpu: true,
                ..
            }
        ));
    }

    #[test]
    fn evicting_previous_model_does_not_block_metadata_queries_or_cancellation() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let (drop_entered_tx, drop_entered_rx) = std::sync::mpsc::channel();
        let (drop_release_tx, drop_release_rx) = std::sync::mpsc::channel();

        let PreloadReservation::Start {
            attempt_id: a_old,
            prefer_gpu: gpu_old,
        } = engine.reserve_or_join_preload("model-old").unwrap()
        else {
            panic!("expected Start reservation a_old");
        };
        engine
            .preload_attempt_with("model-old", a_old, gpu_old, false, move |_root, id, _gpu| {
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(Some(TestDropHook(Some(Box::new(move || {
                        drop_entered_tx.send(()).unwrap();
                        drop_release_rx.recv().unwrap();
                    }))))),
                })
            })
            .unwrap();

        let PreloadReservation::Start {
            attempt_id: a_new,
            prefer_gpu: gpu_new,
        } = engine.reserve_or_join_preload("model-new").unwrap()
        else {
            panic!("expected Start reservation a_new");
        };
        let eng_new = engine.clone();
        let new_thread = std::thread::spawn(move || {
            eng_new.preload_attempt_with("model-new", a_new, gpu_new, false, |_root, id, _gpu| {
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });

        drop_entered_rx.recv().unwrap();
        assert!(engine.loaded_model_id().is_none());
        assert!(!engine.is_loaded("model-old"));
        assert!(engine.active_backend().is_none());
        engine.cancel_preload_attempt(999_999);

        drop_release_tx.send(()).unwrap();
        assert!(matches!(new_thread.join().unwrap(), Ok(ExecutionBackend::Cpu)));
        assert!(engine.is_loaded("model-new"));
    }

    #[test]
    fn selecting_another_model_waits_for_in_progress_transcription_load() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let (a_entered_tx, a_entered_rx) = std::sync::mpsc::channel();
        let (a_release_tx, a_release_rx) = std::sync::mpsc::channel();
        let (tx_done_tx, tx_done_rx) = std::sync::mpsc::channel();
        let b_started = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let b_gpu = Arc::new(std::sync::atomic::AtomicBool::new(false));

        let eng_tx = engine.clone();
        let tx_thread = std::thread::spawn(move || {
            let _tx_guard = eng_tx.begin_active_transcription().unwrap();
            eng_tx
                .ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, |_root, id, _gpu| {
                    a_entered_tx.send(()).unwrap();
                    a_release_rx.recv().unwrap();
                    Ok(CachedSttSlot {
                        model_id: id.to_string(),
                        backend: ExecutionBackend::DirectML,
                        model: LoadedSttModel::Stub(None),
                    })
                })
                .unwrap();
            let guard = eng_tx.slot.lock().unwrap();
            assert_eq!(guard.as_ref().unwrap().model_id, "model-a");
            tx_done_tx.send(()).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(25));
            assert_eq!(guard.as_ref().unwrap().model_id, "model-a");
        });
        a_entered_rx.recv().unwrap();

        let PreloadReservation::Start {
            attempt_id: attempt_b,
            prefer_gpu: gpu_b,
        } = engine.reserve_or_join_preload("model-b").unwrap()
        else {
            panic!("expected Start reservation for model-b");
        };
        let eng_b = engine.clone();
        let b_started_clone = Arc::clone(&b_started);
        let b_gpu_clone = Arc::clone(&b_gpu);
        let b_thread = std::thread::spawn(move || {
            eng_b.preload_attempt_with("model-b", attempt_b, gpu_b, false, |_root, id, prefer_gpu| {
                b_started_clone.store(true, Ordering::Release);
                b_gpu_clone.store(prefer_gpu, Ordering::Release);
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: if prefer_gpu {
                        ExecutionBackend::DirectML
                    } else {
                        ExecutionBackend::Cpu
                    },
                    model: LoadedSttModel::Stub(None),
                })
            })
        });

        std::thread::sleep(std::time::Duration::from_millis(25));
        assert!(
            !b_started.load(Ordering::Acquire),
            "background preload B must wait while transcription A is loading"
        );

        a_release_tx.send(()).unwrap();
        tx_done_rx.recv().unwrap();
        tx_thread.join().unwrap();

        let res_b = b_thread.join().unwrap().unwrap();
        assert_eq!(res_b, ExecutionBackend::DirectML);
        assert!(b_gpu.load(Ordering::Acquire));
        assert!(engine.is_loaded("model-b"));
    }

    #[test]
    fn cancelled_background_preload_waiting_on_transcription_wakes_immediately() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let (a_entered_tx, a_entered_rx) = std::sync::mpsc::channel();
        let (a_release_tx, a_release_rx) = std::sync::mpsc::channel();
        let (b_done_tx, b_done_rx) = std::sync::mpsc::channel();

        let eng_tx = engine.clone();
        let tx_thread = std::thread::spawn(move || {
            let _tx_guard = eng_tx.begin_active_transcription().unwrap();
            eng_tx.ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, |_root, id, _gpu| {
                a_entered_tx.send(()).unwrap();
                a_release_rx.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        a_entered_rx.recv().unwrap();

        let PreloadReservation::Start {
            attempt_id: attempt_b,
            prefer_gpu: gpu_b,
        } = engine.reserve_or_join_preload("model-b").unwrap()
        else {
            panic!("expected Start reservation for model-b");
        };
        let eng_b = engine.clone();
        let b_thread = std::thread::spawn(move || {
            let res = eng_b.preload_attempt_with("model-b", attempt_b, gpu_b, false, |_root, id, _gpu| {
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            });
            let _ = b_done_tx.send(res);
        });

        std::thread::sleep(std::time::Duration::from_millis(20));
        engine.cancel_preload_attempt(attempt_b);

        let b_res = b_done_rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .expect("cancelled background preload must wake immediately");
        assert!(b_res.is_err());
        b_thread.join().unwrap();

        a_release_tx.send(()).unwrap();
        assert!(tx_thread.join().unwrap().is_ok());
        assert!(engine.is_loaded("model-a"));
    }

    #[test]
    fn transcription_gives_up_on_a_stuck_preload_and_loads_the_model_itself() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let PreloadReservation::Start { attempt_id, prefer_gpu } =
            engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation");
        };
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let stub = |id: &str| CachedSttSlot {
            model_id: id.to_string(),
            backend: ExecutionBackend::Cpu,
            model: LoadedSttModel::Stub(None),
        };
        let eng_bg = engine.clone();
        let stuck = std::thread::spawn(move || {
            eng_bg.preload_attempt_with("model-a", attempt_id, prefer_gpu, false, |_root, id, _gpu| {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(stub(id))
            })
        });
        entered_rx.recv().unwrap();

        engine
            .ensure_loaded_for_transcription_with(
                "model-a",
                std::time::Duration::from_millis(30),
                |_root, id, gpu| {
                    assert!(!gpu, "the stuck load still has the GPU");
                    Ok(stub(id))
                },
            )
            .unwrap();
        assert!(engine.is_loaded("model-a"));

        release_tx.send(()).unwrap();
        assert!(stuck.join().unwrap().is_err(), "the late result is thrown away");
        assert!(engine.is_loaded("model-a"));
    }

    #[test]
    fn promoting_sleeping_preload_for_transcription_wakes_and_completes() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let tx_hold = engine.begin_active_transcription().unwrap();
        let PreloadReservation::Start {
            attempt_id,
            prefer_gpu,
        } = engine.reserve_or_join_preload("model-a").unwrap()
        else {
            panic!("expected Start reservation");
        };

        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let eng_bg = engine.clone();
        let bg_done = done_tx.clone();
        let bg_thread = std::thread::spawn(move || {
            let res = eng_bg.preload_attempt_with("model-a", attempt_id, prefer_gpu, false, |_root, id, _gpu| {
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            });
            let _ = bg_done.send(("bg", res.is_ok()));
        });

        // Let the background preload sleep on `active_transcriptions > 0`, then promote it
        // while `tx_hold` is still active so only the promotion wakeup can unblock it.
        std::thread::sleep(std::time::Duration::from_millis(25));
        let eng_tx = engine.clone();
        let tx_done = done_tx.clone();
        let tx_thread = std::thread::spawn(move || {
            let res = eng_tx.ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, |_root, _id, _gpu| {
                panic!("promotion should join existing preload");
            });
            let _ = tx_done.send(("tx", res.is_ok()));
        });

        let first = done_rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .expect("promoted preload must wake promptly");
        let second = done_rx
            .recv_timeout(std::time::Duration::from_secs(2))
            .expect("promoted transcription waiter must wake promptly");
        assert!(first.1 && second.1);
        drop(tx_hold);
        bg_thread.join().unwrap();
        tx_thread.join().unwrap();
        assert!(engine.is_loaded("model-a"));
    }

    #[test]
    fn unload_if_prevents_in_flight_transcription_load_from_installing_deleted_model() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        let eng_tx = engine.clone();
        let tx_thread = std::thread::spawn(move || {
            eng_tx.ensure_loaded_for_transcription_with("model-a", TRANSCRIPTION_JOIN_TIMEOUT, |_root, id, _gpu| {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                Ok(CachedSttSlot {
                    model_id: id.to_string(),
                    backend: ExecutionBackend::Cpu,
                    model: LoadedSttModel::Stub(None),
                })
            })
        });
        entered_rx.recv().unwrap();

        engine.unload_if("model-a");
        release_tx.send(()).unwrap();

        assert!(tx_thread.join().unwrap().is_err());
        assert!(!engine.is_loaded("model-a"));
    }

    #[test]
    fn resolve_cpu_thread_count_prefers_p_cores_and_clamps() {
        assert_eq!(resolve_cpu_thread_count(Some(4), Some(8), 16), 4);
        assert_eq!(resolve_cpu_thread_count(None, Some(6), 12), 6);
        assert_eq!(resolve_cpu_thread_count(Some(0), None, 12), 6);
        assert_eq!(resolve_cpu_thread_count(None, None, 20), 8);
        assert_eq!(resolve_cpu_thread_count(None, None, 0), 1);
        assert!((1..=8).contains(&optimal_cpu_thread_count()));
    }

    fn fake_processor_core_record(size: u32, eff: u8) -> Vec<u8> {
        let mut rec = vec![0u8; size as usize];
        rec[0..4].copy_from_slice(&RELATION_PROCESSOR_CORE.to_le_bytes());
        rec[4..8].copy_from_slice(&size.to_le_bytes());
        if (size as usize) > PROCESSOR_EFFICIENCY_CLASS_OFFSET {
            rec[PROCESSOR_EFFICIENCY_CLASS_OFFSET] = eff;
        }
        rec
    }

    #[test]
    fn parse_processor_core_topology_handles_48_byte_records_and_malformed_bounds() {
        let mut four_homogeneous = Vec::new();
        for _ in 0..4 {
            four_homogeneous.extend(fake_processor_core_record(48, 0));
        }
        assert_eq!(four_homogeneous.len(), 192);
        assert_eq!(parse_processor_core_topology(&four_homogeneous), (None, Some(4)));

        let mut six_heterogeneous = Vec::new();
        for _ in 0..4 {
            six_heterogeneous.extend(fake_processor_core_record(48, 1));
        }
        for _ in 0..2 {
            six_heterogeneous.extend(fake_processor_core_record(48, 0));
        }
        assert_eq!(
            parse_processor_core_topology(&six_heterogeneous),
            (Some(4), Some(6))
        );

        let mut non_core = vec![0u8; 24];
        non_core[0..4].copy_from_slice(&2i32.to_le_bytes());
        non_core[4..8].copy_from_slice(&24u32.to_le_bytes());
        assert_eq!(parse_processor_core_topology(&non_core), (None, None));
        assert_eq!(parse_processor_core_topology(&[0u8; 7]), (None, None));
        assert_eq!(parse_processor_core_topology(&[0u8; 8]), (None, None));
        let mut tiny_size = vec![0u8; 16];
        tiny_size[4..8].copy_from_slice(&4u32.to_le_bytes());
        assert_eq!(parse_processor_core_topology(&tiny_size), (None, None));
        let mut truncated = fake_processor_core_record(48, 1);
        truncated.pop();
        assert_eq!(parse_processor_core_topology(&truncated), (None, None));
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_processor_topology_offsets_match_sdk() {
        use windows::Win32::System::SystemInformation::{
            RelationProcessorCore, PROCESSOR_RELATIONSHIP,
            SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX,
        };
        assert_eq!(RelationProcessorCore.0, RELATION_PROCESSOR_CORE);
        assert_eq!(
            std::mem::offset_of!(SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX, Relationship),
            0
        );
        assert_eq!(
            std::mem::offset_of!(SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX, Size),
            4
        );
        assert_eq!(
            std::mem::offset_of!(SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX, Anonymous)
                + std::mem::offset_of!(PROCESSOR_RELATIONSHIP, EfficiencyClass),
            PROCESSOR_EFFICIENCY_CLASS_OFFSET
        );
    }

    #[test]
    fn nemotron_50s_cap_chunks_55s_audio_under_50s_per_slice() {
        let total = (TARGET_SAMPLE_RATE as usize) * 55;
        let samples = vec![0.01f32; total];
        let mut slice_lengths = Vec::new();
        let (txt, _) = transcribe_parakeet_chunks(&samples, 50, 50, |slice| {
            slice_lengths.push(slice.len());
            Ok((format!("seg{}", slice_lengths.len()), Vec::new()))
        })
        .unwrap();
        assert_eq!(txt, "seg1 seg2");
        assert!(
            slice_lengths.len() >= 2,
            "expected >= 2 chunks for 55s Nemotron input, got {}",
            slice_lengths.len()
        );
        for len in slice_lengths {
            assert!(
                len <= (TARGET_SAMPLE_RATE as usize) * 50,
                "slice length {len} exceeded 50s cap"
            );
        }
    }

    #[test]
    fn loaded_slot_token_changes_on_unload_and_reload_of_same_model() {
        let tmp = tempfile::tempdir().unwrap();
        let engine = LocalSttEngine::new(tmp.path().to_path_buf());
        assert_eq!(engine.loaded_slot_token(), None);

        engine.mark_loaded_stub_for_test("cohere-transcribe-2-nano-q8");
        let (id1, gen1) = engine.loaded_slot_token().unwrap();
        assert_eq!(id1, "cohere-transcribe-2-nano-q8");

        // Reloading / unloading same model ID bumps the generation token.
        engine.unload();
        assert_eq!(engine.loaded_slot_token(), None);

        engine.mark_loaded_stub_for_test("cohere-transcribe-2-nano-q8");
        let (id2, gen2) = engine.loaded_slot_token().unwrap();
        assert_eq!(id2, "cohere-transcribe-2-nano-q8");
        assert_ne!(gen1, gen2);
    }
}
