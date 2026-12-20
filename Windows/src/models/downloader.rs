//! Resumable, atomic async model downloader (`reqwest` + HTTP `Range` resume,
//! 300 MB Windows free-disk-space pre-flight via `GetDiskFreeSpaceExW`,
//! progress callbacks `0.0..=1.0`, cancellation token, and safe model deletion).

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::{Context, Result, anyhow};
use futures_util::StreamExt;
use reqwest::header::{CONTENT_RANGE, RANGE};
use reqwest::{Client, StatusCode};
use sha2::{Digest, Sha256};
use tokio::fs::{self, OpenOptions};
use tokio::io::AsyncWriteExt;
use tracing::{debug, info, warn};
use windows::Win32::Storage::FileSystem::GetDiskFreeSpaceExW;
use windows::core::HSTRING;

use crate::models::catalog::{
    ModelFileSpec, dictation_model_spec, model_dir_for, speaker_model_spec,
};

/// Minimum free disk headroom required beyond the download's remaining size (300 MB),
/// matching `ModelRegistry.ensureDiskSpace` in Swift.
pub const MIN_FREE_DISK_HEADROOM_BYTES: u64 = 300_000_000;

const DOWNLOAD_LOCK_FILE_NAME: &str = ".resonant-download.lock";
const DOWNLOAD_LOCK_POLL_INTERVAL: Duration = Duration::from_millis(200);

/// Exclusive process/cross-task lock over the models directory matching Mac `ModelDownloadLock`
/// (`.resonant-download.lock`, 200 ms cancel-aware retry polling, graceful unlocked fallback).
pub struct ModelDownloadLock {
    _file: std::fs::File,
}

impl ModelDownloadLock {
    pub async fn acquire(
        models_root: &Path,
        cancel: &DownloadCancelToken,
    ) -> std::result::Result<Option<Self>, DownloadError> {
        if cancel.is_cancelled() {
            return Err(DownloadError::Cancelled);
        }
        if let Err(err) = std::fs::create_dir_all(models_root) {
            warn!(error = %err, dir = %models_root.display(), "Model cache directory unavailable; proceeding unlocked");
            return Ok(None);
        }
        let lock_path = models_root.join(DOWNLOAD_LOCK_FILE_NAME);
        let file = match std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&lock_path)
        {
            Ok(f) => f,
            Err(err) => {
                warn!(error = %err, path = %lock_path.display(), "Model cache lock file unavailable; proceeding unlocked");
                return Ok(None);
            }
        };

        loop {
            match file.try_lock() {
                Ok(()) => return Ok(Some(Self { _file: file })),
                Err(std::fs::TryLockError::WouldBlock) => {
                    if cancel.is_cancelled() {
                        return Err(DownloadError::Cancelled);
                    }
                    tokio::time::sleep(DOWNLOAD_LOCK_POLL_INTERVAL).await;
                }
                Err(std::fs::TryLockError::Error(err)) => {
                    warn!(error = %err, path = %lock_path.display(), "Model cache lock unavailable; proceeding unlocked");
                    return Ok(None);
                }
            }
        }
    }
}

/// Cooperative cancellation handle for in-flight model downloads.
#[derive(Debug, Clone, Default)]
pub struct DownloadCancelToken {
    cancelled: Arc<AtomicBool>,
}

impl DownloadCancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    pub fn is_same(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.cancelled, &other.cancelled)
    }
}

/// Lifecycle phase of an active model download.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DownloadPhase {
    #[default]
    Preparing,
    Downloading,
    Finalizing,
}

/// Progress update emitted during a model download.
#[derive(Debug, Clone)]
pub struct DownloadProgress {
    /// Overall fraction in `0.0..=1.0`.
    pub fraction: f64,
    /// Bytes transferred/verified so far across all files in the model bundle.
    pub completed_bytes: u64,
    /// Total bytes expected across all files.
    pub total_bytes: u64,
    /// Currently transferring file relative path.
    pub current_file: String,
    /// User-facing status label (e.g. `"Downloading encoder-model.int8.onnx…"`).
    pub status_text: String,
    /// Current transfer phase (`Preparing`, `Downloading`, `Finalizing`).
    pub phase: DownloadPhase,
}

