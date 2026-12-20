//! Dynamic Win32 FFI bindings and safe runtime wrapper for `transcribe.cpp` (`v0.6.0`),
//! powering Cohere Transcribe 2 and Cohere Transcribe 2 Nano with Vulkan GPU
//! acceleration and automatic CPU fallback.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::mem::{align_of, size_of, transmute_copy};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use anyhow::{Result, anyhow};
use tracing::{info, warn};
use windows::Win32::Foundation::HMODULE;
use windows::Win32::System::LibraryLoader::{
    GetProcAddress, LOAD_LIBRARY_SEARCH_DEFAULT_DIRS, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR,
    LoadLibraryExW,
};
use windows::core::{HSTRING, PCSTR};

use crate::audio::TARGET_SAMPLE_RATE;
use crate::models::stt::{ExecutionBackend, SttTimedToken};

const TRANSCRIBE_OK: c_int = 0;
const TRANSCRIBE_ERR_FILE_NOT_FOUND: c_int = 3;
const TRANSCRIBE_ERR_GGUF: c_int = 4;
const TRANSCRIBE_ERR_UNSUPPORTED_ARCH: c_int = 5;
const TRANSCRIBE_ERR_UNSUPPORTED_VARIANT: c_int = 6;
const TRANSCRIBE_ERR_OOM: c_int = 7;
const TRANSCRIBE_ERR_BACKEND: c_int = 8;
const TRANSCRIBE_ERR_OUTPUT_TRUNCATED: c_int = 18;
const TRANSCRIBE_ERR_OUTPUT_REPETITION: c_int = 19;

const TRANSCRIBE_ABI_MODEL_LOAD_PARAMS: c_int = 0;
const TRANSCRIBE_ABI_SESSION_PARAMS: c_int = 1;
const TRANSCRIBE_ABI_RUN_PARAMS: c_int = 2;
const TRANSCRIBE_ABI_CAPABILITIES: c_int = 4;
const TRANSCRIBE_ABI_WORD: c_int = 7;
const TRANSCRIBE_ABI_SESSION_LIMITS: c_int = 11;

const TRANSCRIBE_TASK_TRANSCRIBE: c_int = 0;
const TRANSCRIBE_TIMESTAMPS_WORD: c_int = 3;
const TRANSCRIBE_BACKEND_AUTO: c_int = 0;
const TRANSCRIBE_BACKEND_CPU: c_int = 1;
const TRANSCRIBE_BACKEND_CPU_ACCEL: c_int = 4;

pub(crate) const COHERE2_SUPPORTED_LANGUAGES: &[&str] = &[
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
];
pub(crate) const SHORT_CLIP_AUTO_DETECT_THRESHOLD_SECS: f64 = 4.0;
const MIN_PREPARED_SAMPLES: usize = 16_000;
const PREFERRED_LEADING_PADDING_SAMPLES: usize = 1_920;
pub(crate) const SILENCE_PEAK_FRAME_RMS_THRESHOLD: f32 = 3e-4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranscriptStyle {
    Clean,
    Verbatim,
}

impl TranscriptStyle {
    fn c_value(self) -> c_int {
        match self {
            Self::Verbatim => 1,
            Self::Clean => 2,
        }
    }
}

#[repr(C)]
struct TranscribeModelLoadParams {
    struct_size: u64,
    backend: c_int,
    device: *mut c_void,
    no_mmap: bool,
    metadata_only: bool,
}

#[repr(C)]
struct TranscribeSessionParams {
    struct_size: u64,
    n_threads: c_int,
    kv_type: c_int,
    n_ctx: i32,
}

#[repr(C)]
struct TranscribeRunParams {
    struct_size: u64,
    task: c_int,
    timestamps: c_int,
    pnc: c_int,
    itn: c_int,
    diarize: c_int,
    language: *const c_char,
    target_language: *const c_char,
    keep_special_tags: bool,
    family: *const c_void,
    spec_k_drafts: i32,
    vocabulary: *const *const c_char,
    n_vocabulary: i32,
    prompt: *const c_char,
    prefix: *const c_char,
    transcript_style: c_int,
}

#[repr(C)]
struct TranscribeCapabilities {
    struct_size: u64,
    native_sample_rate: i32,
    n_languages: c_int,
    languages: *const *const c_char,
    max_timestamp_kind: c_int,
    supports_language_detect: bool,
    supports_translate: bool,
    supports_streaming: bool,
    supports_spec_decode: bool,
    max_audio_ms: i64,
    n_translate_target_languages: c_int,
    translate_target_languages: *const *const c_char,
}

#[repr(C)]
struct TranscribeSessionLimits {
    struct_size: u64,
    effective_n_ctx: i32,
    effective_max_audio_ms: i64,
    max_kv_bytes: i64,
}

#[repr(C)]
struct TranscribeWord {
    struct_size: u64,
    t0_ms: i64,
    t1_ms: i64,
    seg_index: c_int,
    first_token: c_int,
    n_tokens: c_int,
    text: *const c_char,
}

#[repr(C)]
struct TranscribeModel {
    _private: [u8; 0],
}

#[repr(C)]
struct TranscribeSession {
    _private: [u8; 0],
}

#[derive(Clone, Copy)]
struct TranscribeApi {
    status_string: unsafe extern "C" fn(c_int) -> *const c_char,
    abi_struct_size: unsafe extern "C" fn(c_int) -> usize,
    abi_struct_align: unsafe extern "C" fn(c_int) -> usize,
    init_backends: unsafe extern "C" fn(*const c_char) -> c_int,
    model_load_params_init: unsafe extern "C" fn(*mut TranscribeModelLoadParams),
    session_params_init: unsafe extern "C" fn(*mut TranscribeSessionParams),
    run_params_init: unsafe extern "C" fn(*mut TranscribeRunParams),
    capabilities_init: unsafe extern "C" fn(*mut TranscribeCapabilities),
    session_limits_init: unsafe extern "C" fn(*mut TranscribeSessionLimits),
    word_init: unsafe extern "C" fn(*mut TranscribeWord),
    model_load_file: unsafe extern "C" fn(
        *const c_char,
        *const TranscribeModelLoadParams,
        *mut *mut TranscribeModel,
    ) -> c_int,
    model_free: unsafe extern "C" fn(*mut TranscribeModel),
    model_backend: unsafe extern "C" fn(*const TranscribeModel) -> *const c_char,
    model_get_capabilities:
        unsafe extern "C" fn(*const TranscribeModel, *mut TranscribeCapabilities) -> c_int,
    session_init: unsafe extern "C" fn(
        *mut TranscribeModel,
        *const TranscribeSessionParams,
        *mut *mut TranscribeSession,
    ) -> c_int,
    session_free: unsafe extern "C" fn(*mut TranscribeSession),
    session_get_limits:
        unsafe extern "C" fn(*const TranscribeSession, *mut TranscribeSessionLimits) -> c_int,
    run: unsafe extern "C" fn(
        *mut TranscribeSession,
        *const f32,
        c_int,
        *const TranscribeRunParams,
    ) -> c_int,
    full_text: unsafe extern "C" fn(*const TranscribeSession) -> *const c_char,
    detected_language: unsafe extern "C" fn(*const TranscribeSession) -> *const c_char,
    n_words: unsafe extern "C" fn(*const TranscribeSession) -> c_int,
    get_word: unsafe extern "C" fn(*const TranscribeSession, c_int, *mut TranscribeWord) -> c_int,
}

