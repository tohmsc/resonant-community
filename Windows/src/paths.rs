//! Standard Windows directory layout and environment overrides for Resonant.
//!
//! Default paths:
//! - Data root: `%LOCALAPPDATA%\Resonant`
//! - User config / API dir: `%USERPROFILE%\.resonant` (`api.port`, `api.token`)
//! - SQLite DB: `<data_root>\db\resonant.db`
//! - Markdown vault: `<data_root>\archive\{dictations,memos,meetings}`
//! - Models, audio, logs, voiceprints, DPAPI secrets under `<data_root>`
//!
//! Environment overrides (used by isolated tests and portable installs):
//! - `RESONANT_DATA_DIR`: overrides the data root (and isolates `user_dir` to
//!   `<data_root>\.resonant` unless `RESONANT_USER_DIR` is explicitly set).
//! - `RESONANT_STORE_PATH`: overrides the SQLite database file path directly.
//! - `RESONANT_USER_DIR`: overrides `%USERPROFILE%\.resonant`.

use std::ffi::OsString;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use directories::BaseDirs;
use uuid::Uuid;

/// Environment variable overriding the Resonant data root directory.
pub const ENV_DATA_DIR: &str = "RESONANT_DATA_DIR";
/// Environment variable overriding the SQLite store file path directly.
pub const ENV_STORE_PATH: &str = "RESONANT_STORE_PATH";
/// Environment variable overriding the user `.resonant` config/API directory.
pub const ENV_USER_DIR: &str = "RESONANT_USER_DIR";

/// Resolved filesystem layout for Resonant on Windows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppPaths {
    /// Root application data directory (`%LOCALAPPDATA%\Resonant` by default).
    pub data_root: PathBuf,
    /// User configuration / local API directory (`%USERPROFILE%\.resonant` by default).
    pub user_dir: PathBuf,
    /// SQLite database file (`<data_root>\db\resonant.db` unless `RESONANT_STORE_PATH` is set).
    pub db_path: PathBuf,
    /// Directory containing the SQLite database (`<data_root>\db`).
    pub db_dir: PathBuf,
    /// Root markdown archive vault (`<data_root>\archive`).
    pub archive_dir: PathBuf,
    /// Dictations markdown archive (`<data_root>\archive\dictations`).
    pub archive_dictations_dir: PathBuf,
    /// Memos markdown archive (`<data_root>\archive\memos`).
    pub archive_memos_dir: PathBuf,
    /// Meetings markdown archive (`<data_root>\archive\meetings`).
    pub archive_meetings_dir: PathBuf,
    /// Local speech / diarization / AI models directory (`<data_root>\models`).
    pub models_dir: PathBuf,
    /// Recorded audio files directory (`<data_root>\audio`).
    pub audio_dir: PathBuf,
    /// Application logs directory (`<data_root>\logs`).
    pub logs_dir: PathBuf,
    /// Speaker voiceprint embeddings directory (`<data_root>\voiceprints`).
    pub voiceprints_dir: PathBuf,
    /// Windows DPAPI-encrypted secrets directory (`<data_root>\secrets`).
    pub secrets_dir: PathBuf,
    /// Captured meeting screen thumbnails directory (`<data_root>\meeting-screens`).
    pub meeting_screens_dir: PathBuf,
}

impl AppPaths {
    /// Resolves paths using process environment variables and Windows known folders.
    pub fn resolve() -> io::Result<Self> {
        Self::resolve_with(|key| std::env::var_os(key))
    }