/// Typed errors surfaced by the model downloader.
#[derive(Debug)]
pub enum DownloadError {
    Cancelled,
    InsufficientDiskSpace { required_bytes: u64, available_bytes: u64 },
    UnknownModel(String),
    HttpStatus { status: u16, file: String },
    IntegrityMismatch { file: String, expected: String, actual: String },
    Io(String),
}

impl std::fmt::Display for DownloadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Cancelled => write!(f, "Model download cancelled."),
            Self::InsufficientDiskSpace {
                required_bytes,
                available_bytes,
            } => {
                let needed_gb = *required_bytes as f64 / 1_000_000_000.0;
                let avail_gb = *available_bytes as f64 / 1_000_000_000.0;
                write!(
                    f,
                    "Not enough free disk space — about {needed_gb:.1} GB is needed ({avail_gb:.1} GB available). Free up space, then retry."
                )
            }
            Self::UnknownModel(id) => write!(f, "Unknown model {id}"),
            Self::HttpStatus { status, file } => {
                if *status == 429 || *status == 503 {
                    write!(
                        f,
                        "The model host is busy right now (HTTP {status}). Wait a minute, then retry."
                    )
                } else {
                    write!(
                        f,
                        "The model host refused {file} (HTTP {status}). Check your network or VPN, then retry."
                    )
                }
            }
            Self::IntegrityMismatch {
                file,
                expected,
                actual,
            } => write!(
                f,
                "Downloaded file {file} failed SHA-256 verification (expected {expected}, got {actual}). Retry to fetch it again."
            ),
            Self::Io(msg) => write!(f, "{msg}"),
        }
    }
}

impl std::error::Error for DownloadError {}

/// Queries free disk bytes available to the current user on the volume containing `path`
/// using Win32 `GetDiskFreeSpaceExW`. Walks up to the nearest existing ancestor directory.
pub fn available_disk_space_bytes(path: &Path) -> Result<u64> {
    let mut probe = path.to_path_buf();
    while !probe.exists() {
        if let Some(parent) = probe.parent() {
            if parent == probe {
                break;
            }
            probe = parent.to_path_buf();
        } else {
            break;
        }
    }
    let dir_str = probe.to_string_lossy();
    let wide = HSTRING::from(dir_str.as_ref());
    let mut free_bytes_available: u64 = 0;

    // SAFETY: `wide` is a valid null-terminated UTF-16 string and `free_bytes_available` is valid writable memory.
    unsafe {
        GetDiskFreeSpaceExW(&wide, Some(&mut free_bytes_available), None, None)
            .map_err(|e| anyhow!("GetDiskFreeSpaceExW({}) failed: {e}", probe.display()))?;
    }
    Ok(free_bytes_available)
}

/// Verifies at least `remaining_download_bytes + MIN_FREE_DISK_HEADROOM_BYTES` (300 MB headroom)
/// is available on the destination volume before starting a download.
pub fn ensure_disk_space_for_download(
    target_dir: &Path,
    remaining_download_bytes: u64,
) -> std::result::Result<(), DownloadError> {
    let required = remaining_download_bytes.saturating_add(MIN_FREE_DISK_HEADROOM_BYTES);
    match available_disk_space_bytes(target_dir) {
        Ok(available) if available < required => Err(DownloadError::InsufficientDiskSpace {
            required_bytes: required,
            available_bytes: available,
        }),
        Ok(_) => Ok(()),
        Err(err) => {
            // Capacity unknowable (e.g. unusual virtual mount) — don't falsely block install.
            warn!(error = %err, "Unable to determine free disk space; continuing download");
            Ok(())
        }
    }
}

/// Async resumable model downloader backed by `reqwest`.
#[derive(Clone)]
pub struct ModelDownloader {
    client: Client,
    models_root: PathBuf,
    max_retries_per_file: usize,
}

impl ModelDownloader {
    /// Creates a downloader writing under `models_root`.
    pub fn new(models_root: PathBuf) -> Result<Self> {
        let client = Client::builder()
            .user_agent("Resonant-Windows/1.0")
            .connect_timeout(Duration::from_secs(30))
            .read_timeout(Duration::from_secs(120))
            .build()
            .context("Failed to construct reqwest HTTP client")?;
        Ok(Self {
            client,
            models_root,
            max_retries_per_file: 3,
        })
    }