static TRANSCRIBE_API: OnceLock<std::result::Result<TranscribeApi, String>> = OnceLock::new();

unsafe fn load_sym<T: Copy>(module: HMODULE, name_nul: &'static [u8]) -> Result<T> {
    debug_assert_eq!(name_nul.last(), Some(&0));
    // SAFETY: `module` is a valid loaded DLL handle kept alive for the process lifetime,
    // and `name_nul` is a static NUL-terminated ASCII symbol name.
    let proc = unsafe { GetProcAddress(module, PCSTR::from_raw(name_nul.as_ptr())) }.ok_or_else(
        || {
            let label = String::from_utf8_lossy(&name_nul[..name_nul.len().saturating_sub(1)]);
            anyhow!("Missing symbol '{label}' in transcribe.dll")
        },
    )?;
    if size_of::<T>() != std::mem::size_of_val(&proc) {
        return Err(anyhow!("Unexpected function pointer size in transcribe_ffi"));
    }
    // SAFETY: caller supplies the exact C function pointer signature matching `transcribe.h`.
    Ok(unsafe { transmute_copy(&proc) })
}

fn candidate_dll_dirs(_models_root: &Path) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    #[cfg(any(test, debug_assertions))]
    if let Ok(env_dir) = std::env::var("RESONANT_TRANSCRIBE_DIR") {
        let trimmed = env_dir.trim();
        if !trimmed.is_empty() {
            dirs.push(PathBuf::from(trimmed));
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            dirs.push(exe_dir.join("transcribe"));
            #[cfg(any(test, debug_assertions))]
            dirs.push(exe_dir.to_path_buf());
        }
    }
    #[cfg(any(test, debug_assertions))]
    {
        if let Some(data_dir) = _models_root.parent() {
            dirs.push(data_dir.join("runtime").join("transcribe-0.6.0"));
        }
        let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
        dirs.push(manifest_dir.join("dist").join("Resonant").join("transcribe"));
        dirs.push(
            manifest_dir
                .join(".cache")
                .join("transcribe-0.6.0")
                .join("transcribe-native-windows-x86_64-cpu-vulkan"),
        );
    }
    dirs
}

fn find_transcribe_dll(models_root: &Path) -> Option<PathBuf> {
    candidate_dll_dirs(models_root)
        .into_iter()
        .map(|d| d.join("transcribe.dll"))
        .find(|p| p.is_file())
}

fn normalize_dll_path(path: &Path) -> Result<PathBuf> {
    let canonical = std::fs::canonicalize(path)
        .map_err(|e| anyhow!("Failed to resolve {}: {e}", path.display()))?;
    let raw = canonical.to_string_lossy();
    if let Some(unc) = raw.strip_prefix(r"\\?\UNC\") {
        return Ok(PathBuf::from(format!(r"\\{unc}")));
    }
    if let Some(local) = raw.strip_prefix(r"\\?\") {
        return Ok(PathBuf::from(local));
    }
    Ok(canonical)
}

fn load_transcribe_api_uncached(models_root: &Path) -> Result<TranscribeApi> {
    let raw_dll_path = find_transcribe_dll(models_root).ok_or_else(|| {
        let searched: Vec<String> = candidate_dll_dirs(models_root)
            .into_iter()
            .map(|p| p.display().to_string())
            .collect();
        anyhow!(
            "Cohere Transcribe 2 runtime (transcribe.dll) was not found. Searched: {}. Reinstall Resonant or run Windows/scripts/build_windows.ps1.",
            searched.join(", ")
        )
    })?;
    let dll_path = normalize_dll_path(&raw_dll_path)?;
    let dll_dir = dll_path
        .parent()
        .ok_or_else(|| anyhow!("Invalid transcribe.dll path {}", dll_path.display()))?;

    let wide_path = HSTRING::from(dll_path.as_os_str());
    // SAFETY: `wide_path` is a canonicalized absolute null-terminated UTF-16 path to an
    // existing DLL; `LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS`
    // resolves sibling `ggml*.dll` files strictly from `dll_dir`.
    let module = unsafe {
        LoadLibraryExW(
            &wide_path,
            None,
            LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS,
        )
    }
    .map_err(|e| anyhow!("Failed to load {}: {e}", dll_path.display()))?;

    // SAFETY: symbol names and signatures match `transcribe.h` v0.6.0, verified by ABI struct
    // size and alignment checks immediately below. Module handle is intentionally leaked for
    // process lifetime.
    let api = unsafe {
        TranscribeApi {
            status_string: load_sym(module, b"transcribe_status_string\0")?,
            abi_struct_size: load_sym(module, b"transcribe_abi_struct_size\0")?,
            abi_struct_align: load_sym(module, b"transcribe_abi_struct_align\0")?,
            init_backends: load_sym(module, b"transcribe_init_backends\0")?,
            model_load_params_init: load_sym(module, b"transcribe_model_load_params_init\0")?,
            session_params_init: load_sym(module, b"transcribe_session_params_init\0")?,
            run_params_init: load_sym(module, b"transcribe_run_params_init\0")?,
            capabilities_init: load_sym(module, b"transcribe_capabilities_init\0")?,
            session_limits_init: load_sym(module, b"transcribe_session_limits_init\0")?,
            word_init: load_sym(module, b"transcribe_word_init\0")?,
            model_load_file: load_sym(module, b"transcribe_model_load_file\0")?,
            model_free: load_sym(module, b"transcribe_model_free\0")?,
            model_backend: load_sym(module, b"transcribe_model_backend\0")?,
            model_get_capabilities: load_sym(module, b"transcribe_model_get_capabilities\0")?,
            session_init: load_sym(module, b"transcribe_session_init\0")?,
            session_free: load_sym(module, b"transcribe_session_free\0")?,
            session_get_limits: load_sym(module, b"transcribe_session_get_limits\0")?,
            run: load_sym(module, b"transcribe_run\0")?,
            full_text: load_sym(module, b"transcribe_full_text\0")?,
            detected_language: load_sym(module, b"transcribe_detected_language\0")?,
            n_words: load_sym(module, b"transcribe_n_words\0")?,
            get_word: load_sym(module, b"transcribe_get_word\0")?,
        }
    };

    verify_abi_struct_sizes(&api)?;

    let dir_utf8 = CString::new(dll_dir.to_string_lossy().as_bytes())
        .map_err(|_| anyhow!("transcribe.dll directory path contains an interior NUL byte"))?;
    // SAFETY: `dir_utf8` is a valid NUL-terminated UTF-8 path to the DLL directory.
    let init_status = unsafe { (api.init_backends)(dir_utf8.as_ptr()) };
    if init_status != TRANSCRIBE_OK {
        return Err(anyhow!(
            "Failed to initialize transcribe.cpp backends from {}: {}",
            dll_dir.display(),
            status_description(&api, init_status)
        ));
    }
    info!(dir = %dll_dir.display(), "Initialized transcribe.cpp v0.6.0 runtime");
    Ok(api)
}