    /// Resolves paths with an injectable environment lookup (deterministic in tests).
    pub fn resolve_with<F>(mut get_env: F) -> io::Result<Self>
    where
        F: FnMut(&str) -> Option<OsString>,
    {
        let base_dirs = BaseDirs::new();

        let data_dir_override = non_empty_path(get_env(ENV_DATA_DIR));
        let user_dir_override = non_empty_path(get_env(ENV_USER_DIR));
        let store_path_override = non_empty_path(get_env(ENV_STORE_PATH));

        let data_root = if let Some(ref custom) = data_dir_override {
            custom.clone()
        } else if let Some(ref dirs) = base_dirs {
            dirs.data_local_dir().join("Resonant Community")
        } else if let Some(local_app_data) = non_empty_path(get_env("LOCALAPPDATA")) {
            local_app_data.join("Resonant Community")
        } else {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                "Could not determine Windows LocalApplicationData directory",
            ));
        };

        let user_dir = if let Some(custom) = user_dir_override {
            custom
        } else if data_dir_override.is_some() {
            // Keep isolated data-dir runs from touching the real user's ~/.resonant-community.
            data_root.join(".resonant-community")
        } else if let Some(ref dirs) = base_dirs {
            dirs.home_dir().join(".resonant-community")
        } else if let Some(profile) = non_empty_path(get_env("USERPROFILE")) {
            profile.join(".resonant-community")
        } else {
            data_root.join(".resonant-community")
        };

        let mut paths = Self::from_roots(data_root, user_dir);
        if let Some(store_path) = store_path_override {
            if let Some(parent) = store_path.parent() {
                if !parent.as_os_str().is_empty() {
                    paths.db_dir = parent.to_path_buf();
                }
            }
            paths.db_path = store_path;
        }
        Ok(paths)
    }

    /// Builds an isolated `AppPaths` rooted inside `data_root` (ideal for tests).
    pub fn from_root(data_root: impl Into<PathBuf>) -> Self {
        let root = data_root.into();
        let user_dir = root.join(".resonant-community");
        Self::from_roots(root, user_dir)
    }

    /// Builds an `AppPaths` from explicit `data_root` and `user_dir` roots.
    pub fn from_roots(data_root: PathBuf, user_dir: PathBuf) -> Self {
        let db_dir = data_root.join("db");
        let db_path = db_dir.join("resonant.db");
        let archive_dir = data_root.join("archive");
        let archive_dictations_dir = archive_dir.join("dictations");
        let archive_memos_dir = archive_dir.join("memos");
        let archive_meetings_dir = archive_dir.join("meetings");
        let models_dir = data_root.join("models");
        let audio_dir = data_root.join("audio");
        let logs_dir = data_root.join("logs");
        let voiceprints_dir = data_root.join("voiceprints");
        let secrets_dir = data_root.join("secrets");
        let meeting_screens_dir = data_root.join("meeting-screens");

        Self {
            data_root,
            user_dir,
            db_path,
            db_dir,
            archive_dir,
            archive_dictations_dir,
            archive_memos_dir,
            archive_meetings_dir,
            models_dir,
            audio_dir,
            logs_dir,
            voiceprints_dir,
            secrets_dir,
            meeting_screens_dir,
        }
    }

    /// Overrides the SQLite database file path, returning the updated layout.
    pub fn with_db_path(mut self, db_path: impl Into<PathBuf>) -> Self {
        let db_path = db_path.into();
        if let Some(parent) = db_path.parent() {
            if !parent.as_os_str().is_empty() {
                self.db_dir = parent.to_path_buf();
            }
        }
        self.db_path = db_path;
        self
    }

    /// Creates all standard Resonant directories on disk if missing.
    pub fn ensure_dirs(&self) -> io::Result<()> {
        for dir in [
            &self.data_root,
            &self.user_dir,
            &self.db_dir,
            &self.archive_dir,
            &self.archive_dictations_dir,
            &self.archive_memos_dir,
            &self.archive_meetings_dir,
            &self.models_dir,
            &self.audio_dir,
            &self.logs_dir,
            &self.voiceprints_dir,
            &self.secrets_dir,
        ] {
            fs::create_dir_all(dir)?;
        }
        if let Some(parent) = self.db_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        Ok(())
    }

    /// Path to persisted settings JSON (`<data_root>\settings.json`).
    pub fn settings_file(&self) -> PathBuf {
        self.data_root.join("settings.json")
    }

    /// Path to interrupted meeting continuation marker (`<data_root>\interrupted_meeting.json`).
    pub fn interrupted_meeting_file(&self) -> PathBuf {
        self.data_root.join("interrupted_meeting.json")
    }

    /// Path to local API port file (`<user_dir>\api.port`).
    pub fn api_port_file(&self) -> PathBuf {
        self.user_dir.join("api.port")
    }

    /// Path to local API bearer token file (`<user_dir>\api.token`).
    pub fn api_token_file(&self) -> PathBuf {
        self.user_dir.join("api.token")
    }

    /// Path to a named DPAPI secret file (`<secrets_dir>\<sanitized>.dpapi`).
    pub fn secret_file(&self, name: &str) -> io::Result<PathBuf> {
        let sanitized = sanitize_filename_component(name)?;
        Ok(self.secrets_dir.join(format!("{sanitized}.dpapi")))
    }

    /// Path to a dictation archive markdown file.
    pub fn dictation_archive_file(&self, id: &str) -> io::Result<PathBuf> {
        let safe = sanitize_filename_component(id)?;
        Ok(self.archive_dictations_dir.join(format!("{safe}.md")))
    }

    /// Path to a memo archive markdown file.
    pub fn memo_archive_file(&self, id: &str) -> io::Result<PathBuf> {
        let safe = sanitize_filename_component(id)?;
        Ok(self.archive_memos_dir.join(format!("{safe}.md")))
    }

    /// Path to a meeting archive markdown file (`<id>.md`).
    pub fn meeting_archive_file(&self, id: &str) -> io::Result<PathBuf> {
        let safe = sanitize_filename_component(id)?;
        Ok(self.archive_meetings_dir.join(format!("{safe}.md")))
    }

    /// Path to an immutable original meeting archive markdown file (`<id>.original.md`).
    pub fn meeting_original_archive_file(&self, id: &str) -> io::Result<PathBuf> {
        let safe = sanitize_filename_component(id)?;
        Ok(self.archive_meetings_dir.join(format!("{safe}.original.md")))
    }

    /// Directory holding captured screen thumbnails for one meeting (`<meeting_screens_dir>\<meeting_id>`).
    pub fn meeting_screens_session_dir(&self, meeting_id: &str) -> io::Result<PathBuf> {
        let safe_meeting = sanitize_filename_component(meeting_id)?;
        Ok(self.meeting_screens_dir.join(safe_meeting))
    }

    /// Path to a captured screen scene thumbnail PNG (`<meeting_screens_dir>\<meeting_id>\<scene_id>.png`).
    pub fn meeting_screen_scene_file(&self, meeting_id: &str, scene_id: &str) -> io::Result<PathBuf> {
        let dir = self.meeting_screens_session_dir(meeting_id)?;
        let safe_scene = sanitize_filename_component(scene_id)?;
        Ok(dir.join(format!("{safe_scene}.png")))
    }
}