    pub fn models_root(&self) -> &Path {
        &self.models_root
    }

    /// Downloads all artifacts for a dictation model ID (e.g. `"parakeet-tdt-0.6b-v3"`).
    pub async fn download_dictation_model(
        &self,
        model_id: &str,
        cancel: DownloadCancelToken,
        on_progress: Option<Arc<dyn Fn(DownloadProgress) + Send + Sync>>,
    ) -> std::result::Result<PathBuf, DownloadError> {
        let spec = dictation_model_spec(model_id)
            .ok_or_else(|| DownloadError::UnknownModel(model_id.to_string()))?;
        let _lock = ModelDownloadLock::acquire(&self.models_root, &cancel).await?;
        let target_dir = model_dir_for(&self.models_root, model_id);
        self.download_files(&target_dir, &spec.files, cancel, on_progress)
            .await?;
        Ok(target_dir)
    }

    /// Downloads the ONNX model for a speaker diarization slot (`"room"`, `"recording"`, `"offline"`).
    pub async fn download_speaker_model(
        &self,
        speaker_id: &str,
        cancel: DownloadCancelToken,
        on_progress: Option<Arc<dyn Fn(DownloadProgress) + Send + Sync>>,
    ) -> std::result::Result<PathBuf, DownloadError> {
        let spec = speaker_model_spec(speaker_id)
            .ok_or_else(|| DownloadError::UnknownModel(speaker_id.to_string()))?;
        let _lock = ModelDownloadLock::acquire(&self.models_root, &cancel).await?;
        // Store under `speakers/recording` so `room`, `recording`, and `offline` share the
        // downloaded Sortformer v3 ONNX weights without duplicating 190 MB on disk.
        let target_dir = self.models_root.join("speakers").join("recording");
        self.download_files(&target_dir, &spec.files, cancel, on_progress)
            .await?;
        Ok(target_dir)
    }

    /// Downloads an arbitrary list of `ModelFileSpec` artifacts into `target_dir` with
    /// HTTP Range resume, `.partial` atomic rename, SHA-256 verification (when specified),
    /// 300 MB disk headroom enforcement, and cooperative cancellation.
    pub async fn download_files(
        &self,
        target_dir: &Path,
        files: &[ModelFileSpec],
        cancel: DownloadCancelToken,
        on_progress: Option<Arc<dyn Fn(DownloadProgress) + Send + Sync>>,
    ) -> std::result::Result<(), DownloadError> {
        if cancel.is_cancelled() {
            return Err(DownloadError::Cancelled);
        }

        // Calculate remaining bytes not already on disk for accurate disk-space pre-flight.
        let mut remaining_bytes: u64 = 0;
        for f in files {
            let dest = target_dir.join(&f.relative_path);
            let existing = std::fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
            if existing == 0 {
                let partial = partial_path_for(&dest);
                let partial_len = std::fs::metadata(&partial).map(|m| m.len()).unwrap_or(0);
                remaining_bytes = remaining_bytes
                    .saturating_add(f.expected_bytes.saturating_sub(partial_len));
            }
        }
        ensure_disk_space_for_download(target_dir, remaining_bytes)?;

        fs::create_dir_all(target_dir)
            .await
            .map_err(|e| DownloadError::Io(format!("Failed to create {}: {e}", target_dir.display())))?;

        let total_expected: u64 = files.iter().map(|f| f.expected_bytes.max(1)).sum();
        let mut completed_before_file: u64 = 0;

        emit_progress(
            &on_progress,
            0,
            total_expected,
            "",
            "Connecting…".to_string(),
            DownloadPhase::Preparing,
        );

        for file in files {
            if cancel.is_cancelled() {
                return Err(DownloadError::Cancelled);
            }

            let dest = target_dir.join(&file.relative_path);
            if file_already_valid(&dest, file.sha256.as_deref()) {
                let actual = std::fs::metadata(&dest).map(|m| m.len()).unwrap_or(file.expected_bytes);
                completed_before_file = completed_before_file.saturating_add(actual.max(file.expected_bytes));
                emit_progress(
                    &on_progress,
                    completed_before_file,
                    total_expected,
                    &file.relative_path,
                    format!("Verified {}", file.relative_path),
                    DownloadPhase::Downloading,
                );
                continue;
            }

            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent).await.map_err(|e| {
                    DownloadError::Io(format!("Failed to create {}: {e}", parent.display()))
                })?;
            }