fn verify_abi_struct_sizes(api: &TranscribeApi) -> Result<()> {
    let checks: [(&str, c_int, usize, usize); 6] = [
        (
            "transcribe_model_load_params",
            TRANSCRIBE_ABI_MODEL_LOAD_PARAMS,
            size_of::<TranscribeModelLoadParams>(),
            align_of::<TranscribeModelLoadParams>(),
        ),
        (
            "transcribe_session_params",
            TRANSCRIBE_ABI_SESSION_PARAMS,
            size_of::<TranscribeSessionParams>(),
            align_of::<TranscribeSessionParams>(),
        ),
        (
            "transcribe_run_params",
            TRANSCRIBE_ABI_RUN_PARAMS,
            size_of::<TranscribeRunParams>(),
            align_of::<TranscribeRunParams>(),
        ),
        (
            "transcribe_capabilities",
            TRANSCRIBE_ABI_CAPABILITIES,
            size_of::<TranscribeCapabilities>(),
            align_of::<TranscribeCapabilities>(),
        ),
        (
            "transcribe_word",
            TRANSCRIBE_ABI_WORD,
            size_of::<TranscribeWord>(),
            align_of::<TranscribeWord>(),
        ),
        (
            "transcribe_session_limits",
            TRANSCRIBE_ABI_SESSION_LIMITS,
            size_of::<TranscribeSessionLimits>(),
            align_of::<TranscribeSessionLimits>(),
        ),
    ];
    for (name, which, rust_size, rust_align) in checks {
        // SAFETY: `abi_struct_size` and `abi_struct_align` read a static lookup table in `transcribe.dll`.
        let dll_size = unsafe { (api.abi_struct_size)(which) };
        let dll_align = unsafe { (api.abi_struct_align)(which) };
        if dll_size == 0 || dll_size != rust_size {
            return Err(anyhow!(
                "ABI struct size mismatch for {name}: transcribe.dll reports {dll_size} bytes, Rust expects {rust_size} bytes"
            ));
        }
        if dll_align == 0 || dll_align != rust_align {
            return Err(anyhow!(
                "ABI struct alignment mismatch for {name}: transcribe.dll reports {dll_align} bytes, Rust expects {rust_align} bytes"
            ));
        }
    }
    Ok(())
}

fn get_transcribe_api(models_root: &Path) -> Result<TranscribeApi> {
    let res = TRANSCRIBE_API
        .get_or_init(|| load_transcribe_api_uncached(models_root).map_err(|e| e.to_string()));
    match res {
        Ok(api) => Ok(*api),
        Err(msg) => Err(anyhow!("{msg}")),
    }
}