/// Validates and sanitizes a single filename stem, rejecting empty names or path traversal.
pub fn sanitize_filename_component(raw: &str) -> io::Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "filename component must not be empty",
        ));
    }
    if trimmed == "." || trimmed == ".." || trimmed.contains("..") {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("invalid filename component: {trimmed}"),
        ));
    }
    let mut out = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        match ch {
            '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' | '\0' => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("illegal character '{ch}' in filename component"),
                ));
            }
            c if c.is_control() => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "control character in filename component",
                ));
            }
            c => out.push(c),
        }
    }
    Ok(out)
}

/// Atomically writes `bytes` to `target` via a sibling temporary file + `fs::rename`.
///
/// Creates parent directories automatically, flushes and syncs data before renaming,
/// and cleans up the temporary file if any step fails.
pub fn atomic_write(target: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = target.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "atomic_write target has no parent directory",
        )
    })?;
    if !parent.as_os_str().is_empty() {
        fs::create_dir_all(parent)?;
    }

    let file_name = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file");
    let tmp_name = format!(
        ".{file_name}.{}.{}.tmp",
        std::process::id(),
        Uuid::new_v4().simple()
    );
    let tmp_path = parent.join(tmp_name);

    let write_res = (|| -> io::Result<()> {
        let mut file = fs::File::create(&tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp_path, target)?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res
}

/// Writes `target` atomically ONLY if `target` does not already exist (no-replace publish).
/// Returns `Ok(true)` if published, `Ok(false)` if `target` already existed.
pub fn atomic_write_new_only(target: &Path, bytes: &[u8]) -> io::Result<bool> {
    let parent = target.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "atomic_write_new_only target has no parent directory",
        )
    })?;
    if !parent.as_os_str().is_empty() {
        fs::create_dir_all(parent)?;
    }

    let file_name = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file");
    let tmp_name = format!(
        ".{file_name}.{}.{}.new.tmp",
        std::process::id(),
        Uuid::new_v4().simple()
    );
    let tmp_path = parent.join(tmp_name);

    let res = (|| -> io::Result<bool> {
        let mut file = fs::File::create(&tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        match fs::hard_link(&tmp_path, target) {
            Ok(()) => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(false),
            Err(e) => Err(e),
        }
    })();

    let _ = fs::remove_file(&tmp_path);
    res
}