            let base_done = completed_before_file;
            let file_bytes = self
                .fetch_one_resumable(file, &dest, &cancel, |written, phase| {
                    let status = match phase {
                        DownloadPhase::Preparing => "Connecting…".to_string(),
                        DownloadPhase::Downloading => format!("Downloading {}…", file.relative_path),
                        DownloadPhase::Finalizing => "Preparing files…".to_string(),
                    };
                    emit_progress(
                        &on_progress,
                        base_done.saturating_add(written),
                        total_expected.max(base_done.saturating_add(written)),
                        &file.relative_path,
                        status,
                        phase,
                    );
                })
                .await?;

            completed_before_file = completed_before_file.saturating_add(file_bytes.max(file.expected_bytes));
            emit_progress(
                &on_progress,
                completed_before_file.min(total_expected),
                total_expected,
                &file.relative_path,
                format!("Downloaded {}", file.relative_path),
                DownloadPhase::Finalizing,
            );
        }

        emit_progress(
            &on_progress,
            total_expected,
            total_expected,
            "",
            "Download complete".to_string(),
            DownloadPhase::Finalizing,
        );
        Ok(())
    }

    async fn fetch_one_resumable(
        &self,
        file: &ModelFileSpec,
        dest: &Path,
        cancel: &DownloadCancelToken,
        on_file_bytes: impl Fn(u64, DownloadPhase),
    ) -> std::result::Result<u64, DownloadError> {
        let partial = partial_path_for(dest);
        let mut last_err: Option<DownloadError> = None;

        for attempt in 0..self.max_retries_per_file {
            if cancel.is_cancelled() {
                return Err(DownloadError::Cancelled);
            }

            let existing_len = fs::metadata(&partial).await.map(|m| m.len()).unwrap_or(0);
            on_file_bytes(existing_len, DownloadPhase::Preparing);
            let mut req = self.client.get(&file.url);
            if existing_len > 0 {
                req = req.header(RANGE, format!("bytes={existing_len}-"));
            }

            let resp = match req.send().await {
                Ok(r) => r,
                Err(err) => {
                    warn!(file = %file.relative_path, attempt, error = %err, "Download request failed");
                    last_err = Some(DownloadError::Io(format!(
                        "Network error downloading {}: {err}",
                        file.relative_path
                    )));
                    tokio::time::sleep(Duration::from_secs((attempt as u64 + 1) * 2)).await;
                    continue;
                }
            };

            let status = resp.status();
            let (mut out_file, mut written) = if status == StatusCode::PARTIAL_CONTENT && existing_len > 0 {
                debug!(file = %file.relative_path, resume_at = existing_len, "Resuming partial model download");
                let f = OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&partial)
                    .await
                    .map_err(|e| DownloadError::Io(format!("Open partial {}: {e}", partial.display())))?;
                (f, existing_len)
            } else if status == StatusCode::RANGE_NOT_SATISFIABLE && existing_len > 0 {
                // Server reports range past EOF — inspect Content-Range or restart cleanly.
                let total_from_header = resp
                    .headers()
                    .get(CONTENT_RANGE)
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.rsplit('/').next())
                    .and_then(|n| n.parse::<u64>().ok());
                if total_from_header == Some(existing_len) {
                    on_file_bytes(existing_len, DownloadPhase::Finalizing);
                    finalize_partial(&partial, dest, file).await?;
                    return Ok(existing_len);
                }
                let _ = fs::remove_file(&partial).await;
                continue;
            } else if status.is_success() {
                let f = OpenOptions::new()
                    .create(true)
                    .write(true)
                    .truncate(true)
                    .open(&partial)
                    .await
                    .map_err(|e| DownloadError::Io(format!("Create partial {}: {e}", partial.display())))?;
                (f, 0u64)
            } else {
                let err = DownloadError::HttpStatus {
                    status: status.as_u16(),
                    file: file.relative_path.clone(),
                };
                if status == StatusCode::TOO_MANY_REQUESTS || status.is_server_error() {
                    last_err = Some(err);
                    tokio::time::sleep(Duration::from_secs((attempt as u64 + 1) * 3)).await;
                    continue;
                }
                return Err(err);
            };

            let mut stream = resp.bytes_stream();
            let mut stream_err: Option<DownloadError> = None;

            while let Some(item) = stream.next().await {
                if cancel.is_cancelled() {
                    let _ = out_file.flush().await;
                    return Err(DownloadError::Cancelled);
                }
                match item {
                    Ok(chunk) => {
                        if let Err(e) = out_file.write_all(&chunk).await {
                            stream_err = Some(DownloadError::Io(format!(
                                "Disk write error for {}: {e}",
                                file.relative_path
                            )));
                            break;
                        }
                        written = written.saturating_add(chunk.len() as u64);
                        on_file_bytes(written, DownloadPhase::Downloading);
                    }
                    Err(e) => {
                        stream_err = Some(DownloadError::Io(format!(
                            "Stream interrupted for {}: {e}",
                            file.relative_path
                        )));
                        break;
                    }
                }
            }

            let _ = out_file.flush().await;
            drop(out_file);

            if let Some(err) = stream_err {
                warn!(file = %file.relative_path, attempt, error = %err, "Download stream interrupted; will resume");
                last_err = Some(err);
                tokio::time::sleep(Duration::from_secs((attempt as u64 + 1) * 2)).await;
                continue;
            }

            on_file_bytes(written, DownloadPhase::Finalizing);
            finalize_partial(&partial, dest, file).await?;
            info!(file = %file.relative_path, bytes = written, "Downloaded model file");
            return Ok(written);
        }

        Err(last_err.unwrap_or_else(|| {
            DownloadError::Io(format!("Failed to download {}", file.relative_path))
        }))
    }

    /// Safely deletes a downloaded dictation model directory inside `models_root`.
    /// Validates `model_id` against the catalog and prevents path traversal before removing anything.
    pub fn delete_dictation_model(&self, model_id: &str) -> Result<()> {
        if model_id.is_empty()
            || model_id.contains("..")
            || model_id.contains('/')
            || model_id.contains('\\')
        {
            return Err(anyhow!("Refusing to delete unsafe model id '{model_id}'"));
        }
        if crate::models::dictation_model_spec(model_id).is_none() {
            return Err(anyhow!("Unknown dictation model '{model_id}'"));
        }
        let dir = model_dir_for(&self.models_root, model_id);
        if dir.parent() != Some(self.models_root.as_path()) {
            return Err(anyhow!("Refusing to delete model directory outside models root"));
        }
        if dir.exists() {
            let canon_root = std::fs::canonicalize(&self.models_root)
                .with_context(|| format!("Failed to canonicalize models root {}", self.models_root.display()))?;
            let canon_dir = std::fs::canonicalize(&dir)
                .with_context(|| format!("Failed to canonicalize model directory {}", dir.display()))?;
            if !canon_dir.starts_with(&canon_root) || canon_dir == canon_root {
                return Err(anyhow!("Refusing to delete path outside models root"));
            }
            std::fs::remove_dir_all(&canon_dir)
                .with_context(|| format!("Failed to remove model directory {}", canon_dir.display()))?;
        }
        Ok(())
    }

    /// Safely deletes downloaded speaker diarization models.
    pub fn delete_speaker_models(&self) -> Result<()> {
        let dir = self.models_root.join("speakers");
        if dir.exists() {
            std::fs::remove_dir_all(&dir)
                .with_context(|| format!("Failed to remove speaker models {}", dir.display()))?;
        }
        Ok(())
    }
}