fn status_description(api: &TranscribeApi, status: c_int) -> String {
    // SAFETY: `transcribe_status_string` returns a static NUL-terminated string or NULL.
    let ptr = unsafe { (api.status_string)(status) };
    if ptr.is_null() {
        return format!("status {status}");
    }
    // SAFETY: returned string is static and NUL-terminated.
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

struct ChunkResult {
    text: String,
    detected_language: Option<String>,
    words: Vec<SttTimedToken>,
    was_truncated: bool,
}

enum ChunkError {
    Backend(String),
    Fatal(anyhow::Error),
}

pub struct Cohere2Model {
    api: TranscribeApi,
    model_path: PathBuf,
    model: *mut TranscribeModel,
    session: *mut TranscribeSession,
    active_backend_request: c_int,
    execution_backend: ExecutionBackend,
    effective_max_audio_ms: i64,
}

// SAFETY: `Cohere2Model` owns its `transcribe_model` and `transcribe_session` pointers exclusively
// and is only accessed while holding `LocalSttEngine`'s mutex.
unsafe impl Send for Cohere2Model {}

impl Drop for Cohere2Model {
    fn drop(&mut self) {
        self.free_native_handles();
    }
}

impl Cohere2Model {
    pub fn load(model_path: &Path, models_root: &Path) -> Result<(Self, ExecutionBackend)> {
        Self::load_with_gpu_preference(model_path, models_root, true)
    }

    pub fn load_with_gpu_preference(
        model_path: &Path,
        models_root: &Path,
        prefer_gpu: bool,
    ) -> Result<(Self, ExecutionBackend)> {
        let api = get_transcribe_api(models_root)?;
        let mut instance = Self {
            api,
            model_path: model_path.to_path_buf(),
            model: std::ptr::null_mut(),
            session: std::ptr::null_mut(),
            active_backend_request: TRANSCRIBE_BACKEND_CPU,
            execution_backend: ExecutionBackend::Cpu,
            effective_max_audio_ms: 0,
        };
        instance.load_model_and_session(prefer_gpu)?;
        let backend = instance.execution_backend;
        Ok((instance, backend))
    }

    pub fn execution_backend(&self) -> ExecutionBackend {
        self.execution_backend
    }

    pub fn is_usable(&self) -> bool {
        !self.model.is_null() && !self.session.is_null()
    }

    pub fn transcribe(
        &mut self,
        samples_16k_mono: &[f32],
        language: Option<&str>,
        primed_languages: &[String],
        style: TranscriptStyle,
    ) -> Result<(String, Vec<SttTimedToken>, ExecutionBackend, Option<String>)> {
        let Some(prepared) = prepare_input_samples(samples_16k_mono) else {
            return Ok((String::new(), Vec::new(), self.execution_backend, None));
        };

        let raw_duration_secs = prepared.original_count as f64 / TARGET_SAMPLE_RATE as f64;
        let hint = resolved_language_hint(language, raw_duration_secs, primed_languages);

        let max_chunk_samples = if self.effective_max_audio_ms > 0 {
            let headroom_samples = 16_000usize;
            let budget_samples = ((self.effective_max_audio_ms as f64) * 16.0) as usize;
            budget_samples.saturating_sub(headroom_samples).max(32_000)
        } else {
            prepared.samples.len()
        };

        let ranges = split_audio_ranges(&prepared.samples, max_chunk_samples, TARGET_SAMPLE_RATE as usize);
        let mut chunk_texts = Vec::with_capacity(ranges.len());
        let mut all_words = Vec::new();
        let mut detected_language: Option<String> = None;

        for (start, end) in &ranges {
            let slice = &prepared.samples[*start..*end];
            let chunk_duration = slice.len() as f64 / TARGET_SAMPLE_RATE as f64;
            let effective_hint = if let Some(explicit) = hint.as_deref() {
                Some(explicit.to_string())
            } else if chunk_duration < SHORT_CLIP_AUTO_DETECT_THRESHOLD_SECS {
                detected_language
                    .as_deref()
                    .filter(|c| COHERE2_SUPPORTED_LANGUAGES.contains(c))
                    .map(str::to_string)
            } else {
                None
            };

            let chunk_offset_secs = *start as f32 / TARGET_SAMPLE_RATE as f32;
            let chunk_result = self.execute_chunk_recovering_truncation(
                slice,
                effective_hint.as_deref(),
                style,
                3,
            )?;
            if detected_language.is_none() {
                detected_language = chunk_result.detected_language;
            }
            let trimmed = chunk_result.text.trim();
            if !trimmed.is_empty() {
                chunk_texts.push(trimmed.to_string());
            }
            for mut word in chunk_result.words {
                word.start += chunk_offset_secs;
                word.end += chunk_offset_secs;
                all_words.push(word);
            }
        }

        let joined_text = join_chunk_texts(&chunk_texts);
        let adjusted_tokens = normalize_padded_tokens(
            all_words,
            prepared.original_count,
            prepared.leading_padding_count,
        );
        Ok((
            joined_text,
            adjusted_tokens,
            self.execution_backend,
            detected_language,
        ))
    }

    fn free_native_handles(&mut self) {
        if !self.session.is_null() {
            // SAFETY: `self.session` is exclusively owned and not used concurrently.
            unsafe { (self.api.session_free)(self.session) };
            self.session = std::ptr::null_mut();
        }
        if !self.model.is_null() {
            // SAFETY: `self.session` was already freed above.
            unsafe { (self.api.model_free)(self.model) };
            self.model = std::ptr::null_mut();
        }
    }

    fn load_model_and_session(&mut self, prefer_gpu: bool) -> Result<()> {
        self.free_native_handles();

        let candidates: &[c_int] = if prefer_gpu {
            &[
                TRANSCRIBE_BACKEND_AUTO,
                TRANSCRIBE_BACKEND_CPU_ACCEL,
                TRANSCRIBE_BACKEND_CPU,
            ]
        } else {
            &[TRANSCRIBE_BACKEND_CPU_ACCEL, TRANSCRIBE_BACKEND_CPU]
        };

        let path_cstr = CString::new(self.model_path.to_string_lossy().as_bytes())
            .map_err(|_| anyhow!("Model path {} contains an interior NUL byte", self.model_path.display()))?;

        let mut loaded_model: *mut TranscribeModel = std::ptr::null_mut();
        let mut created_session: *mut TranscribeSession = std::ptr::null_mut();
        let mut resolved_request = TRANSCRIBE_BACKEND_CPU;
        let mut last_err: Option<anyhow::Error> = None;

        for &backend in candidates {
            // SAFETY: `load_params` is zero-initialized then stamped by `transcribe_model_load_params_init`.
            let mut load_params = unsafe { std::mem::zeroed::<TranscribeModelLoadParams>() };
            // SAFETY: valid pointer to `TranscribeModelLoadParams` matching verified ABI size.
            unsafe { (self.api.model_load_params_init)(&mut load_params) };
            load_params.backend = backend;

            let mut candidate_model: *mut TranscribeModel = std::ptr::null_mut();
            // SAFETY: `path_cstr` and `load_params` remain valid for the duration of the call.
            let status = unsafe {
                (self.api.model_load_file)(path_cstr.as_ptr(), &load_params, &mut candidate_model)
            };
            if status != TRANSCRIBE_OK || candidate_model.is_null() {
                if !candidate_model.is_null() {
                    // SAFETY: clean up partial native model if returned alongside error status.
                    unsafe { (self.api.model_free)(candidate_model) };
                }
                let detail = status_description(&self.api, status);
                match status {
                    TRANSCRIBE_ERR_GGUF
                    | TRANSCRIBE_ERR_FILE_NOT_FOUND
                    | TRANSCRIBE_ERR_UNSUPPORTED_ARCH
                    | TRANSCRIBE_ERR_UNSUPPORTED_VARIANT => {
                        return Err(anyhow!(
                            "Cohere Transcribe 2 model file {} is invalid or missing ({detail}). Delete and redownload it.",
                            self.model_path.display()
                        ));
                    }
                    TRANSCRIBE_ERR_BACKEND | TRANSCRIBE_ERR_OOM => {
                        warn!(backend, detail = %detail, "transcribe.cpp backend unavailable during load; falling back");
                        last_err = Some(anyhow!("Cohere Transcribe 2 compute backend unavailable ({detail})"));
                        continue;
                    }
                    _ => {
                        return Err(anyhow!("Unable to load Cohere Transcribe 2 model ({detail})"));
                    }
                }
            }

            // SAFETY: `session_params` initialized via `transcribe_session_params_init`.
            let mut session_params = unsafe { std::mem::zeroed::<TranscribeSessionParams>() };
            // SAFETY: valid pointer matching verified ABI size.
            unsafe { (self.api.session_params_init)(&mut session_params) };
            session_params.n_threads = crate::models::stt::optimal_cpu_thread_count() as c_int;

            let mut candidate_session: *mut TranscribeSession = std::ptr::null_mut();
            // SAFETY: `candidate_model` is non-null and valid.
            let sess_status = unsafe {
                (self.api.session_init)(candidate_model, &session_params, &mut candidate_session)
            };
            if sess_status == TRANSCRIBE_OK && !candidate_session.is_null() {
                loaded_model = candidate_model;
                created_session = candidate_session;
                resolved_request = backend;
                break;
            }
            if !candidate_session.is_null() {
                // SAFETY: free partial session before freeing model.
                unsafe { (self.api.session_free)(candidate_session) };
            }
            // SAFETY: `candidate_model` is valid and has no live session.
            unsafe { (self.api.model_free)(candidate_model) };
            let detail = status_description(&self.api, sess_status);
            if sess_status == TRANSCRIBE_ERR_BACKEND || sess_status == TRANSCRIBE_ERR_OOM {
                warn!(backend, detail = %detail, "transcribe.cpp session init failed; falling back");
                last_err = Some(anyhow!("Unable to initialize Cohere Transcribe 2 session ({detail})"));
                continue;
            }
            return Err(anyhow!(
                "Unable to initialize Cohere Transcribe 2 session ({detail})"
            ));
        }

        if loaded_model.is_null() || created_session.is_null() {
            return Err(last_err
                .unwrap_or_else(|| anyhow!("Unable to load Cohere Transcribe 2 model")));
        }

        self.model = loaded_model;
        self.session = created_session;
        self.active_backend_request = resolved_request;
        self.effective_max_audio_ms = query_max_audio_ms(&self.api, loaded_model, created_session);
        self.execution_backend = detect_execution_backend(&self.api, loaded_model);

        info!(
            backend = %self.execution_backend,
            max_audio_ms = self.effective_max_audio_ms,
            "Loaded Cohere Transcribe 2 via transcribe.cpp"
        );
        Ok(())
    }

    fn execute_chunk_recovering_truncation(
        &mut self,
        slice: &[f32],
        language_hint: Option<&str>,
        style: TranscriptStyle,
        remaining_depth: usize,
    ) -> Result<ChunkResult> {
        if is_silent_audio(slice) && !crate::audio::quiet_speech::is_eligible(slice) {
            return Ok(ChunkResult {
                text: String::new(),
                detected_language: None,
                words: Vec::new(),
                was_truncated: false,
            });
        }
        let initial = self.execute_chunk_with_cpu_fallback(slice, language_hint, style)?;
        if !initial.was_truncated {
            return Ok(initial);
        }

        let continuation_start = truncation_continuation_start_sample(slice.len(), &initial.words);
        if remaining_depth > 0 {
            if let Some(next_sample) = continuation_start {
                let tail_slice = &slice[next_sample..];
                let tail_hint = language_hint.or(initial.detected_language.as_deref());
                let tail = self.execute_chunk_recovering_truncation(
                    tail_slice,
                    tail_hint,
                    style,
                    remaining_depth - 1,
                )?;
                let offset_secs = next_sample as f32 / TARGET_SAMPLE_RATE as f32;
                let mut stitched_words = initial.words;
                for mut w in tail.words {
                    w.start += offset_secs;
                    w.end += offset_secs;
                    stitched_words.push(w);
                }
                return Ok(ChunkResult {
                    text: join_chunk_texts(&[initial.text, tail.text]),
                    detected_language: initial.detected_language.or(tail.detected_language),
                    words: stitched_words,
                    was_truncated: false,
                });
            }

            if should_bisect_truncated_chunk(slice.len(), continuation_start) {
                let split_cap = (slice.len() / 2 + 8_000).max(2 * 16_000);
                let sub_ranges = split_audio_ranges(slice, split_cap, TARGET_SAMPLE_RATE as usize);
                if sub_ranges.len() > 1 {
                    let mut sub_texts = Vec::new();
                    let mut sub_words = Vec::new();
                    let mut detected: Option<String> = None;
                    for (sub_start, sub_end) in sub_ranges {
                        let sub_hint = language_hint.or(detected.as_deref());
                        let sub_res = self.execute_chunk_recovering_truncation(
                            &slice[sub_start..sub_end],
                            sub_hint,
                            style,
                            remaining_depth - 1,
                        )?;
                        if detected.is_none() {
                            detected = sub_res.detected_language;
                        }
                        let trimmed = sub_res.text.trim();
                        if !trimmed.is_empty() {
                            sub_texts.push(trimmed.to_string());
                        }
                        let offset_sec = sub_start as f32 / TARGET_SAMPLE_RATE as f32;
                        for mut w in sub_res.words {
                            w.start += offset_sec;
                            w.end += offset_sec;
                            sub_words.push(w);
                        }
                    }
                    return Ok(ChunkResult {
                        text: join_chunk_texts(&sub_texts),
                        detected_language: detected,
                        words: sub_words,
                        was_truncated: false,
                    });
                }
            }
        }

        Err(anyhow!(
            "Cohere Transcribe 2 transcript was incomplete (truncated or stopped by repetition)."
        ))
    }

    fn execute_chunk_with_cpu_fallback(
        &mut self,
        slice: &[f32],
        language_hint: Option<&str>,
        style: TranscriptStyle,
    ) -> Result<ChunkResult> {
        match self.execute_single_chunk(slice, language_hint, style) {
            Ok(res) => Ok(res),
            Err(ChunkError::Backend(detail))
                if self.active_backend_request != TRANSCRIBE_BACKEND_CPU
                    && self.active_backend_request != TRANSCRIBE_BACKEND_CPU_ACCEL =>
            {
                warn!(
                    detail = %detail,
                    "GPU runtime failure in transcribe.cpp; reloading Cohere Transcribe 2 on CPU"
                );
                self.load_model_and_session(false)?;
                match self.execute_single_chunk(slice, language_hint, style) {
                    Ok(res) => Ok(res),
                    Err(ChunkError::Backend(cpu_detail)) => Err(anyhow!(
                        "Cohere Transcribe 2 failed after CPU fallback ({cpu_detail})."
                    )),
                    Err(ChunkError::Fatal(err)) => Err(err),
                }
            }
            Err(ChunkError::Backend(detail)) => {
                Err(anyhow!("Cohere Transcribe 2 backend error ({detail})."))
            }
            Err(ChunkError::Fatal(err)) => Err(err),
        }
    }

    fn execute_single_chunk(
        &mut self,
        slice: &[f32],
        language_hint: Option<&str>,
        style: TranscriptStyle,
    ) -> std::result::Result<ChunkResult, ChunkError> {
        if self.session.is_null() || slice.is_empty() {
            return Err(ChunkError::Fatal(anyhow!(
                "Cohere Transcribe 2 session is not initialized"
            )));
        }
        let n_samples = c_int::try_from(slice.len())
            .map_err(|_| ChunkError::Fatal(anyhow!("Audio slice exceeds maximum C sample count")))?;

        let lang_cstr = match language_hint.map(str::trim).filter(|s| !s.is_empty()) {
            Some(lang) => Some(
                CString::new(lang)
                    .map_err(|_| ChunkError::Fatal(anyhow!("Invalid language code")))?,
            ),
            None => None,
        };

        // SAFETY: `params` is initialized via `transcribe_run_params_init` before setting fields.
        let mut params = unsafe { std::mem::zeroed::<TranscribeRunParams>() };
        // SAFETY: valid pointer matching verified ABI size.
        unsafe { (self.api.run_params_init)(&mut params) };
        params.task = TRANSCRIBE_TASK_TRANSCRIBE;
        params.timestamps = TRANSCRIBE_TIMESTAMPS_WORD;
        params.transcript_style = style.c_value();
        params.language = lang_cstr
            .as_ref()
            .map(|c| c.as_ptr())
            .unwrap_or(std::ptr::null());

        // SAFETY: `self.session`, `slice`, `params`, and `lang_cstr` remain valid across the call.
        let status = unsafe { (self.api.run)(self.session, slice.as_ptr(), n_samples, &params) };
        if status == TRANSCRIBE_ERR_BACKEND || status == TRANSCRIBE_ERR_OOM {
            return Err(ChunkError::Backend(status_description(&self.api, status)));
        }
        let truncated =
            status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION;
        if status != TRANSCRIBE_OK && !truncated {
            return Err(ChunkError::Fatal(anyhow!(
                "Cohere Transcribe 2 failed ({}).",
                status_description(&self.api, status)
            )));
        }

        // SAFETY: `self.session` is valid and completed `transcribe_run`.
        let text_ptr = unsafe { (self.api.full_text)(self.session) };
        let text = if text_ptr.is_null() {
            String::new()
        } else {
            // SAFETY: pointer owned by session until next run/free, copied immediately.
            unsafe { CStr::from_ptr(text_ptr) }
                .to_string_lossy()
                .into_owned()
        };

        // SAFETY: `self.session` is valid.
        let lang_ptr = unsafe { (self.api.detected_language)(self.session) };
        let detected_language = if lang_ptr.is_null() {
            None
        } else {
            // SAFETY: pointer owned by session, copied immediately.
            let raw = unsafe { CStr::from_ptr(lang_ptr) }.to_string_lossy();
            normalized_base_language_code(Some(raw.as_ref()))
        };

        // SAFETY: `self.session` is valid.
        let word_count = unsafe { (self.api.n_words)(self.session) }.max(0);
        let mut words = Vec::with_capacity(word_count as usize);
        for idx in 0..word_count {
            // SAFETY: `word` initialized by `transcribe_word_init` before each read.
            let mut word = unsafe { std::mem::zeroed::<TranscribeWord>() };
            // SAFETY: valid pointer matching verified ABI size.
            unsafe { (self.api.word_init)(&mut word) };
            // SAFETY: `idx` is within `0..word_count`.
            if unsafe { (self.api.get_word)(self.session, idx, &mut word) } == TRANSCRIBE_OK
                && !word.text.is_null()
            {
                // SAFETY: `word.text` is NUL-terminated for session lifetime.
                let raw_word = unsafe { CStr::from_ptr(word.text) }
                    .to_string_lossy()
                    .trim()
                    .to_string();
                if !raw_word.is_empty() {
                    let start = (word.t0_ms.max(0) as f32) / 1000.0;
                    let end = (word.t1_ms.max(word.t0_ms).max(0) as f32) / 1000.0;
                    words.push(SttTimedToken {
                        text: raw_word,
                        start,
                        end,
                    });
                }
            }
        }

        Ok(ChunkResult {
            text,
            detected_language,
            words,
            was_truncated: truncated,
        })
    }
}

fn detect_execution_backend(api: &TranscribeApi, model: *const TranscribeModel) -> ExecutionBackend {
    // SAFETY: `model` is valid and non-null.
    let ptr = unsafe { (api.model_backend)(model) };
    if ptr.is_null() {
        return ExecutionBackend::Cpu;
    }
    // SAFETY: returned string is static/model-owned and NUL-terminated.
    let name = unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .to_ascii_lowercase();
    if name.contains("vulkan") || name.contains("cuda") || name.contains("gpu") {
        ExecutionBackend::Vulkan
    } else {
        ExecutionBackend::Cpu
    }
}

fn query_max_audio_ms(
    api: &TranscribeApi,
    model: *const TranscribeModel,
    session: *const TranscribeSession,
) -> i64 {
    // SAFETY: initialized by `transcribe_session_limits_init`.
    let mut limits = unsafe { std::mem::zeroed::<TranscribeSessionLimits>() };
    // SAFETY: valid pointer matching verified ABI size.
    unsafe { (api.session_limits_init)(&mut limits) };
    // SAFETY: `session` is valid.
    if unsafe { (api.session_get_limits)(session, &mut limits) } == TRANSCRIBE_OK
        && limits.effective_max_audio_ms > 0
    {
        return limits.effective_max_audio_ms;
    }

    // SAFETY: initialized by `transcribe_capabilities_init`.
    let mut caps = unsafe { std::mem::zeroed::<TranscribeCapabilities>() };
    // SAFETY: valid pointer matching verified ABI size.
    unsafe { (api.capabilities_init)(&mut caps) };
    // SAFETY: `model` is valid.
    if unsafe { (api.model_get_capabilities)(model, &mut caps) } == TRANSCRIBE_OK
        && caps.max_audio_ms > 0
    {
        return caps.max_audio_ms;
    }
    0
}

struct PreparedSamples {
    original_count: usize,
    leading_padding_count: usize,
    samples: Vec<FloatSample>,
}

type FloatSample = f32;

fn prepare_input_samples(audio_samples: &[f32]) -> Option<PreparedSamples> {
    if audio_samples.is_empty() {
        return None;
    }
    let mut sanitized = Vec::with_capacity(audio_samples.len().max(MIN_PREPARED_SAMPLES));
    let mut has_usable = false;
    let mut peak = 0.0f32;
    for &sample in audio_samples {
        let s = if sample.is_finite() { sample } else { 0.0 };
        let mag = s.abs();
        if mag > 1e-7 {
            has_usable = true;
        }
        if mag > peak {
            peak = mag;
        }
        sanitized.push(s);
    }
    if !has_usable {
        return None;
    }
    if peak > 0.95 {
        let scale = 0.9 / peak;
        for s in &mut sanitized {
            *s *= scale;
        }
    }
    let original_count = sanitized.len();
    if original_count >= MIN_PREPARED_SAMPLES {
        return Some(PreparedSamples {
            original_count,
            leading_padding_count: 0,
            samples: sanitized,
        });
    }
    let total_padding = MIN_PREPARED_SAMPLES - original_count;
    let leading = PREFERRED_LEADING_PADDING_SAMPLES.min(total_padding / 2);
    let trailing = total_padding - leading;
    let mut padded = vec![0.0f32; leading];
    padded.extend_from_slice(&sanitized);
    padded.resize(leading + original_count + trailing, 0.0);
    Some(PreparedSamples {
        original_count,
        leading_padding_count: leading,
        samples: padded,
    })
}

fn normalize_padded_tokens(
    tokens: Vec<SttTimedToken>,
    original_count: usize,
    leading_padding_count: usize,
) -> Vec<SttTimedToken> {
    if tokens.is_empty() || original_count == 0 {
        return Vec::new();
    }
    let leading_offset = leading_padding_count as f32 / TARGET_SAMPLE_RATE as f32;
    let raw_duration = original_count as f32 / TARGET_SAMPLE_RATE as f32;
    let tolerance = 0.08f32;
    tokens
        .into_iter()
        .filter_map(|t| {
            let raw_start = t.start - leading_offset;
            let raw_end = t.end - leading_offset;
            if raw_end <= 0.0 || raw_start >= raw_duration || raw_end > raw_duration + tolerance {
                return None;
            }
            let clamped_start = raw_start.max(0.0).min(raw_duration);
            let clamped_end = raw_end.max(clamped_start).min(raw_duration);
            Some(SttTimedToken {
                text: t.text,
                start: clamped_start,
                end: clamped_end,
            })
        })
        .collect()
}

pub fn normalized_base_language_code(code: Option<&str>) -> Option<String> {
    let raw = code?.trim();
    if raw.is_empty() {
        return None;
    }
    let lower = raw.to_ascii_lowercase();
    if lower == "auto" {
        return None;
    }
    let base = lower.split(['-', '_']).next().unwrap_or(&lower);
    if base.is_empty() {
        None
    } else {
        Some(base.to_string())
    }
}

pub fn resolved_language_hint(
    language: Option<&str>,
    duration_seconds: f64,
    primed_languages: &[String],
) -> Option<String> {
    if let Some(explicit) = normalized_base_language_code(language) {
        return COHERE2_SUPPORTED_LANGUAGES
            .contains(&explicit.as_str())
            .then_some(explicit);
    }
    if duration_seconds >= SHORT_CLIP_AUTO_DETECT_THRESHOLD_SECS {
        return None;
    }
    let mut unique = Vec::new();
    for candidate in primed_languages {
        let Some(norm) = normalized_base_language_code(Some(candidate)) else {
            continue;
        };
        if COHERE2_SUPPORTED_LANGUAGES.contains(&norm.as_str()) && !unique.contains(&norm) {
            unique.push(norm);
        }
    }
    if unique.len() == 1 {
        unique.into_iter().next()
    } else {
        None
    }
}

fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3000..=0x303F
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xFF00..=0xFFEF
    )
}