fn non_empty_path(val: Option<OsString>) -> Option<PathBuf> {
    let os = val?;
    let s = os.to_string_lossy();
    let trimmed = s.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use tempfile::TempDir;

    #[test]
    fn default_windows_paths_layout() {
        let env: HashMap<&str, OsString> = HashMap::from([
            ("LOCALAPPDATA", OsString::from(r"C:\Users\Alice\AppData\Local")),
            ("USERPROFILE", OsString::from(r"C:\Users\Alice")),
        ]);
        let paths = AppPaths::resolve_with(|k| env.get(k).cloned()).unwrap();
        assert!(paths.data_root.ends_with("Resonant Community"));
        assert!(paths.user_dir.ends_with(".resonant-community"));
        assert_eq!(paths.db_path, paths.data_root.join("db").join("resonant.db"));
        assert_eq!(
            paths.archive_dictations_dir,
            paths.data_root.join("archive").join("dictations")
        );
        assert_eq!(
            paths.archive_memos_dir,
            paths.data_root.join("archive").join("memos")
        );
        assert_eq!(
            paths.archive_meetings_dir,
            paths.data_root.join("archive").join("meetings")
        );
        assert_eq!(paths.models_dir, paths.data_root.join("models"));
        assert_eq!(paths.audio_dir, paths.data_root.join("audio"));
        assert_eq!(paths.logs_dir, paths.data_root.join("logs"));
        assert_eq!(paths.voiceprints_dir, paths.data_root.join("voiceprints"));
        assert_eq!(paths.secrets_dir, paths.data_root.join("secrets"));
        assert_eq!(paths.api_port_file(), paths.user_dir.join("api.port"));
        assert_eq!(paths.api_token_file(), paths.user_dir.join("api.token"));
    }

    #[test]
    fn env_overrides_data_dir_and_store_path() {
        let tmp = TempDir::new().unwrap();
        let data_dir = tmp.path().join("custom_data");
        let custom_db = tmp.path().join("other_db").join("custom.sqlite");

        let env: HashMap<&str, OsString> = HashMap::from([
            (ENV_DATA_DIR, data_dir.as_os_str().to_os_string()),
            (ENV_STORE_PATH, custom_db.as_os_str().to_os_string()),
        ]);

        let paths = AppPaths::resolve_with(|k| env.get(k).cloned()).unwrap();
        assert_eq!(paths.data_root, data_dir);
        assert_eq!(paths.user_dir, data_dir.join(".resonant-community"));
        assert_eq!(paths.db_path, custom_db);
        assert_eq!(paths.db_dir, tmp.path().join("other_db"));

        paths.ensure_dirs().unwrap();
        assert!(paths.archive_dictations_dir.is_dir());
        assert!(paths.archive_memos_dir.is_dir());
        assert!(paths.archive_meetings_dir.is_dir());
        assert!(paths.models_dir.is_dir());
        assert!(paths.audio_dir.is_dir());
        assert!(paths.logs_dir.is_dir());
        assert!(paths.voiceprints_dir.is_dir());
        assert!(paths.secrets_dir.is_dir());
        assert!(paths.user_dir.is_dir());
        assert!(paths.db_dir.is_dir());
    }

    #[test]
    fn sanitize_rejects_traversal_and_illegal_chars() {
        assert!(sanitize_filename_component("abc-123_def.ok").is_ok());
        assert!(sanitize_filename_component("").is_err());
        assert!(sanitize_filename_component("..").is_err());
        assert!(sanitize_filename_component("../secret").is_err());
        assert!(sanitize_filename_component(r"foo\bar").is_err());
        assert!(sanitize_filename_component("a:b").is_err());
    }

    #[test]
    fn atomic_write_creates_and_replaces_without_leaving_temp_files() {
        let tmp = TempDir::new().unwrap();
        let target = tmp.path().join("nested").join("settings.json");

        atomic_write(&target, br#"{"v":1}"#).unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), r#"{"v":1}"#);

        atomic_write(&target, br#"{"v":2}"#).unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), r#"{"v":2}"#);

        let entries: Vec<_> = fs::read_dir(target.parent().unwrap())
            .unwrap()
            .filter_map(|e| e.ok())
            .collect();
        assert_eq!(entries.len(), 1);
    }

    #[test]
    fn atomic_write_new_only_never_overwrites_existing_file() {
        let tmp = TempDir::new().unwrap();
        let target = tmp.path().join("orig.md");

        assert!(atomic_write_new_only(&target, b"first").unwrap());
        assert!(!atomic_write_new_only(&target, b"second").unwrap());
        assert_eq!(fs::read_to_string(&target).unwrap(), "first");
    }
}