fn partial_path_for(dest: &Path) -> PathBuf {
    let mut os = dest.as_os_str().to_os_string();
    os.push(".partial");
    PathBuf::from(os)
}

fn file_already_valid(path: &Path, expected_sha256: Option<&str>) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() || meta.len() == 0 {
        return false;
    }
    if let Some(expected) = expected_sha256 {
        match sha256_file(path) {
            Ok(actual) => actual.eq_ignore_ascii_case(expected),
            Err(_) => false,
        }
    } else {
        true
    }
}

async fn finalize_partial(
    partial: &Path,
    dest: &Path,
    file: &ModelFileSpec,
) -> std::result::Result<(), DownloadError> {
    if let Some(expected) = file.sha256.as_deref() {
        let actual = sha256_file(partial)
            .map_err(|e| DownloadError::Io(format!("SHA-256 read failed: {e}")))?;
        if !actual.eq_ignore_ascii_case(expected) {
            let _ = fs::remove_file(partial).await;
            return Err(DownloadError::IntegrityMismatch {
                file: file.relative_path.clone(),
                expected: expected.to_string(),
                actual,
            });
        }
    }
    // On Windows, `rename` fails if destination already exists; remove old destination first.
    if dest.exists() {
        let _ = fs::remove_file(dest).await;
    }
    fs::rename(partial, dest).await.map_err(|e| {
        DownloadError::Io(format!(
            "Failed to finalize {} -> {}: {e}",
            partial.display(),
            dest.display()
        ))
    })?;
    Ok(())
}