pub(crate) fn should_insert_space(previous: &str, next: &str) -> bool {
    let (Some(prev_last), Some(next_first)) = (previous.chars().last(), next.chars().next())
    else {
        return false;
    };
    const LEADING_ATTACHED_PUNCT: &[char] = &[
        ',', '.', '!', '?', ';', ':', ')', ']', '}', '%', '\u{2019}', '\'',
    ];
    if LEADING_ATTACHED_PUNCT.contains(&next_first) {
        return false;
    }
    if is_cjk_char(prev_last) || is_cjk_char(next_first) {
        return false;
    }
    true
}

pub fn join_chunk_texts(parts: &[String]) -> String {
    let mut combined = String::new();
    for raw in parts {
        let part = raw.trim();
        if part.is_empty() {
            continue;
        }
        if should_insert_space(&combined, part) {
            combined.push(' ');
        }
        combined.push_str(part);
    }
    combined
}

fn frame_mean_square_excluding_peak(slice: &[f32]) -> f32 {
    let mut sum_sq = 0.0f64;
    let mut max_sq = 0.0f64;
    let mut finite_count = 0usize;
    for &s in slice {
        if s.is_finite() {
            let sq = (s as f64) * (s as f64);
            sum_sq += sq;
            if sq > max_sq {
                max_sq = sq;
            }
            finite_count += 1;
        }
    }
    if finite_count == 0 {
        return 0.0;
    }
    if finite_count == 1 {
        return sum_sq as f32;
    }
    ((sum_sq - max_sq) / (finite_count - 1) as f64) as f32
}