fn sha256_file(path: &Path) -> Result<String> {
    use std::io::Read;
    let mut f = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

fn emit_progress(
    cb: &Option<Arc<dyn Fn(DownloadProgress) + Send + Sync>>,
    completed: u64,
    total: u64,
    file: &str,
    status_text: String,
    phase: DownloadPhase,
) {
    if let Some(cb) = cb {
        let fraction = if total > 0 {
            (completed as f64 / total as f64).clamp(0.0, 1.0)
        } else {
            0.0
        };
        cb(DownloadProgress {
            fraction,
            completed_bytes: completed,
            total_bytes: total,
            current_file: file.to_string(),
            status_text,
            phase,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disk_space_query_succeeds_on_temp_dir() {
        let temp = std::env::temp_dir();
        let avail = available_disk_space_bytes(&temp).unwrap();
        assert!(avail > 0);
        // Asking for an absurdly large download must fail with InsufficientDiskSpace.
        let err = ensure_disk_space_for_download(&temp, u64::MAX / 2).unwrap_err();
        assert!(matches!(err, DownloadError::InsufficientDiskSpace { .. }));
    }

    #[test]
    fn delete_rejects_path_traversal_and_cleans_valid_dir() {
        let tmp = tempfile::tempdir().unwrap();
        let downloader = ModelDownloader::new(tmp.path().to_path_buf()).unwrap();
        assert!(downloader.delete_dictation_model("../escape").is_err());
        assert!(downloader.delete_dictation_model("a/b").is_err());

        let model_dir = model_dir_for(tmp.path(), "parakeet-tdt-0.6b-v3");
        std::fs::create_dir_all(&model_dir).unwrap();
        std::fs::write(model_dir.join("vocab.txt"), b"hello").unwrap();
        downloader.delete_dictation_model("parakeet-tdt-0.6b-v3").unwrap();
        assert!(!model_dir.exists());
    }

    #[tokio::test]
    async fn download_lock_blocks_peer_until_dropped_and_honors_cancel() {
        let tmp = tempfile::tempdir().unwrap();
        let cancel_a = DownloadCancelToken::new();
        let lock_a = ModelDownloadLock::acquire(tmp.path(), &cancel_a)
            .await
            .unwrap()
            .expect("first lock acquired");

        // Contention respects cancellation immediately on next poll.
        let cancel_b = DownloadCancelToken::new();
        let cancel_b_trigger = cancel_b.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(60)).await;
            cancel_b_trigger.cancel();
        });
        let err = ModelDownloadLock::acquire(tmp.path(), &cancel_b)
            .await
            .err()
            .expect("cancelled waiter returns Cancelled");
        assert!(matches!(err, DownloadError::Cancelled));

        drop(lock_a);
        let cancel_c = DownloadCancelToken::new();
        let lock_c = ModelDownloadLock::acquire(tmp.path(), &cancel_c)
            .await
            .unwrap();
        assert!(lock_c.is_some());
    }
}