/// Returns `true` when every 20 ms window sits below `SILENCE_PEAK_FRAME_RMS_THRESHOLD`
/// (~-70 dBFS) after excluding each window's single largest sample, blocking digital
/// silence and isolated clicks while keeping quiet whispers.
pub(crate) fn is_silent_audio(samples: &[f32]) -> bool {
    if samples.is_empty() {
        return true;
    }
    let sample_rate = TARGET_SAMPLE_RATE as usize;
    let frame_size = (sample_rate / 50).max(1);
    let hop_size = (sample_rate / 100).max(1);
    let threshold_sq = SILENCE_PEAK_FRAME_RMS_THRESHOLD * SILENCE_PEAK_FRAME_RMS_THRESHOLD;
    if samples.len() < frame_size {
        return frame_mean_square_excluding_peak(samples) < threshold_sq;
    }
    let mut offset = 0usize;
    while offset + frame_size <= samples.len() {
        if frame_mean_square_excluding_peak(&samples[offset..offset + frame_size]) >= threshold_sq {
            return false;
        }
        offset += hop_size;
    }
    let tail_start = samples.len() - frame_size;
    if tail_start > offset - hop_size
        && frame_mean_square_excluding_peak(&samples[tail_start..]) >= threshold_sq
    {
        return false;
    }
    true
}

fn rms_energy(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum_sq: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
    (sum_sq / samples.len() as f64).sqrt() as f32
}

pub fn truncation_continuation_start_sample(
    slice_count: usize,
    words: &[SttTimedToken],
) -> Option<usize> {
    if words.is_empty() || slice_count == 0 {
        return None;
    }
    let max_end_secs = words.iter().map(|w| w.end).fold(0.0f32, f32::max).max(0.0);
    let next_sample = (max_end_secs as f64 * TARGET_SAMPLE_RATE as f64).round() as usize;
    let min_advance = (TARGET_SAMPLE_RATE as usize) / 5;
    let min_remaining = ((TARGET_SAMPLE_RATE as usize) * 2) / 5;
    if next_sample >= min_advance && slice_count.saturating_sub(next_sample) >= min_remaining {
        Some(next_sample)
    } else {
        None
    }
}

pub fn should_bisect_truncated_chunk(
    slice_count: usize,
    continuation_start: Option<usize>,
) -> bool {
    continuation_start.is_none() && slice_count >= 4 * (TARGET_SAMPLE_RATE as usize)
}

pub fn split_audio_ranges(
    samples: &[f32],
    max_chunk_samples: usize,
    sample_rate: usize,
) -> Vec<(usize, usize)> {
    if samples.is_empty() {
        return Vec::new();
    }
    if max_chunk_samples == 0 || samples.len() <= max_chunk_samples {
        return vec![(0, samples.len())];
    }

    let hop = (sample_rate / 20).max(1);
    let min_chunk = (max_chunk_samples / 2).min(2 * sample_rate);
    let search_span = (5 * sample_rate).min((max_chunk_samples / 4).max(hop));
    let mut ranges = Vec::new();
    let mut start = 0usize;

    while start < samples.len() {
        let remaining = samples.len() - start;
        if remaining <= max_chunk_samples {
            ranges.push((start, samples.len()));
            break;
        }

        let (window_low, window_high) = if remaining <= 2 * max_chunk_samples {
            let mid = start + remaining / 2;
            let half_span = (search_span / 2).max(hop);
            (
                (start + min_chunk).max(mid.saturating_sub(half_span)),
                (start + max_chunk_samples)
                    .min(samples.len().saturating_sub(min_chunk))
                    .min(mid + half_span),
            )
        } else {
            let hard_end = samples
                .len()
                .saturating_sub(min_chunk)
                .min(start + max_chunk_samples);
            (
                (start + min_chunk).max(hard_end.saturating_sub(search_span)),
                hard_end,
            )
        };

        let mut best_split = window_high.min(start + max_chunk_samples);
        if window_high.saturating_sub(window_low) >= hop {
            let mut best_rms = f32::MAX;
            let mut ws = window_low;
            while ws + hop <= window_high {
                let rms = rms_energy(&samples[ws..ws + hop]);
                if rms < best_rms {
                    best_rms = rms;
                    best_split = ws + hop / 2;
                }
                ws += hop;
            }
        }

        let upper_limit = samples
            .len()
            .saturating_sub(min_chunk)
            .max(start + 1);
        let split = best_split.max(start + min_chunk.max(1)).min(upper_limit);
        ranges.push((start, split));
        start = split;
    }

    ranges
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolved_language_hint_honors_explicit_and_short_clip_primed() {
        assert_eq!(
            resolved_language_hint(Some("de-DE"), 1.0, &[]),
            Some("de".to_string())
        );
        assert_eq!(resolved_language_hint(Some("hi"), 1.0, &[]), None);
        assert_eq!(
            resolved_language_hint(Some("auto"), 2.0, &["fr".into()]),
            Some("fr".to_string())
        );
        assert_eq!(
            resolved_language_hint(None, 2.0, &["en".into(), "de".into()]),
            None
        );
        assert_eq!(resolved_language_hint(None, 5.0, &["fr".into()]), None);
    }

    #[test]
    fn join_chunk_texts_avoids_punctuation_and_cjk_spaces() {
        assert_eq!(
            join_chunk_texts(&["Hello".into(), "world.".into()]),
            "Hello world."
        );
        assert_eq!(
            join_chunk_texts(&["Hello".into(), ", world!".into()]),
            "Hello, world!"
        );
        assert_eq!(join_chunk_texts(&["你好".into(), "世界".into()]), "你好世界");
    }

    #[test]
    fn truncation_continuation_and_bisection_match_swift_policy() {
        let words = vec![SttTimedToken {
            text: "hello".into(),
            start: 0.1,
            end: 1.5,
        }];
        assert_eq!(truncation_continuation_start_sample(48_000, &words), Some(24_000));
        assert_eq!(truncation_continuation_start_sample(25_000, &words), None);
        assert!(should_bisect_truncated_chunk(64_000, None));
        assert!(!should_bisect_truncated_chunk(48_000, None));
        assert!(!should_bisect_truncated_chunk(64_000, Some(24_000)));
    }

    #[test]
    fn split_audio_ranges_balances_tails_at_quiet_boundaries() {
        let mut samples = vec![0.4f32; 160_000];
        for s in &mut samples[78_000..82_000] {
            *s = 0.0;
        }
        let ranges = split_audio_ranges(&samples, 96_000, 16_000);
        assert_eq!(ranges.len(), 2);
        assert_eq!(ranges[0].0, 0);
        assert_eq!(ranges[1].1, 160_000);
        assert!(
            (78_000..=82_000).contains(&ranges[0].1),
            "expected split in silent gap, got {}",
            ranges[0].1
        );
    }

    #[test]
    fn is_silent_audio_rejects_silence_and_preserves_quiet_speech() {
        assert!(is_silent_audio(&[]));
        assert!(is_silent_audio(&vec![0.0f32; 32_000]));
        assert!(is_silent_audio(&vec![1e-4f32; 16_000]));
        assert!(is_silent_audio(&vec![0.0f32; 160]));
        assert!(!is_silent_audio(&vec![0.002f32; 160]));

        let mut single_click = vec![0.0f32; 32_000];
        single_click[8_000] = 0.002;
        assert!(is_silent_audio(&single_click));

        let mut loud_single_click = vec![0.0f32; 32_000];
        loud_single_click[8_000] = 0.5;
        assert!(is_silent_audio(&loud_single_click));

        let mut long_quiet_burst = vec![0.0f32; 160_000];
        for sample in &mut long_quiet_burst[40_000..41_600] {
            *sample = 0.002;
        }
        assert!(!is_silent_audio(&long_quiet_burst));

        let mut trailing_quiet_burst = vec![0.0f32; 32_100];
        let start = trailing_quiet_burst.len() - 320;
        for sample in &mut trailing_quiet_burst[start..] {
            *sample = 0.002;
        }
        assert!(!is_silent_audio(&trailing_quiet_burst));
    }

    #[test]
    fn is_silent_audio_handles_non_finite_and_single_sample_edge_cases() {
        assert!(is_silent_audio(&vec![f32::NAN; 640]));
        assert!(is_silent_audio(&vec![f32::INFINITY; 640]));
        assert!(is_silent_audio(&vec![f32::NEG_INFINITY; 160]));

        let mut nan_with_click = vec![0.0f32; 640];
        nan_with_click[10] = f32::NAN;
        nan_with_click[11] = 0.5;
        nan_with_click[400] = f32::INFINITY;
        assert!(is_silent_audio(&nan_with_click));

        assert!(!is_silent_audio(&[0.002f32]));
        assert!(is_silent_audio(&[1e-4f32]));

        assert!(is_silent_audio(&vec![2.99e-4f32; 320]));
        assert!(!is_silent_audio(&vec![SILENCE_PEAK_FRAME_RMS_THRESHOLD; 320]));
    }

    #[test]
    fn live_transcribe_dll_abi_matches_when_staged() {
        let models_root = crate::models::default_models_root();
        if find_transcribe_dll(&models_root).is_some() {
            get_transcribe_api(&models_root).expect("staged transcribe.dll ABI verification failed");
        }
    }
}
