//! SQLite persistence layer (`DataStore`) for Resonant on Windows.
//!
//! Uses `rusqlite` in WAL mode with `foreign_keys = ON` and a 5s busy timeout.
//! On open, runs `PRAGMA quick_check` and automatically quarantines corrupt
//! database files (plus `-wal`/`-shm` sidecars) to
//! `Resonant-corrupt-<unix_ts>.db` before rebuilding a fresh database.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use crate::paths::atomic_write;
use crate::settings::{PersistedSettings, SettingsManager};

/// Maximum `.resonantbackup` file size accepted on import (2 MB, matching macOS).
pub const MAX_BACKUP_BYTES: usize = 2 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Shared domain models & WebUI DTOs
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Person {
    pub name: Option<String>,
    pub email: Option<String>,
}

impl Person {
    /// Email domain in lowercase, if an `@` address is present.
    pub fn domain(&self) -> Option<String> {
        let email = self.email.as_deref()?;
        let (_, domain) = email.rsplit_once('@')?;
        let trimmed = domain.trim().to_lowercase();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed)
        }
    }

    /// Stable grouping key: lowercase email if present, else lowercase name.
    pub fn key(&self) -> String {
        if let Some(email) = self.email.as_deref() {
            let lowered = email.trim().to_lowercase();
            if !lowered.is_empty() {
                return lowered;
            }
        }
        self.name
            .as_deref()
            .map(|n| n.trim().to_lowercase())
            .unwrap_or_default()
    }

    /// Human-readable display name.
    pub fn display_name(&self) -> String {
        if let Some(name) = self.name.as_deref() {
            let trimmed = name.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
        if let Some(email) = self.email.as_deref() {
            let local = email.split('@').next().unwrap_or(email);
            if !local.is_empty() {
                return local.to_string();
            }
        }
        "Unknown".to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub text: String,
    pub owner: Option<String>,
    pub due: Option<String>,
    pub done: bool,
    pub seconds: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Bookmark {
    pub label: String,
    pub seconds: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DictationRecord {
    pub id: String,
    pub title: String,
    pub text: String,
    pub raw_text: Option<String>,
    pub created_at: String,
    pub app_name: Option<String>,
    pub bundle_id: Option<String>,
    pub url: Option<String>,
    pub duration_seconds: f64,
    pub word_count: i64,
    pub folder_path: Option<String>,
    pub audio_path: Option<String>,
    pub tags: Vec<String>,
    pub context_json: Option<String>,
    #[serde(default = "default_dictation_mode")]
    pub mode: String,
    #[serde(default)]
    pub external_id: Option<String>,
}

fn default_dictation_mode() -> String {
    "dictation".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoRecord {
    pub id: String,
    pub title: String,
    pub text: String,
    pub created_at: String,
    pub duration_seconds: f64,
    pub word_count: i64,
    pub audio_path: Option<String>,
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingRecord {
    pub id: String,
    pub title: String,
    pub started_at: String,
    pub ended_at: Option<String>,
    pub scheduled_start: Option<String>,
    pub scheduled_end: Option<String>,
    pub duration_seconds: f64,
    pub word_count: i64,
    pub app_name: Option<String>,
    #[serde(rename = "conferencingURL")]
    pub conferencing_url: Option<String>,
    pub organizer: Option<String>,
    pub calendar_name: Option<String>,
    pub location: Option<String>,
    pub calendar_account: Option<String>,
    pub is_recurring: bool,
    pub summary: Option<String>,
    pub enhanced_notes: Option<String>,
    pub user_notes: Option<String>,
    pub post_meeting_notes: Option<String>,
    pub action_items: Vec<ActionItem>,
    pub bookmarks: Vec<Bookmark>,
    pub people: Vec<Person>,
    pub transcript_md: Option<String>,
    pub refined_transcript_md: Option<String>,
    pub speaker_aliases: HashMap<String, String>,
    pub has_audio: bool,
    pub audio_path: Option<String>,
    pub folder_id: Option<String>,
    pub pinned: bool,
    pub template_id: Option<String>,
    pub active_jsonl_path: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub enhanced_notes_engine: Option<String>,
    #[serde(default)]
    pub screen_scenes: Vec<crate::meetings::MeetingScreenScene>,
    pub calendar_event_id: Option<String>,
}

/// WebUI `MeetingDetail` DTO matching `WebUI/src/bridge.ts:993-1034`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingDetail {
    pub id: String,
    pub title: String,
    pub started_at: String,
    pub ended_at: Option<String>,
    pub scheduled_start: Option<String>,
    pub scheduled_end: Option<String>,
    pub duration_seconds: f64,
    pub word_count: i64,
    pub app_name: Option<String>,
    #[serde(rename = "conferencingURL")]
    pub conferencing_url: Option<String>,
    pub organizer: Option<String>,
    pub people: Vec<Person>,
    pub calendar_name: Option<String>,
    pub location: Option<String>,
    pub calendar_account: Option<String>,
    pub is_recurring: bool,
    pub can_open_in_calendar: bool,
    pub can_open_in_google: bool,
    pub summary: Option<String>,
    pub enhanced_notes: Option<String>,
    pub user_notes: Option<String>,
    pub post_meeting_notes: Option<String>,
    pub action_items: Vec<ActionItem>,
    pub bookmarks: Vec<Bookmark>,
    pub transcript: Option<String>,
    pub has_refined_transcript: bool,
    pub has_audio: bool,
    pub folder_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filed_reason: Option<String>,
    pub pinned: bool,
    pub template_id: Option<String>,
    pub speaker_aliases: HashMap<String, String>,
    pub apple_notes_synced: bool,
    pub enhanced_notes_engine: Option<String>,
    pub is_enhancing_notes: bool,
    pub can_continue: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice_id_enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meeting_tags_enabled: Option<bool>,
    #[serde(default)]
    pub screen_scenes: Vec<crate::meetings::MeetingScreenScene>,
}

impl MeetingRecord {
    /// Projects this persisted meeting record into the WebUI `MeetingDetail` DTO.
    pub fn to_detail(&self) -> MeetingDetail {
        let has_refined = self
            .refined_transcript_md
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        let transcript = if has_refined {
            self.refined_transcript_md.clone()
        } else {
            self.transcript_md.clone()
        };
        let can_open_in_google = self
            .calendar_account
            .as_deref()
            .map(|a| a.eq_ignore_ascii_case("google"))
            .unwrap_or(false);

        MeetingDetail {
            id: self.id.clone(),
            title: self.title.clone(),
            started_at: self.started_at.clone(),
            ended_at: self.ended_at.clone(),
            scheduled_start: self.scheduled_start.clone(),
            scheduled_end: self.scheduled_end.clone(),
            duration_seconds: self.duration_seconds,
            word_count: self.word_count,
            app_name: self.app_name.clone(),
            conferencing_url: self.conferencing_url.clone(),
            organizer: self.organizer.clone(),
            people: self.people.clone(),
            calendar_name: self.calendar_name.clone(),
            location: self.location.clone(),
            calendar_account: self.calendar_account.clone(),
            is_recurring: self.is_recurring,
            can_open_in_calendar: false,
            can_open_in_google,
            summary: self.summary.clone(),
            enhanced_notes: self.enhanced_notes.clone(),
            user_notes: self.user_notes.clone(),
            post_meeting_notes: self.post_meeting_notes.clone(),
            action_items: self.action_items.clone(),
            bookmarks: self.bookmarks.clone(),
            transcript,
            has_refined_transcript: has_refined,
            has_audio: self.has_audio || self.audio_path.is_some(),
            folder_id: self.folder_id.clone(),
            filed_reason: None,
            pinned: self.pinned,
            template_id: self.template_id.clone(),
            speaker_aliases: self.speaker_aliases.clone(),
            apple_notes_synced: false,
            enhanced_notes_engine: self.enhanced_notes_engine.clone(),
            is_enhancing_notes: false,
            can_continue: self.active_jsonl_path.is_none(),
            voice_id_enabled: None,
            meeting_tags_enabled: None,
            screen_scenes: self.screen_scenes.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DictionaryWordRecord {
    pub id: String,
    pub spoken: String,
    pub written: String,
    pub auto_learned: bool,
    pub suppressed: bool,
    pub created_at: String,
}

/// WebUI `DictionaryEntry` DTO matching `WebUI/src/bridge.ts:673-678`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DictionaryEntryDTO {
    pub id: String,
    pub spoken: String,
    pub written: String,
    pub auto_learned: bool,
}

impl From<&DictionaryWordRecord> for DictionaryEntryDTO {
    fn from(r: &DictionaryWordRecord) -> Self {
        Self {
            id: r.id.clone(),
            spoken: r.spoken.clone(),
            written: r.written.clone(),
            auto_learned: r.auto_learned,
        }
    }
}

/// WebUI `SmartLinkDTO` matching `WebUI/src/bridge.ts:292-298`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SmartLinkDTO {
    pub id: String,
    pub trigger: String,
    pub url: String,
    pub label: String,
    pub is_enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderRecord {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub emoji: Option<String>,
    pub built_in: bool,
    pub created_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarOrderRow {
    pub section: String,
    pub sort_mode: String,
    pub custom_order: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FilingRuleRecord {
    pub id: String,
    pub folder_id: String,
    pub kind: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingAutoFileMeta {
    pub meeting_id: String,
    pub handled: bool,
    pub filed_reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonProfileRecord {
    pub canonical_key: String,
    pub preferred_name: String,
    pub emails: Vec<String>,
    pub alias_keys: Vec<String>,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompanyProfileRecord {
    pub canonical_id: String,
    pub preferred_name: String,
    pub primary_domain: String,
    pub domains: Vec<String>,
    pub alias_ids: Vec<String>,
    pub updated_at: String,
}

/// WebUI `PersonalizationEntityDTO` matching `WebUI/src/bridge.ts:300-311`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalizationEntityDTO {
    pub id: String,
    pub value: String,
    #[serde(rename = "type")]
    pub entity_type: String,
    pub scope: String,
    pub confidence: f64,
    pub positive_count: i64,
    pub negative_count: i64,
    pub is_user_pinned: bool,
    pub is_suppressed: bool,
    pub eligibility: String,
}

/// WebUI `PersonalizationFormatPreferenceDTO` matching `WebUI/src/bridge.ts:313-323`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalizationFormatPreferenceDTO {
    pub id: String,
    pub category: String,
    pub scope: String,
    pub preferred_value: String,
    pub confidence: f64,
    pub positive_count: i64,
    pub negative_count: i64,
    pub is_suppressed: bool,
    pub eligibility: String,
}

/// WebUI `PersonalizationStyleDTO` matching `WebUI/src/bridge.ts:325-330`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonalizationStyleDTO {
    pub id: String,
    pub scope: String,
    pub evidence_count: i64,
    pub summary: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CorrectionEventRecord {
    pub id: String,
    pub spoken: String,
    pub corrected: String,
    pub app_name: Option<String>,
    pub bundle_id: Option<String>,
    #[serde(default)]
    pub surface_scope: Option<String>,
    #[serde(default)]
    pub verified_host: Option<String>,
    pub created_at: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AmbientSnapshotRecord {
    pub id: String,
    pub captured_at: String,
    pub app_name: String,
    pub process_name: String,
    pub window_title: Option<String>,
    pub url: Option<String>,
    pub text_snippet: Option<String>,
    pub duration_seconds: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceprintRecord {
    pub id: String,
    pub name: String,
    pub email: Option<String>,
    pub embedding: Vec<f32>,
    pub sample_count: i64,
    pub updated_at: String,
}

/// WebUI `WebhookDeliveryDTO` matching `WebUI/src/bridge.ts:398-409`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebhookDeliveryDTO {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meeting_id: Option<String>,
    pub event: String,
    #[serde(rename = "webhookURL")]
    pub webhook_url: String,
    pub state: String,
    pub attempts: i64,
    pub last_error: Option<String>,
    pub last_status_code: Option<i64>,
    pub created_at: String,
    pub last_attempt_at: Option<String>,
    pub next_attempt_at: Option<String>,
}

// ---------------------------------------------------------------------------
// .resonantbackup JSON bundle (cross-compatible with macOS CloudBackupBundle)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DictionaryBackupItem {
    pub spoken: String,
    pub written: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SmartLinkBackupItem {
    pub trigger: String,
    pub url: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_true")]
    pub is_enabled: bool,
}

fn default_true() -> bool {
    true
}

/// `.resonantbackup` JSON bundle containing settings snapshot, dictionary words,
/// and smart links (backward-compatible with macOS `CloudBackupBundle`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackupBundle {
    pub version: u32,
    pub exported_at: String,
    #[serde(default)]
    pub hotkey_trigger: Option<String>,
    #[serde(default)]
    pub hotkey_mode: Option<String>,
    #[serde(default)]
    pub transcription_language: Option<String>,
    #[serde(default)]
    pub primed_languages: Option<Vec<String>>,
    #[serde(default)]
    pub mcp_server_enabled: Option<bool>,
    #[serde(default)]
    pub settings: Option<PersistedSettings>,
    #[serde(default)]
    pub dictionary_entries: Vec<DictionaryBackupItem>,
    #[serde(default)]
    pub smart_links: Vec<SmartLinkBackupItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackupExportStats {
    pub entry_count: usize,
    pub smart_link_count: usize,
    pub byte_size: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BackupImportStats {
    pub dictionary_imported: usize,
    pub dictionary_skipped: usize,
    pub smart_links_imported: usize,
    pub smart_links_skipped: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PruneReport {
    pub dictations_deleted: usize,
    pub memos_deleted: usize,
    pub meetings_deleted: usize,
    pub ambient_snapshots_deleted: usize,
    pub correction_events_deleted: usize,
    pub webhook_deliveries_deleted: usize,
}

// ---------------------------------------------------------------------------
// DataStore implementation
// ---------------------------------------------------------------------------

/// Thread-safe SQLite store for all Resonant Windows persistent data.
#[derive(Debug, Clone)]
pub struct DataStore {
    conn: Arc<Mutex<Connection>>,
    db_path: PathBuf,
    quarantined_backup_path: Option<PathBuf>,
    company_graph_revision: Arc<AtomicU64>,
}

impl DataStore {
    /// Opens or creates the SQLite store at `db_path`.
    ///
    /// Configures WAL mode, foreign keys, and 5-second busy timeout, then verifies
    /// integrity with `PRAGMA quick_check`. If the database is corrupt, quarantines
    /// the DB family to `Resonant-corrupt-<unix_ts>.db` and rebuilds cleanly.
    pub fn open(db_path: impl AsRef<Path>) -> Result<Self> {
        let db_path = db_path.as_ref().to_path_buf();
        if let Some(parent) = db_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).context("create database directory")?;
            }
        }

        match Self::try_open_and_init(&db_path) {
            Ok(conn) => Ok(Self {
                conn: Arc::new(Mutex::new(conn)),
                db_path,
                quarantined_backup_path: None,
                company_graph_revision: Arc::new(AtomicU64::new(0)),
            }),
            Err(open_err) => {
                tracing::error!(
                    path = %db_path.display(),
                    error = %open_err,
                    "SQLite store failed integrity/open check; quarantining and rebuilding"
                );
                let backup = quarantine_corrupt_db(&db_path);
                let conn = Self::try_open_and_init(&db_path)
                    .context("rebuild clean SQLite database after quarantine")?;
                Ok(Self {
                    conn: Arc::new(Mutex::new(conn)),
                    db_path,
                    quarantined_backup_path: backup,
                    company_graph_revision: Arc::new(AtomicU64::new(0)),
                })
            }
        }
    }

    /// Path to the active SQLite database file.
    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    /// If a corrupt database was quarantined on startup, returns the quarantine path.
    pub fn quarantined_backup_path(&self) -> Option<&Path> {
        self.quarantined_backup_path.as_deref()
    }

    pub fn company_graph_revision(&self) -> u64 {
        self.company_graph_revision.load(Ordering::SeqCst)
    }

    pub fn bump_company_graph_revision(&self) -> u64 {
        self.company_graph_revision.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// Runs an organization read-validate-write sequence inside a single SQLite
    /// mutex lock + transaction, advancing `company_graph_revision` only after commit.
    pub(crate) fn run_org_tx<T, E, M, F>(
        &self,
        map_db_err: M,
        f: F,
    ) -> std::result::Result<(T, u64), E>
    where
        M: Fn(anyhow::Error) -> E + Copy,
        F: FnOnce(&Connection, u64) -> std::result::Result<(T, bool), E>,
    {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let current_rev = self.company_graph_revision.load(Ordering::SeqCst);
        let tx = conn
            .unchecked_transaction()
            .map_err(|e| map_db_err(e.into()))?;
        let (value, bump) = f(&tx, current_rev)?;
        tx.commit().map_err(|e| map_db_err(e.into()))?;
        let final_rev = if bump {
            self.company_graph_revision.fetch_add(1, Ordering::SeqCst) + 1
        } else {
            current_rev
        };
        Ok((value, final_rev))
    }

    /// Runs `PRAGMA quick_check` on the live connection.
    pub fn quick_check(&self) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        run_quick_check(&conn)
    }

    fn try_open_and_init(db_path: &Path) -> Result<Connection> {
        let conn = Connection::open(db_path)
            .with_context(|| format!("open SQLite database at {}", db_path.display()))?;
        conn.busy_timeout(Duration::from_millis(5000))
            .context("set SQLite busy_timeout")?;

        // Check existing database integrity before mutating schema.
        let healthy = run_quick_check(&conn).context("PRAGMA quick_check failed")?;
        if !healthy {
            return Err(anyhow!("PRAGMA quick_check reported database corruption"));
        }

        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA foreign_keys = ON;",
        )
        .context("configure SQLite pragmas")?;

        conn.execute_batch(SCHEMA_SQL)
            .context("initialize SQLite schema")?;

        let _ = conn.execute("ALTER TABLE webhook_deliveries ADD COLUMN meeting_id TEXT", []);
        let _ = conn.execute("ALTER TABLE meetings ADD COLUMN enhanced_notes_engine TEXT", []);
        let _ = conn.execute("ALTER TABLE meetings ADD COLUMN screen_scenes_json TEXT NOT NULL DEFAULT '[]'", []);
        let _ = conn.execute("ALTER TABLE meetings ADD COLUMN calendar_event_id TEXT", []);
        let _ = conn.execute("ALTER TABLE folders ADD COLUMN emoji TEXT", []);
        let _ = conn.execute("ALTER TABLE correction_events ADD COLUMN surface_scope TEXT", []);
        let _ = conn.execute("ALTER TABLE correction_events ADD COLUMN verified_host TEXT", []);

        Ok(conn)
    }

    // -----------------------------------------------------------------------
    // Dictations CRUD
    // -----------------------------------------------------------------------

    pub fn insert_dictation(&self, d: &DictationRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tags_json = serde_json::to_string(&d.tags)?;
        conn.execute(
            "INSERT OR REPLACE INTO dictations (
                id, title, text, raw_text, created_at, app_name, bundle_id, url,
                duration_seconds, word_count, folder_path, audio_path, tags_json,
                context_json, mode, external_id
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
            params![
                d.id,
                d.title,
                d.text,
                d.raw_text,
                d.created_at,
                d.app_name,
                d.bundle_id,
                d.url,
                d.duration_seconds,
                d.word_count,
                d.folder_path,
                d.audio_path,
                tags_json,
                d.context_json,
                d.mode,
                d.external_id,
            ],
        )?;
        Ok(())
    }

    pub fn get_dictation(&self, id: &str) -> Result<Option<DictationRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.query_row(
            "SELECT id, title, text, raw_text, created_at, app_name, bundle_id, url,
                    duration_seconds, word_count, folder_path, audio_path, tags_json,
                    context_json, mode, external_id
             FROM dictations WHERE id = ?1",
            params![id],
            row_to_dictation,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_dictations(&self, limit: Option<usize>) -> Result<Vec<DictationRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = match limit {
            Some(n) => format!(
                "SELECT id, title, text, raw_text, created_at, app_name, bundle_id, url,
                        duration_seconds, word_count, folder_path, audio_path, tags_json,
                        context_json, mode, external_id
                 FROM dictations ORDER BY created_at DESC LIMIT {n}"
            ),
            None => "SELECT id, title, text, raw_text, created_at, app_name, bundle_id, url,
                            duration_seconds, word_count, folder_path, audio_path, tags_json,
                            context_json, mode, external_id
                     FROM dictations ORDER BY created_at DESC"
                .to_string(),
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt
            .query_map([], row_to_dictation)?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn update_dictation_tags(&self, id: &str, tags: &[String]) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tags_json = serde_json::to_string(tags)?;
        let changed = conn.execute(
            "UPDATE dictations SET tags_json = ?2 WHERE id = ?1",
            params![id, tags_json],
        )?;
        Ok(changed > 0)
    }

    pub fn update_dictation_context_json(&self, id: &str, context_json: Option<&str>) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE dictations SET context_json = ?2 WHERE id = ?1",
            params![id, context_json],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_dictation(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM dictations WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn count_dictations(&self) -> Result<usize> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM dictations", [], |r| r.get(0))?;
        Ok(count.max(0) as usize)
    }

    pub fn exists_dictation_external_id(&self, external_id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let found: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM dictations WHERE external_id = ?1 LIMIT 1",
                params![external_id],
                |r| r.get(0),
            )
            .optional()?;
        Ok(found.is_some())
    }

    // -----------------------------------------------------------------------
    // Memos CRUD
    // -----------------------------------------------------------------------

    pub fn insert_memo(&self, m: &MemoRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tags_json = serde_json::to_string(&m.tags)?;
        conn.execute(
            "INSERT OR REPLACE INTO memos (
                id, title, text, created_at, duration_seconds, word_count, audio_path, tags_json
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                m.id,
                m.title,
                m.text,
                m.created_at,
                m.duration_seconds,
                m.word_count,
                m.audio_path,
                tags_json,
            ],
        )?;
        Ok(())
    }

    pub fn get_memo(&self, id: &str) -> Result<Option<MemoRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.query_row(
            "SELECT id, title, text, created_at, duration_seconds, word_count, audio_path, tags_json
             FROM memos WHERE id = ?1",
            params![id],
            row_to_memo,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_memos(&self, limit: Option<usize>) -> Result<Vec<MemoRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = match limit {
            Some(n) => format!(
                "SELECT id, title, text, created_at, duration_seconds, word_count, audio_path, tags_json
                 FROM memos ORDER BY created_at DESC LIMIT {n}"
            ),
            None => "SELECT id, title, text, created_at, duration_seconds, word_count, audio_path, tags_json
                     FROM memos ORDER BY created_at DESC"
                .to_string(),
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt
            .query_map([], row_to_memo)?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn update_memo_tags(&self, id: &str, tags: &[String]) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tags_json = serde_json::to_string(tags)?;
        let changed = conn.execute(
            "UPDATE memos SET tags_json = ?2 WHERE id = ?1",
            params![id, tags_json],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_memo(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM memos WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn count_memos(&self) -> Result<usize> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM memos", [], |r| r.get(0))?;
        Ok(count.max(0) as usize)
    }

    // -----------------------------------------------------------------------
    // Meetings CRUD
    // -----------------------------------------------------------------------

    pub fn insert_meeting(&self, m: &MeetingRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        insert_meeting_conn(&conn, m)
    }

    /// Atomically loads, verifies expected note values if provided, mutates, and persists a meeting.
    pub fn update_meeting_atomic<F>(
        &self,
        id: &str,
        expected_user_notes: Option<&str>,
        expected_post_meeting_notes: Option<&str>,
        apply: F,
    ) -> Result<Option<MeetingUpdateOutcome>>
    where
        F: FnOnce(&mut MeetingRecord) -> Result<()>,
    {
        let mut conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let Some(mut rec) = get_meeting_conn(&tx, id)? else {
            return Ok(None);
        };
        if let Some(exp) = expected_user_notes {
            if rec.user_notes.as_deref().unwrap_or("") != exp {
                return Ok(Some(MeetingUpdateOutcome::Conflict(rec)));
            }
        }
        if let Some(exp) = expected_post_meeting_notes {
            if rec.post_meeting_notes.as_deref().unwrap_or("") != exp {
                return Ok(Some(MeetingUpdateOutcome::Conflict(rec)));
            }
        }
        apply(&mut rec)?;
        insert_meeting_conn(&tx, &rec)?;
        tx.commit()?;
        Ok(Some(MeetingUpdateOutcome::Updated(rec)))
    }

    /// Persists a provisional or background-finalized meeting record without clobbering
    /// concurrent user or organization edits (title, notes, folder, pin, tags, aliases,
    /// owner-matched action item completions, and synced Markdown checkboxes).
    pub fn upsert_provisional_meeting_preserving_user_edits(
        &self,
        generated: &MeetingRecord,
        prefer_incoming_user_notes: bool,
    ) -> Result<MeetingRecord> {
        let empty_cleared = std::collections::HashSet::new();
        self.upsert_provisional_meeting_preserving_user_edits_with_cleared_aliases(
            generated,
            prefer_incoming_user_notes,
            &empty_cleared,
        )
    }

    /// Variant of `upsert_provisional_meeting_preserving_user_edits` that also strips speaker
    /// alias keys explicitly cleared while a continuation/finalization was in flight so stale
    /// seed snapshots do not resurrect deleted aliases.
    pub fn upsert_provisional_meeting_preserving_user_edits_with_cleared_aliases(
        &self,
        generated: &MeetingRecord,
        prefer_incoming_user_notes: bool,
        cleared_alias_keys: &std::collections::HashSet<String>,
    ) -> Result<MeetingRecord> {
        let mut conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut rec = generated.clone();
        for key in cleared_alias_keys {
            rec.speaker_aliases.remove(key);
        }
        if let Some(existing) = get_meeting_conn(&tx, &rec.id)? {
            if !existing.title.trim().is_empty() {
                rec.title = existing.title;
            }
            if !prefer_incoming_user_notes {
                rec.user_notes = existing.user_notes;
            }
            rec.post_meeting_notes = existing.post_meeting_notes;
            rec.folder_id = existing.folder_id;
            rec.pinned = existing.pinned;
            rec.tags = existing.tags;
            rec.speaker_aliases = existing.speaker_aliases;
            if rec.action_items.is_empty() && !existing.action_items.is_empty() {
                rec.action_items = existing.action_items;
            } else if let Some(synced_notes) =
                crate::meetings::action_items::preserve_action_item_completions_on_records(
                    &existing.action_items,
                    &mut rec.action_items,
                    rec.enhanced_notes.as_deref(),
                )
            {
                rec.enhanced_notes = Some(synced_notes);
            }
        }
        insert_meeting_conn(&tx, &rec)?;
        tx.commit()?;
        Ok(rec)
    }

    /// Persists a background-finalized meeting record without clobbering concurrent user or
    /// organization edits (notes, title, folder, pin, tags, aliases, completed action items).
    pub fn upsert_meeting_preserving_user_edits(
        &self,
        generated: &MeetingRecord,
    ) -> Result<MeetingRecord> {
        self.upsert_provisional_meeting_preserving_user_edits(generated, false)
    }

    /// Finalization variant of `upsert_meeting_preserving_user_edits` that honors speaker alias
    /// removals made while finalization was running.
    pub fn upsert_meeting_preserving_user_edits_with_cleared_aliases(
        &self,
        generated: &MeetingRecord,
        cleared_alias_keys: &std::collections::HashSet<String>,
    ) -> Result<MeetingRecord> {
        self.upsert_provisional_meeting_preserving_user_edits_with_cleared_aliases(
            generated,
            false,
            cleared_alias_keys,
        )
    }

    pub fn get_meeting(&self, id: &str) -> Result<Option<MeetingRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        get_meeting_conn(&conn, id)
    }

    pub fn list_meetings(&self, limit: Option<usize>) -> Result<Vec<MeetingRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_meetings_conn(&conn, false, limit)
    }

    pub fn list_completed_meetings(&self, limit: Option<usize>) -> Result<Vec<MeetingRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_meetings_conn(&conn, true, limit)
    }

    pub fn list_active_meetings(&self) -> Result<Vec<MeetingRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let all = list_meetings_conn(&conn, false, None)?;
        Ok(all
            .into_iter()
            .filter(|m| m.active_jsonl_path.is_some())
            .collect())
    }

    pub fn autosave_meeting_notes(
        &self,
        id: &str,
        user_notes: Option<&str>,
        bookmarks: &[Bookmark],
        duration_seconds: f64,
        ended_at: &str,
    ) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let bookmarks_json = serde_json::to_string(bookmarks)?;
        let changed = conn.execute(
            "UPDATE meetings
                SET user_notes = ?2,
                    bookmarks_json = ?3,
                    duration_seconds = ?4,
                    ended_at = ?5
              WHERE id = ?1",
            params![id, user_notes, bookmarks_json, duration_seconds, ended_at],
        )?;
        Ok(changed > 0)
    }

    pub fn update_meeting(&self, m: &MeetingRecord) -> Result<()> {
        self.insert_meeting(m)
    }

    pub fn set_meeting_folder(&self, meeting_id: &str, folder_id: Option<&str>) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE meetings SET folder_id = ?2 WHERE id = ?1",
            params![meeting_id, folder_id],
        )?;
        Ok(changed > 0)
    }

    pub fn clear_folder_from_meetings(&self, folder_id: &str) -> Result<usize> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.unchecked_transaction()?;
        let now = Utc::now().to_rfc3339();
        tx.execute(
            "UPDATE meeting_autofile_meta
                SET filed_reason = NULL, updated_at = ?2
              WHERE meeting_id IN (SELECT id FROM meetings WHERE folder_id = ?1)",
            params![folder_id, now],
        )?;
        let changed = tx.execute(
            "UPDATE meetings SET folder_id = NULL WHERE folder_id = ?1",
            params![folder_id],
        )?;
        tx.commit()?;
        Ok(changed)
    }

    pub fn set_manual_meeting_folder(&self, meeting_id: &str, folder_id: Option<&str>) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.unchecked_transaction()?;
        let changed = tx.execute(
            "UPDATE meetings SET folder_id = ?2 WHERE id = ?1",
            params![meeting_id, folder_id],
        )?;
        if changed > 0 {
            let now = Utc::now().to_rfc3339();
            tx.execute(
                "INSERT INTO meeting_autofile_meta (meeting_id, handled, filed_reason, updated_at)
                 VALUES (?1, 1, NULL, ?2)
                 ON CONFLICT(meeting_id) DO UPDATE SET
                     handled = 1,
                     filed_reason = NULL,
                     updated_at = excluded.updated_at",
                params![meeting_id, now],
            )?;
        }
        tx.commit()?;
        Ok(changed > 0)
    }

    pub fn list_filing_rules(&self) -> Result<Vec<FilingRuleRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_filing_rules_conn(&conn)
    }

    pub fn replace_filing_rules(&self, rules: &[FilingRuleRecord]) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.unchecked_transaction()?;
        replace_filing_rules_conn(&tx, rules)?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_filing_rules_for_folder(&self, folder_id: &str) -> Result<usize> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "DELETE FROM filing_rules WHERE folder_id = ?1",
            params![folder_id],
        )?;
        Ok(changed)
    }

    pub fn list_meeting_autofile_meta(&self) -> Result<HashMap<String, MeetingAutoFileMeta>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_meeting_autofile_meta_conn(&conn)
    }

    pub fn batch_set_meeting_folders(
        &self,
        assignments: &[(String, Option<String>)],
        meta_updates: &[MeetingAutoFileMeta],
        rules: Option<&[FilingRuleRecord]>,
    ) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.unchecked_transaction()?;
        batch_set_meeting_folders_conn(&tx, assignments, meta_updates, rules)?;
        tx.commit()?;
        Ok(())
    }

    pub fn update_meeting_tags(&self, id: &str, tags: &[String]) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tags_json = serde_json::to_string(tags)?;
        let changed = conn.execute(
            "UPDATE meetings SET tags_json = ?2 WHERE id = ?1",
            params![id, tags_json],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_meeting(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM meetings WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn count_completed_meetings(&self) -> Result<usize> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM meetings WHERE active_jsonl_path IS NULL",
            [],
            |r| r.get(0),
        )?;
        Ok(count.max(0) as usize)
    }

    // -----------------------------------------------------------------------
    // Dictionary words CRUD
    // -----------------------------------------------------------------------

    pub fn insert_dictionary_word(&self, word: &DictionaryWordRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute(
            "INSERT OR REPLACE INTO dictionary_words (
                id, spoken, written, auto_learned, suppressed, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                word.id,
                word.spoken,
                word.written,
                word.auto_learned as i64,
                word.suppressed as i64,
                word.created_at,
            ],
        )?;
        Ok(())
    }

    pub fn insert_dictionary_word_if_spoken_absent(
        &self,
        word: &DictionaryWordRecord,
    ) -> Result<bool> {
        let spoken = word.spoken.trim();
        let written = word.written.trim();
        if spoken.is_empty() || written.is_empty() || spoken == written {
            return Ok(false);
        }
        let normalize_spoken =
            |s: &str| s.trim().replace(['\u{2019}', '\u{2018}'], "'").to_lowercase();
        let spoken_lower = normalize_spoken(spoken);
        let conn = self.conn.lock().expect("db mutex poisoned");
        {
            let mut stmt = conn.prepare("SELECT spoken FROM dictionary_words")?;
            let exists = stmt
                .query_map([], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .into_iter()
                .any(|existing| normalize_spoken(&existing) == spoken_lower);
            if exists {
                return Ok(false);
            }
        }
        let inserted = conn.execute(
            "INSERT INTO dictionary_words (
                id, spoken, written, auto_learned, suppressed, created_at
             )
             SELECT ?1, ?2, ?3, ?4, ?5, ?6
             WHERE NOT EXISTS (
                 SELECT 1 FROM dictionary_words
                 WHERE lower(trim(spoken)) = lower(trim(?2))
             )",
            params![
                word.id,
                spoken,
                written,
                word.auto_learned as i64,
                word.suppressed as i64,
                word.created_at,
            ],
        )?;
        Ok(inserted > 0)
    }

    pub fn list_dictionary_words(&self, include_suppressed: bool) -> Result<Vec<DictionaryWordRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = if include_suppressed {
            "SELECT id, spoken, written, auto_learned, suppressed, created_at
             FROM dictionary_words ORDER BY created_at DESC"
        } else {
            "SELECT id, spoken, written, auto_learned, suppressed, created_at
             FROM dictionary_words WHERE suppressed = 0 ORDER BY created_at DESC"
        };
        let mut stmt = conn.prepare(sql)?;
        let rows = stmt
            .query_map([], |row| {
                Ok(DictionaryWordRecord {
                    id: row.get(0)?,
                    spoken: row.get(1)?,
                    written: row.get(2)?,
                    auto_learned: row.get::<_, i64>(3)? != 0,
                    suppressed: row.get::<_, i64>(4)? != 0,
                    created_at: row.get(5)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn set_dictionary_word_suppressed(&self, id: &str, suppressed: bool) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE dictionary_words SET suppressed = ?2 WHERE id = ?1",
            params![id, suppressed as i64],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_dictionary_word(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM dictionary_words WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn suppress_auto_learned_dictionary_word(
        &self,
        id: &str,
        expected_spoken: &str,
        expected_written: &str,
    ) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE dictionary_words
             SET suppressed = 1
             WHERE id = ?1
               AND auto_learned = 1
               AND suppressed = 0
               AND lower(trim(spoken)) = lower(trim(?2))
               AND trim(written) = trim(?3)",
            params![id, expected_spoken, expected_written],
        )?;
        Ok(changed > 0)
    }

    // -----------------------------------------------------------------------
    // Smart links CRUD
    // -----------------------------------------------------------------------

    pub fn insert_smart_link(&self, link: &SmartLinkDTO) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute(
            "INSERT OR REPLACE INTO smart_links (id, trigger, url, label, is_enabled)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                link.id,
                link.trigger,
                link.url,
                link.label,
                link.is_enabled as i64,
            ],
        )?;
        Ok(())
    }

    pub fn list_smart_links(&self) -> Result<Vec<SmartLinkDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT id, trigger, url, label, is_enabled FROM smart_links ORDER BY trigger ASC",
        )?;
        let rows = stmt
            .query_map([], |row| {
                Ok(SmartLinkDTO {
                    id: row.get(0)?,
                    trigger: row.get(1)?,
                    url: row.get(2)?,
                    label: row.get(3)?,
                    is_enabled: row.get::<_, i64>(4)? != 0,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn update_smart_link(&self, link: &SmartLinkDTO) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE smart_links SET trigger = ?2, url = ?3, label = ?4, is_enabled = ?5
             WHERE id = ?1",
            params![
                link.id,
                link.trigger,
                link.url,
                link.label,
                link.is_enabled as i64,
            ],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_smart_link(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM smart_links WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    // -----------------------------------------------------------------------
    // Folders, hidden_people, hidden_companies, sidebar_order CRUD
    // -----------------------------------------------------------------------

    pub fn insert_folder(&self, folder: &FolderRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        upsert_folder_conn(&conn, folder)
    }

    pub fn get_folder(&self, id: &str) -> Result<Option<FolderRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.query_row(
            "SELECT id, name, emoji, built_in, created_at FROM folders WHERE id = ?1",
            params![id],
            |row| {
                Ok(FolderRecord {
                    id: row.get(0)?,
                    name: row.get(1)?,
                    emoji: row.get(2)?,
                    built_in: row.get::<_, i64>(3)? != 0,
                    created_at: row.get(4)?,
                })
            },
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_folders(&self) -> Result<Vec<FolderRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_folders_conn(&conn)
    }

    pub fn rename_folder(&self, id: &str, name: &str) -> Result<bool> {
        self.update_folder(id, name, None)
    }

    pub fn update_folder(
        &self,
        id: &str,
        name: &str,
        emoji: Option<Option<&str>>,
    ) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = match emoji {
            None => conn.execute(
                "UPDATE folders SET name = ?2 WHERE id = ?1",
                params![id, name],
            )?,
            Some(next_emoji) => conn.execute(
                "UPDATE folders SET name = ?2, emoji = ?3 WHERE id = ?1",
                params![id, name, next_emoji],
            )?,
        };
        Ok(changed > 0)
    }

    pub fn delete_folder(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let is_built_in: Option<i64> = conn
            .query_row(
                "SELECT built_in FROM folders WHERE id = ?1",
                params![id],
                |r| r.get(0),
            )
            .optional()?;
        if is_built_in == Some(1) {
            let _ = conn.execute(
                "INSERT OR IGNORE INTO removed_built_in_folders (id) VALUES (?1)",
                params![id],
            );
        }
        let changed = conn.execute("DELETE FROM folders WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn list_removed_built_in_folders(&self) -> Result<HashSet<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_removed_built_in_folders_conn(&conn)
    }

    pub fn list_hidden_people(&self) -> Result<Vec<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt =
            conn.prepare("SELECT person_key FROM hidden_people ORDER BY hidden_at ASC")?;
        let rows = stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn set_hidden_people(&self, keys: &[String], hidden: bool) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let now = Utc::now().to_rfc3339();
        for key in keys {
            if hidden {
                conn.execute(
                    "INSERT OR IGNORE INTO hidden_people (person_key, hidden_at) VALUES (?1, ?2)",
                    params![key, now],
                )?;
            } else {
                conn.execute(
                    "DELETE FROM hidden_people WHERE person_key = ?1",
                    params![key],
                )?;
            }
        }
        Ok(())
    }

    pub fn list_hidden_companies(&self) -> Result<Vec<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt =
            conn.prepare("SELECT domain FROM hidden_companies ORDER BY hidden_at ASC")?;
        let rows = stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn set_hidden_companies(&self, domains: &[String], hidden: bool) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let now = Utc::now().to_rfc3339();
        for domain in domains {
            if hidden {
                conn.execute(
                    "INSERT OR IGNORE INTO hidden_companies (domain, hidden_at) VALUES (?1, ?2)",
                    params![domain, now],
                )?;
            } else {
                conn.execute(
                    "DELETE FROM hidden_companies WHERE domain = ?1",
                    params![domain],
                )?;
            }
        }
        Ok(())
    }

    pub fn upsert_sidebar_order_row(&self, row: &SidebarOrderRow) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let order_json = serde_json::to_string(&row.custom_order)?;
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT OR REPLACE INTO sidebar_order (section, sort_mode, custom_order_json, updated_at)
             VALUES (?1, ?2, ?3, ?4)",
            params![row.section, row.sort_mode, order_json, now],
        )?;
        Ok(())
    }

    pub fn list_sidebar_order_rows(&self) -> Result<Vec<SidebarOrderRow>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT section, sort_mode, custom_order_json FROM sidebar_order ORDER BY section ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                let raw_order: String = r.get(2)?;
                let custom_order = serde_json::from_str(&raw_order).unwrap_or_default();
                Ok(SidebarOrderRow {
                    section: r.get(0)?,
                    sort_mode: r.get(1)?,
                    custom_order,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    // -----------------------------------------------------------------------
    // Personalization tables CRUD
    // -----------------------------------------------------------------------

    pub fn upsert_personalization_entity(&self, entity: &PersonalizationEntityDTO) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT OR REPLACE INTO personalization_entities (
                id, value, entity_type, scope, confidence, positive_count, negative_count,
                is_user_pinned, is_suppressed, eligibility, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                entity.id,
                entity.value,
                entity.entity_type,
                entity.scope,
                entity.confidence,
                entity.positive_count,
                entity.negative_count,
                entity.is_user_pinned as i64,
                entity.is_suppressed as i64,
                entity.eligibility,
                now,
            ],
        )?;
        Ok(())
    }

    pub fn list_personalization_entities(&self) -> Result<Vec<PersonalizationEntityDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT id, value, entity_type, scope, confidence, positive_count, negative_count,
                    is_user_pinned, is_suppressed, eligibility
             FROM personalization_entities ORDER BY confidence DESC, value ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(PersonalizationEntityDTO {
                    id: r.get(0)?,
                    value: r.get(1)?,
                    entity_type: r.get(2)?,
                    scope: r.get(3)?,
                    confidence: r.get(4)?,
                    positive_count: r.get(5)?,
                    negative_count: r.get(6)?,
                    is_user_pinned: r.get::<_, i64>(7)? != 0,
                    is_suppressed: r.get::<_, i64>(8)? != 0,
                    eligibility: r.get(9)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn set_personalization_entity_pinned(&self, id: &str, pinned: bool) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE personalization_entities SET is_user_pinned = ?2 WHERE id = ?1",
            params![id, pinned as i64],
        )?;
        Ok(changed > 0)
    }

    pub fn set_personalization_entity_suppressed(&self, id: &str, suppressed: bool) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE personalization_entities SET is_suppressed = ?2 WHERE id = ?1",
            params![id, suppressed as i64],
        )?;
        Ok(changed > 0)
    }

    pub fn upsert_format_pref(&self, pref: &PersonalizationFormatPreferenceDTO) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT OR REPLACE INTO personalization_format_prefs (
                id, category, scope, preferred_value, confidence, positive_count,
                negative_count, is_suppressed, eligibility, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                pref.id,
                pref.category,
                pref.scope,
                pref.preferred_value,
                pref.confidence,
                pref.positive_count,
                pref.negative_count,
                pref.is_suppressed as i64,
                pref.eligibility,
                now,
            ],
        )?;
        Ok(())
    }

    pub fn list_format_prefs(&self) -> Result<Vec<PersonalizationFormatPreferenceDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT id, category, scope, preferred_value, confidence, positive_count,
                    negative_count, is_suppressed, eligibility
             FROM personalization_format_prefs ORDER BY confidence DESC, category ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(PersonalizationFormatPreferenceDTO {
                    id: r.get(0)?,
                    category: r.get(1)?,
                    scope: r.get(2)?,
                    preferred_value: r.get(3)?,
                    confidence: r.get(4)?,
                    positive_count: r.get(5)?,
                    negative_count: r.get(6)?,
                    is_suppressed: r.get::<_, i64>(7)? != 0,
                    eligibility: r.get(8)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn set_format_pref_suppressed(&self, id: &str, suppressed: bool) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute(
            "UPDATE personalization_format_prefs SET is_suppressed = ?2 WHERE id = ?1",
            params![id, suppressed as i64],
        )?;
        Ok(changed > 0)
    }

    pub fn upsert_personalization_style(&self, style: &PersonalizationStyleDTO) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "INSERT OR REPLACE INTO personalization_styles (
                id, scope, evidence_count, summary, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![style.id, style.scope, style.evidence_count, style.summary, now],
        )?;
        Ok(())
    }

    pub fn list_personalization_styles(&self) -> Result<Vec<PersonalizationStyleDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT id, scope, evidence_count, summary
             FROM personalization_styles ORDER BY evidence_count DESC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(PersonalizationStyleDTO {
                    id: r.get(0)?,
                    scope: r.get(1)?,
                    evidence_count: r.get(2)?,
                    summary: r.get(3)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn insert_correction_event(&self, ev: &CorrectionEventRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute(
            "INSERT OR REPLACE INTO correction_events (
                id, spoken, corrected, app_name, bundle_id, surface_scope, verified_host, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                ev.id,
                ev.spoken,
                ev.corrected,
                ev.app_name,
                ev.bundle_id,
                ev.surface_scope,
                ev.verified_host,
                ev.created_at
            ],
        )?;
        Ok(())
    }

    pub fn list_correction_events(&self, limit: Option<usize>) -> Result<Vec<CorrectionEventRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = match limit {
            Some(n) => format!(
                "SELECT id, spoken, corrected, app_name, bundle_id, surface_scope, verified_host, created_at
                 FROM correction_events ORDER BY created_at DESC LIMIT {n}"
            ),
            None => "SELECT id, spoken, corrected, app_name, bundle_id, surface_scope, verified_host, created_at
                     FROM correction_events ORDER BY created_at DESC"
                .to_string(),
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt
            .query_map([], |r| {
                Ok(CorrectionEventRecord {
                    id: r.get(0)?,
                    spoken: r.get(1)?,
                    corrected: r.get(2)?,
                    app_name: r.get(3)?,
                    bundle_id: r.get(4)?,
                    surface_scope: r.get(5)?,
                    verified_host: r.get(6)?,
                    created_at: r.get(7)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn delete_correction_event(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let deleted = conn.execute("DELETE FROM correction_events WHERE id = ?1", params![id])?;
        Ok(deleted > 0)
    }

    pub fn clear_personalization(&self) -> Result<()> {
        let mut conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for sql in [
            "DELETE FROM personalization_entities",
            "DELETE FROM personalization_format_prefs",
            "DELETE FROM personalization_styles",
            "DELETE FROM correction_events",
        ] {
            tx.execute(sql, [])?;
        }
        tx.commit()?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Ambient snapshots CRUD
    // -----------------------------------------------------------------------

    pub fn insert_ambient_snapshot(&self, snap: &AmbientSnapshotRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute(
            "INSERT OR REPLACE INTO ambient_snapshots (
                id, captured_at, app_name, process_name, window_title, url,
                text_snippet, duration_seconds
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                snap.id,
                snap.captured_at,
                snap.app_name,
                snap.process_name,
                snap.window_title,
                snap.url,
                snap.text_snippet,
                snap.duration_seconds,
            ],
        )?;
        Ok(())
    }

    pub fn list_ambient_snapshots(&self, limit: Option<usize>) -> Result<Vec<AmbientSnapshotRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = match limit {
            Some(n) => format!(
                "SELECT id, captured_at, app_name, process_name, window_title, url,
                        text_snippet, duration_seconds
                 FROM ambient_snapshots ORDER BY captured_at DESC LIMIT {n}"
            ),
            None => "SELECT id, captured_at, app_name, process_name, window_title, url,
                            text_snippet, duration_seconds
                     FROM ambient_snapshots ORDER BY captured_at DESC"
                .to_string(),
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt
            .query_map([], |r| {
                Ok(AmbientSnapshotRecord {
                    id: r.get(0)?,
                    captured_at: r.get(1)?,
                    app_name: r.get(2)?,
                    process_name: r.get(3)?,
                    window_title: r.get(4)?,
                    url: r.get(5)?,
                    text_snippet: r.get(6)?,
                    duration_seconds: r.get(7)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    // -----------------------------------------------------------------------
    // Organization profiles, merges & dismissals CRUD
    // -----------------------------------------------------------------------

    pub fn list_person_profiles(&self) -> Result<Vec<PersonProfileRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_person_profiles_conn(&conn)
    }

    pub fn list_dismissed_person_merges(&self) -> Result<Vec<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_dismissed_person_merges_conn(&conn)
    }

    pub fn list_company_profiles(&self) -> Result<Vec<CompanyProfileRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_company_profiles_conn(&conn)
    }

    pub fn list_dismissed_filing_suggestions(&self) -> Result<HashSet<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_dismissed_filing_suggestions_conn(&conn)
    }

    pub fn add_dismissed_filing_suggestion(&self, meeting_id: &str) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        add_dismissed_filing_suggestion_conn(&conn, meeting_id)?;
        self.company_graph_revision.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }

    pub fn list_dismissed_rule_offers(&self) -> Result<HashSet<String>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_dismissed_rule_offers_conn(&conn)
    }

    pub fn add_dismissed_rule_offer(&self, company_key: &str) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        add_dismissed_rule_offer_conn(&conn, company_key)?;
        self.company_graph_revision.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }

    pub fn list_dismissed_person_links(&self) -> Result<HashSet<(String, String)>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        list_dismissed_person_links_conn(&conn)
    }

    pub fn add_dismissed_person_link(&self, company_key: &str, person_key: &str) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        add_dismissed_person_link_conn(&conn, company_key, person_key)?;
        self.company_graph_revision.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Voiceprints CRUD
    // -----------------------------------------------------------------------

    pub fn upsert_voiceprint(&self, vp: &VoiceprintRecord) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let embedding_json = serde_json::to_string(&vp.embedding)?;
        conn.execute(
            "INSERT OR REPLACE INTO voiceprints (
                id, name, email, embedding_json, sample_count, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                vp.id,
                vp.name,
                vp.email,
                embedding_json,
                vp.sample_count,
                vp.updated_at,
            ],
        )?;
        Ok(())
    }

    pub fn list_voiceprints(&self) -> Result<Vec<VoiceprintRecord>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let mut stmt = conn.prepare(
            "SELECT id, name, email, embedding_json, sample_count, updated_at
             FROM voiceprints ORDER BY updated_at DESC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                let raw_emb: String = r.get(3)?;
                let embedding = serde_json::from_str(&raw_emb).unwrap_or_default();
                Ok(VoiceprintRecord {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    email: r.get(2)?,
                    embedding,
                    sample_count: r.get(4)?,
                    updated_at: r.get(5)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn delete_voiceprint(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let changed = conn.execute("DELETE FROM voiceprints WHERE id = ?1", params![id])?;
        Ok(changed > 0)
    }

    pub fn clear_voiceprints(&self) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute("DELETE FROM voiceprints", [])?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Webhook deliveries CRUD
    // -----------------------------------------------------------------------

    pub fn upsert_webhook_delivery(&self, d: &WebhookDeliveryDTO) -> Result<()> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.execute(
            "INSERT OR REPLACE INTO webhook_deliveries (
                id, meeting_id, event, webhook_url, state, attempts, last_error, last_status_code,
                created_at, last_attempt_at, next_attempt_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                d.id,
                d.meeting_id,
                d.event,
                d.webhook_url,
                d.state,
                d.attempts,
                d.last_error,
                d.last_status_code,
                d.created_at,
                d.last_attempt_at,
                d.next_attempt_at,
            ],
        )?;
        Ok(())
    }

    pub fn get_webhook_delivery(&self, id: &str) -> Result<Option<WebhookDeliveryDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        conn.query_row(
            "SELECT id, meeting_id, event, webhook_url, state, attempts, last_error, last_status_code,
                    created_at, last_attempt_at, next_attempt_at
             FROM webhook_deliveries WHERE id = ?1",
            params![id],
            row_to_webhook_delivery,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_webhook_deliveries(&self, limit: Option<usize>) -> Result<Vec<WebhookDeliveryDTO>> {
        let conn = self.conn.lock().expect("db mutex poisoned");
        let sql = match limit {
            Some(n) => format!(
                "SELECT id, meeting_id, event, webhook_url, state, attempts, last_error, last_status_code,
                        created_at, last_attempt_at, next_attempt_at
                 FROM webhook_deliveries ORDER BY created_at DESC LIMIT {n}"
            ),
            None => "SELECT id, meeting_id, event, webhook_url, state, attempts, last_error, last_status_code,
                            created_at, last_attempt_at, next_attempt_at
                     FROM webhook_deliveries ORDER BY created_at DESC"
                .to_string(),
        };
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt
            .query_map([], row_to_webhook_delivery)?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    // -----------------------------------------------------------------------
    // .resonantbackup export / import
    // -----------------------------------------------------------------------

    /// Builds a `.resonantbackup` JSON bundle from settings, dictionary words, and smart links.
    pub fn export_backup_bundle(&self, settings: &SettingsManager) -> Result<BackupBundle> {
        let snap = settings.stored();
        let dict_words = self.list_dictionary_words(false)?;
        let smart_links = self.list_smart_links()?;

        Ok(BackupBundle {
            version: 1,
            exported_at: Utc::now().to_rfc3339(),
            hotkey_trigger: Some(snap.hotkey_trigger.clone()),
            hotkey_mode: Some(snap.hotkey_mode.clone()),
            transcription_language: Some(snap.transcription_language.clone()),
            primed_languages: Some(snap.primed_languages.clone()),
            mcp_server_enabled: Some(snap.mcp_server_enabled),
            settings: Some(snap),
            dictionary_entries: dict_words
                .into_iter()
                .map(|w| DictionaryBackupItem {
                    spoken: w.spoken,
                    written: w.written,
                })
                .collect(),
            smart_links: smart_links
                .into_iter()
                .map(|l| SmartLinkBackupItem {
                    trigger: l.trigger,
                    url: l.url,
                    label: l.label,
                    is_enabled: l.is_enabled,
                })
                .collect(),
        })
    }

    /// Exports a `.resonantbackup` JSON file atomically and records backup metadata in settings.
    pub fn export_backup_to_file(
        &self,
        settings: &SettingsManager,
        path: &Path,
    ) -> Result<BackupExportStats> {
        let bundle = self.export_backup_bundle(settings)?;
        let entry_count = bundle.dictionary_entries.len();
        let smart_link_count = bundle.smart_links.len();
        let bytes = serde_json::to_vec_pretty(&bundle).context("serialize backup bundle")?;
        atomic_write(path, &bytes)
            .with_context(|| format!("write backup file to {}", path.display()))?;

        let now_ms = Utc::now().timestamp_millis() as f64;
        let _ = settings.update(|s| {
            s.cloud_backup_timestamp = Some(now_ms);
            s.cloud_backup_byte_size = Some(bytes.len() as u64);
        });

        Ok(BackupExportStats {
            entry_count,
            smart_link_count,
            byte_size: bytes.len(),
        })
    }

    /// Restores a `.resonantbackup` bundle into `settings` and this `DataStore` (deduplicating entries).
    pub fn import_backup_bundle(
        &self,
        settings: &SettingsManager,
        bundle: &BackupBundle,
    ) -> Result<BackupImportStats> {
        if let Some(ref full_snap) = bundle.settings {
            let mut restored = full_snap.clone();
            restored.normalize();
            settings.update(|s| {
                *s = restored;
            })?;
        } else {
            let mut patch_map = serde_json::Map::new();
            if let Some(ref trigger) = bundle.hotkey_trigger {
                if !trigger.trim().is_empty() {
                    patch_map.insert("hotkeyTrigger".to_string(), Value::String(trigger.clone()));
                }
            }
            if let Some(ref mode) = bundle.hotkey_mode {
                if !mode.trim().is_empty() {
                    patch_map.insert("hotkeyMode".to_string(), Value::String(mode.clone()));
                }
            }
            if let Some(ref lang) = bundle.transcription_language {
                if !lang.trim().is_empty() {
                    patch_map.insert(
                        "transcriptionLanguage".to_string(),
                        Value::String(lang.clone()),
                    );
                }
            }
            if let Some(ref primed) = bundle.primed_languages {
                patch_map.insert(
                    "primedLanguages".to_string(),
                    Value::Array(primed.iter().cloned().map(Value::String).collect()),
                );
            }
            if !patch_map.is_empty() {
                settings.apply_settings_patch(&Value::Object(patch_map))?;
            }
            if let Some(mcp_enabled) = bundle.mcp_server_enabled {
                settings.update(|s| {
                    s.mcp_server_enabled = mcp_enabled;
                })?;
            }
        }

        let existing_words: HashSet<String> = self
            .list_dictionary_words(true)?
            .into_iter()
            .map(|w| format!("{}->{}", w.spoken.to_lowercase(), w.written.to_lowercase()))
            .collect();

        let mut dictionary_imported = 0;
        let mut dictionary_skipped = 0;
        let now = Utc::now().to_rfc3339();
        for item in &bundle.dictionary_entries {
            let spoken = item.spoken.trim();
            let written = item.written.trim();
            if spoken.is_empty() || written.is_empty() {
                dictionary_skipped += 1;
                continue;
            }
            let key = format!("{}->{}", spoken.to_lowercase(), written.to_lowercase());
            if existing_words.contains(&key) {
                dictionary_skipped += 1;
                continue;
            }
            self.insert_dictionary_word(&DictionaryWordRecord {
                id: Uuid::new_v4().to_string(),
                spoken: spoken.to_string(),
                written: written.to_string(),
                auto_learned: false,
                suppressed: false,
                created_at: now.clone(),
            })?;
            dictionary_imported += 1;
        }

        let existing_links: HashSet<String> = self
            .list_smart_links()?
            .into_iter()
            .map(|l| format!("{}->{}", l.trigger.to_lowercase(), l.url.to_lowercase()))
            .collect();

        let mut smart_links_imported = 0;
        let mut smart_links_skipped = 0;
        for item in &bundle.smart_links {
            let trigger = item.trigger.trim();
            let url = item.url.trim();
            if trigger.is_empty() || url.is_empty() {
                smart_links_skipped += 1;
                continue;
            }
            let key = format!("{}->{}", trigger.to_lowercase(), url.to_lowercase());
            if existing_links.contains(&key) {
                smart_links_skipped += 1;
                continue;
            }
            let label = if item.label.trim().is_empty() {
                trigger.to_string()
            } else {
                item.label.trim().to_string()
            };
            self.insert_smart_link(&SmartLinkDTO {
                id: Uuid::new_v4().to_string(),
                trigger: trigger.to_string(),
                url: url.to_string(),
                label,
                is_enabled: item.is_enabled,
            })?;
            smart_links_imported += 1;
        }

        Ok(BackupImportStats {
            dictionary_imported,
            dictionary_skipped,
            smart_links_imported,
            smart_links_skipped,
        })
    }

    /// Reads and restores a `.resonantbackup` file (enforcing 2 MB limit).
    pub fn import_backup_from_file(
        &self,
        settings: &SettingsManager,
        path: &Path,
    ) -> Result<BackupImportStats> {
        let bytes = fs::read(path)
            .with_context(|| format!("read backup file at {}", path.display()))?;
        if bytes.len() > MAX_BACKUP_BYTES {
            return Err(anyhow!("Backup file is too large (maximum 2 MB)."));
        }
        let bundle: BackupBundle = serde_json::from_slice(&bytes)
            .map_err(|_| anyhow!("That file is not a valid Resonant backup."))?;
        self.import_backup_bundle(settings, &bundle)
    }

    // -----------------------------------------------------------------------
    // Retention & Clear Workspace
    // -----------------------------------------------------------------------

    /// Deletes records older than `days` days (matching `DataStore.purgeOldEntries`).
    /// Values `<= 0` or `>= 36500` are treated as "keep forever" (no-op).
    pub fn prune_by_retention(&self, days: i64) -> Result<PruneReport> {
        self.prune_by_retention_at(days, Utc::now())
    }

    /// Deterministic variant of [`Self::prune_by_retention`] relative to `now`.
    pub fn prune_by_retention_at(&self, days: i64, now: DateTime<Utc>) -> Result<PruneReport> {
        if days <= 0 || days >= 36500 {
            return Ok(PruneReport::default());
        }
        let cutoff = (now - ChronoDuration::days(days)).to_rfc3339();
        let conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.unchecked_transaction()?;

        let dictations_deleted = tx.execute(
            "DELETE FROM dictations WHERE created_at < ?1",
            params![cutoff],
        )?;
        let memos_deleted = tx.execute(
            "DELETE FROM memos WHERE created_at < ?1",
            params![cutoff],
        )?;
        let meetings_deleted = tx.execute(
            "DELETE FROM meetings WHERE started_at < ?1 AND active_jsonl_path IS NULL",
            params![cutoff],
        )?;
        let ambient_snapshots_deleted = tx.execute(
            "DELETE FROM ambient_snapshots WHERE captured_at < ?1",
            params![cutoff],
        )?;
        let correction_events_deleted = tx.execute(
            "DELETE FROM correction_events WHERE created_at < ?1",
            params![cutoff],
        )?;
        let webhook_deliveries_deleted = tx.execute(
            "DELETE FROM webhook_deliveries WHERE created_at < ?1",
            params![cutoff],
        )?;

        tx.commit()?;

        Ok(PruneReport {
            dictations_deleted,
            memos_deleted,
            meetings_deleted,
            ambient_snapshots_deleted,
            correction_events_deleted,
            webhook_deliveries_deleted,
        })
    }

    /// Deletes all user rows from every table in a single transaction.
    pub fn clear_all(&self) -> Result<()> {
        let mut conn = self.conn.lock().expect("db mutex poisoned");
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for sql in [
            "DELETE FROM dictations",
            "DELETE FROM memos",
            "DELETE FROM meetings",
            "DELETE FROM dictionary_words",
            "DELETE FROM smart_links",
            "DELETE FROM folders",
            "DELETE FROM removed_built_in_folders",
            "DELETE FROM filing_rules",
            "DELETE FROM meeting_autofile_meta",
            "DELETE FROM hidden_people",
            "DELETE FROM hidden_companies",
            "DELETE FROM sidebar_order",
            "DELETE FROM person_profiles",
            "DELETE FROM dismissed_person_merges",
            "DELETE FROM company_profiles",
            "DELETE FROM dismissed_filing_suggestions",
            "DELETE FROM dismissed_rule_offers",
            "DELETE FROM dismissed_person_links",
            "DELETE FROM personalization_entities",
            "DELETE FROM personalization_format_prefs",
            "DELETE FROM personalization_styles",
            "DELETE FROM correction_events",
            "DELETE FROM ambient_snapshots",
            "DELETE FROM voiceprints",
            "DELETE FROM webhook_deliveries",
        ] {
            tx.execute(sql, [])?;
        }
        tx.commit()?;
        self.company_graph_revision.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Corrupt DB quarantine & SQLite helpers
// ---------------------------------------------------------------------------

fn run_quick_check(conn: &Connection) -> Result<bool> {
    let mut stmt = conn.prepare("PRAGMA quick_check;")?;
    let rows = stmt
        .query_map([], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows.len() == 1 && rows[0].eq_ignore_ascii_case("ok"))
}

/// Quarantines a corrupt SQLite database file and any `-wal` / `-shm` sidecars to
/// `<dir>\Resonant-corrupt-<unix_ts>.db` (plus matching sidecars).
pub fn quarantine_corrupt_db(db_path: &Path) -> Option<PathBuf> {
    let parent = db_path.parent()?;
    let ts = Utc::now().timestamp();
    let backup_base = parent.join(format!("Resonant-corrupt-{ts}.db"));

    let mut moved_any = false;
    for suffix in ["", "-wal", "-shm"] {
        let src = PathBuf::from(format!("{}{}", db_path.display(), suffix));
        if !src.exists() {
            continue;
        }
        let dst = PathBuf::from(format!("{}{}", backup_base.display(), suffix));
        if fs::rename(&src, &dst).is_ok() {
            moved_any = true;
        }
    }
    if moved_any { Some(backup_base) } else { None }
}

fn row_to_dictation(row: &rusqlite::Row<'_>) -> rusqlite::Result<DictationRecord> {
    let tags_raw: String = row.get(12)?;
    let tags = serde_json::from_str(&tags_raw).unwrap_or_default();
    Ok(DictationRecord {
        id: row.get(0)?,
        title: row.get(1)?,
        text: row.get(2)?,
        raw_text: row.get(3)?,
        created_at: row.get(4)?,
        app_name: row.get(5)?,
        bundle_id: row.get(6)?,
        url: row.get(7)?,
        duration_seconds: row.get(8)?,
        word_count: row.get(9)?,
        folder_path: row.get(10)?,
        audio_path: row.get(11)?,
        tags,
        context_json: row.get(13)?,
        mode: row.get(14)?,
        external_id: row.get(15)?,
    })
}

fn row_to_memo(row: &rusqlite::Row<'_>) -> rusqlite::Result<MemoRecord> {
    let tags_raw: String = row.get(7)?;
    let tags = serde_json::from_str(&tags_raw).unwrap_or_default();
    Ok(MemoRecord {
        id: row.get(0)?,
        title: row.get(1)?,
        text: row.get(2)?,
        created_at: row.get(3)?,
        duration_seconds: row.get(4)?,
        word_count: row.get(5)?,
        audio_path: row.get(6)?,
        tags,
    })
}

fn row_to_meeting(row: &rusqlite::Row<'_>) -> rusqlite::Result<MeetingRecord> {
    let action_items_raw: String = row.get(19)?;
    let bookmarks_raw: String = row.get(20)?;
    let people_raw: String = row.get(21)?;
    let aliases_raw: String = row.get(24)?;
    let tags_raw: String = row.get(31)?;

    Ok(MeetingRecord {
        id: row.get(0)?,
        title: row.get(1)?,
        started_at: row.get(2)?,
        ended_at: row.get(3)?,
        scheduled_start: row.get(4)?,
        scheduled_end: row.get(5)?,
        duration_seconds: row.get(6)?,
        word_count: row.get(7)?,
        app_name: row.get(8)?,
        conferencing_url: row.get(9)?,
        organizer: row.get(10)?,
        calendar_name: row.get(11)?,
        location: row.get(12)?,
        calendar_account: row.get(13)?,
        is_recurring: row.get::<_, i64>(14)? != 0,
        summary: row.get(15)?,
        enhanced_notes: row.get(16)?,
        user_notes: row.get(17)?,
        post_meeting_notes: row.get(18)?,
        action_items: serde_json::from_str(&action_items_raw).unwrap_or_default(),
        bookmarks: serde_json::from_str(&bookmarks_raw).unwrap_or_default(),
        people: serde_json::from_str(&people_raw).unwrap_or_default(),
        transcript_md: row.get(22)?,
        refined_transcript_md: row.get(23)?,
        speaker_aliases: serde_json::from_str(&aliases_raw).unwrap_or_default(),
        has_audio: row.get::<_, i64>(25)? != 0,
        audio_path: row.get(26)?,
        folder_id: row.get(27)?,
        pinned: row.get::<_, i64>(28)? != 0,
        template_id: row.get(29)?,
        active_jsonl_path: row.get(30)?,
        tags: serde_json::from_str(&tags_raw).unwrap_or_default(),
        enhanced_notes_engine: row.get(32)?,
        screen_scenes: {
            let raw: Option<String> = row.get(33).unwrap_or(None);
            raw.and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default()
        },
        calendar_event_id: row.get(34)?,
    })
}

fn row_to_webhook_delivery(row: &rusqlite::Row<'_>) -> rusqlite::Result<WebhookDeliveryDTO> {
    Ok(WebhookDeliveryDTO {
        id: row.get(0)?,
        meeting_id: row.get(1)?,
        event: row.get(2)?,
        webhook_url: row.get(3)?,
        state: row.get(4)?,
        attempts: row.get(5)?,
        last_error: row.get(6)?,
        last_status_code: row.get(7)?,
        created_at: row.get(8)?,
        last_attempt_at: row.get(9)?,
        next_attempt_at: row.get(10)?,
    })
}

#[derive(Debug, Clone)]
pub enum MeetingUpdateOutcome {
    Updated(MeetingRecord),
    Conflict(MeetingRecord),
}

pub(crate) fn insert_meeting_conn(conn: &Connection, m: &MeetingRecord) -> Result<()> {
    let action_items_json = serde_json::to_string(&m.action_items)?;
    let bookmarks_json = serde_json::to_string(&m.bookmarks)?;
    let people_json = serde_json::to_string(&m.people)?;
    let speaker_aliases_json = serde_json::to_string(&m.speaker_aliases)?;
    let tags_json = serde_json::to_string(&m.tags)?;
    let screen_scenes_json = serde_json::to_string(&m.screen_scenes)?;
    conn.execute(
        "INSERT OR REPLACE INTO meetings (
                id, title, started_at, ended_at, scheduled_start, scheduled_end,
                duration_seconds, word_count, app_name, conferencing_url, organizer,
                calendar_name, location, calendar_account, is_recurring, summary,
                enhanced_notes, user_notes, post_meeting_notes, action_items_json,
                bookmarks_json, people_json, transcript_md, refined_transcript_md,
                speaker_aliases_json, has_audio, audio_path, folder_id, pinned,
                template_id, active_jsonl_path, tags_json, enhanced_notes_engine,
                screen_scenes_json,
                calendar_event_id
             ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16,
                ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, ?33, ?34, ?35
             )",
        params![
            m.id,
            m.title,
            m.started_at,
            m.ended_at,
            m.scheduled_start,
            m.scheduled_end,
            m.duration_seconds,
            m.word_count,
            m.app_name,
            m.conferencing_url,
            m.organizer,
            m.calendar_name,
            m.location,
            m.calendar_account,
            m.is_recurring as i64,
            m.summary,
            m.enhanced_notes,
            m.user_notes,
            m.post_meeting_notes,
            action_items_json,
            bookmarks_json,
            people_json,
            m.transcript_md,
            m.refined_transcript_md,
            speaker_aliases_json,
            m.has_audio as i64,
            m.audio_path,
            m.folder_id,
            m.pinned as i64,
            m.template_id,
            m.active_jsonl_path,
            tags_json,
            m.enhanced_notes_engine,
            screen_scenes_json,
            m.calendar_event_id,
        ],
    )?;
    Ok(())
}

pub(crate) fn get_meeting_conn(conn: &Connection, id: &str) -> Result<Option<MeetingRecord>> {
    conn.query_row(
        "SELECT id, title, started_at, ended_at, scheduled_start, scheduled_end,
                duration_seconds, word_count, app_name, conferencing_url, organizer,
                calendar_name, location, calendar_account, is_recurring, summary,
                enhanced_notes, user_notes, post_meeting_notes, action_items_json,
                bookmarks_json, people_json, transcript_md, refined_transcript_md,
                speaker_aliases_json, has_audio, audio_path, folder_id, pinned,
                template_id, active_jsonl_path, tags_json, enhanced_notes_engine, screen_scenes_json,
                calendar_event_id
         FROM meetings WHERE id = ?1",
        params![id],
        row_to_meeting,
    )
    .optional()
    .map_err(Into::into)
}

pub(crate) fn list_meetings_conn(
    conn: &Connection,
    completed_only: bool,
    limit: Option<usize>,
) -> Result<Vec<MeetingRecord>> {
    let where_clause = if completed_only {
        "WHERE active_jsonl_path IS NULL "
    } else {
        ""
    };
    let sql = match limit {
        Some(n) => format!(
            "SELECT id, title, started_at, ended_at, scheduled_start, scheduled_end,
                    duration_seconds, word_count, app_name, conferencing_url, organizer,
                    calendar_name, location, calendar_account, is_recurring, summary,
                    enhanced_notes, user_notes, post_meeting_notes, action_items_json,
                    bookmarks_json, people_json, transcript_md, refined_transcript_md,
                    speaker_aliases_json, has_audio, audio_path, folder_id, pinned,
                    template_id, active_jsonl_path, tags_json, enhanced_notes_engine, screen_scenes_json,
                    calendar_event_id
             FROM meetings {where_clause}ORDER BY started_at DESC LIMIT {n}"
        ),
        None => format!(
            "SELECT id, title, started_at, ended_at, scheduled_start, scheduled_end,
                    duration_seconds, word_count, app_name, conferencing_url, organizer,
                    calendar_name, location, calendar_account, is_recurring, summary,
                    enhanced_notes, user_notes, post_meeting_notes, action_items_json,
                    bookmarks_json, people_json, transcript_md, refined_transcript_md,
                    speaker_aliases_json, has_audio, audio_path, folder_id, pinned,
                    template_id, active_jsonl_path, tags_json, enhanced_notes_engine, screen_scenes_json,
                    calendar_event_id
             FROM meetings {where_clause}ORDER BY started_at DESC"
        ),
    };
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt
        .query_map([], row_to_meeting)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn upsert_folder_conn(conn: &Connection, folder: &FolderRecord) -> Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO folders (id, name, emoji, built_in, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5)",
        params![
            folder.id,
            folder.name,
            folder.emoji,
            folder.built_in as i64,
            folder.created_at
        ],
    )?;
    Ok(())
}

pub(crate) fn list_folders_conn(conn: &Connection) -> Result<Vec<FolderRecord>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, emoji, built_in, created_at FROM folders ORDER BY created_at ASC, name ASC",
    )?;
    let rows = stmt
        .query_map([], |row| {
            Ok(FolderRecord {
                id: row.get(0)?,
                name: row.get(1)?,
                emoji: row.get(2)?,
                built_in: row.get::<_, i64>(3)? != 0,
                created_at: row.get(4)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn list_removed_built_in_folders_conn(conn: &Connection) -> Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT id FROM removed_built_in_folders")?;
    let ids = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(ids)
}

pub(crate) fn list_filing_rules_conn(conn: &Connection) -> Result<Vec<FilingRuleRecord>> {
    let mut stmt =
        conn.prepare("SELECT id, folder_id, kind, value FROM filing_rules ORDER BY rowid ASC")?;
    let rows = stmt
        .query_map([], |r| {
            Ok(FilingRuleRecord {
                id: r.get(0)?,
                folder_id: r.get(1)?,
                kind: r.get(2)?,
                value: r.get(3)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn replace_filing_rules_conn(
    conn: &Connection,
    rules: &[FilingRuleRecord],
) -> Result<()> {
    conn.execute("DELETE FROM filing_rules", [])?;
    let now = Utc::now().to_rfc3339();
    for r in rules {
        conn.execute(
            "INSERT INTO filing_rules (id, folder_id, kind, value, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![r.id, r.folder_id, r.kind, r.value, now],
        )?;
    }
    Ok(())
}

pub(crate) fn list_meeting_autofile_meta_conn(
    conn: &Connection,
) -> Result<HashMap<String, MeetingAutoFileMeta>> {
    let mut stmt = conn.prepare("SELECT meeting_id, handled, filed_reason FROM meeting_autofile_meta")?;
    let rows = stmt
        .query_map([], |r| {
            let handled_int: i64 = r.get(1)?;
            Ok(MeetingAutoFileMeta {
                meeting_id: r.get(0)?,
                handled: handled_int != 0,
                filed_reason: r.get(2)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows.into_iter().map(|m| (m.meeting_id.clone(), m)).collect())
}

pub(crate) fn batch_set_meeting_folders_conn(
    conn: &Connection,
    assignments: &[(String, Option<String>)],
    meta_updates: &[MeetingAutoFileMeta],
    rules: Option<&[FilingRuleRecord]>,
) -> Result<()> {
    let now = Utc::now().to_rfc3339();
    for (meeting_id, folder_id) in assignments {
        let changed = conn.execute(
            "UPDATE meetings SET folder_id = ?2 WHERE id = ?1 AND active_jsonl_path IS NULL",
            params![meeting_id, folder_id],
        )?;
        if changed == 0 {
            return Err(anyhow!(
                "meeting not found or active during batch assign: {meeting_id}"
            ));
        }
    }
    for meta in meta_updates {
        if !meta.handled && meta.filed_reason.is_none() {
            conn.execute(
                "DELETE FROM meeting_autofile_meta WHERE meeting_id = ?1",
                params![meta.meeting_id],
            )?;
        } else {
            conn.execute(
                "INSERT INTO meeting_autofile_meta (meeting_id, handled, filed_reason, updated_at)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(meeting_id) DO UPDATE SET
                     handled = excluded.handled,
                     filed_reason = excluded.filed_reason,
                     updated_at = excluded.updated_at",
                params![
                    meta.meeting_id,
                    if meta.handled { 1_i64 } else { 0_i64 },
                    meta.filed_reason,
                    now,
                ],
            )?;
        }
    }
    if let Some(next_rules) = rules {
        replace_filing_rules_conn(conn, next_rules)?;
    }
    Ok(())
}

pub(crate) fn list_hidden_people_conn(conn: &Connection) -> Result<Vec<String>> {
    let mut stmt = conn.prepare("SELECT person_key FROM hidden_people ORDER BY hidden_at ASC")?;
    let rows = stmt
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn replace_hidden_people_conn(conn: &Connection, keys: &[String]) -> Result<()> {
    conn.execute("DELETE FROM hidden_people", [])?;
    let now = Utc::now().to_rfc3339();
    for key in keys {
        conn.execute(
            "INSERT OR IGNORE INTO hidden_people (person_key, hidden_at) VALUES (?1, ?2)",
            params![key, now],
        )?;
    }
    Ok(())
}

pub(crate) fn list_hidden_companies_conn(conn: &Connection) -> Result<Vec<String>> {
    let mut stmt = conn.prepare("SELECT domain FROM hidden_companies ORDER BY hidden_at ASC")?;
    let rows = stmt
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn replace_hidden_companies_conn(conn: &Connection, domains: &[String]) -> Result<()> {
    conn.execute("DELETE FROM hidden_companies", [])?;
    let now = Utc::now().to_rfc3339();
    for domain in domains {
        conn.execute(
            "INSERT OR IGNORE INTO hidden_companies (domain, hidden_at) VALUES (?1, ?2)",
            params![domain, now],
        )?;
    }
    Ok(())
}

pub(crate) fn list_sidebar_order_rows_conn(conn: &Connection) -> Result<Vec<SidebarOrderRow>> {
    let mut stmt = conn.prepare(
        "SELECT section, sort_mode, custom_order_json FROM sidebar_order ORDER BY section ASC",
    )?;
    let rows = stmt
        .query_map([], |r| {
            let raw_order: String = r.get(2)?;
            let custom_order = serde_json::from_str(&raw_order).unwrap_or_default();
            Ok(SidebarOrderRow {
                section: r.get(0)?,
                sort_mode: r.get(1)?,
                custom_order,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn upsert_sidebar_order_row_conn(conn: &Connection, row: &SidebarOrderRow) -> Result<()> {
    let order_json = serde_json::to_string(&row.custom_order)?;
    let now = Utc::now().to_rfc3339();
    conn.execute(
        "INSERT OR REPLACE INTO sidebar_order (section, sort_mode, custom_order_json, updated_at)
         VALUES (?1, ?2, ?3, ?4)",
        params![row.section, row.sort_mode, order_json, now],
    )?;
    Ok(())
}

pub(crate) fn list_person_profiles_conn(conn: &Connection) -> Result<Vec<PersonProfileRecord>> {
    let mut stmt = conn.prepare(
        "SELECT canonical_key, preferred_name, emails_json, alias_keys_json, updated_at
         FROM person_profiles ORDER BY canonical_key ASC",
    )?;
    let rows = stmt
        .query_map([], |r| {
            let emails_raw: String = r.get(2)?;
            let aliases_raw: String = r.get(3)?;
            Ok(PersonProfileRecord {
                canonical_key: r.get(0)?,
                preferred_name: r.get(1)?,
                emails: serde_json::from_str(&emails_raw).unwrap_or_default(),
                alias_keys: serde_json::from_str(&aliases_raw).unwrap_or_default(),
                updated_at: r.get(4)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn upsert_person_profile_conn(
    conn: &Connection,
    rec: &PersonProfileRecord,
) -> Result<()> {
    let emails_json = serde_json::to_string(&rec.emails)?;
    let aliases_json = serde_json::to_string(&rec.alias_keys)?;
    conn.execute(
        "INSERT OR REPLACE INTO person_profiles (
            canonical_key, preferred_name, emails_json, alias_keys_json, updated_at
         ) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![
            rec.canonical_key,
            rec.preferred_name,
            emails_json,
            aliases_json,
            rec.updated_at,
        ],
    )?;
    Ok(())
}

pub(crate) fn delete_person_profile_conn(conn: &Connection, canonical_key: &str) -> Result<usize> {
    let changed = conn.execute(
        "DELETE FROM person_profiles WHERE canonical_key = ?1",
        params![canonical_key],
    )?;
    Ok(changed)
}

pub(crate) fn list_dismissed_person_merges_conn(conn: &Connection) -> Result<Vec<String>> {
    let mut stmt =
        conn.prepare("SELECT pair_key FROM dismissed_person_merges ORDER BY created_at ASC")?;
    let rows = stmt
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn add_dismissed_person_merge_conn(conn: &Connection, pair_key: &str) -> Result<bool> {
    let now = Utc::now().to_rfc3339();
    let changed = conn.execute(
        "INSERT OR IGNORE INTO dismissed_person_merges (pair_key, created_at) VALUES (?1, ?2)",
        params![pair_key, now],
    )?;
    Ok(changed > 0)
}

pub(crate) fn remove_dismissed_person_merge_conn(
    conn: &Connection,
    pair_key: &str,
) -> Result<bool> {
    let changed = conn.execute(
        "DELETE FROM dismissed_person_merges WHERE pair_key = ?1",
        params![pair_key],
    )?;
    Ok(changed > 0)
}

pub(crate) fn list_company_profiles_conn(conn: &Connection) -> Result<Vec<CompanyProfileRecord>> {
    let mut stmt = conn.prepare(
        "SELECT canonical_id, preferred_name, primary_domain, domains_json, alias_ids_json, updated_at
         FROM company_profiles ORDER BY canonical_id ASC",
    )?;
    let rows = stmt
        .query_map([], |r| {
            let domains_raw: String = r.get(3)?;
            let aliases_raw: String = r.get(4)?;
            Ok(CompanyProfileRecord {
                canonical_id: r.get(0)?,
                preferred_name: r.get(1)?,
                primary_domain: r.get(2)?,
                domains: serde_json::from_str(&domains_raw).unwrap_or_default(),
                alias_ids: serde_json::from_str(&aliases_raw).unwrap_or_default(),
                updated_at: r.get(5)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn upsert_company_profile_conn(
    conn: &Connection,
    rec: &CompanyProfileRecord,
) -> Result<()> {
    let domains_json = serde_json::to_string(&rec.domains)?;
    let aliases_json = serde_json::to_string(&rec.alias_ids)?;
    conn.execute(
        "INSERT OR REPLACE INTO company_profiles (
            canonical_id, preferred_name, primary_domain, domains_json, alias_ids_json, updated_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            rec.canonical_id,
            rec.preferred_name,
            rec.primary_domain,
            domains_json,
            aliases_json,
            rec.updated_at,
        ],
    )?;
    Ok(())
}

pub(crate) fn delete_company_profile_conn(conn: &Connection, canonical_id: &str) -> Result<usize> {
    let changed = conn.execute(
        "DELETE FROM company_profiles WHERE canonical_id = ?1",
        params![canonical_id],
    )?;
    Ok(changed)
}

pub(crate) fn list_dismissed_filing_suggestions_conn(conn: &Connection) -> Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT meeting_id FROM dismissed_filing_suggestions")?;
    let rows = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(rows)
}

pub(crate) fn add_dismissed_filing_suggestion_conn(
    conn: &Connection,
    meeting_id: &str,
) -> Result<()> {
    let trimmed = meeting_id.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let now = Utc::now().to_rfc3339();
    conn.execute(
        "INSERT OR IGNORE INTO dismissed_filing_suggestions (meeting_id, created_at) VALUES (?1, ?2)",
        params![trimmed, now],
    )?;
    Ok(())
}

pub(crate) fn list_dismissed_rule_offers_conn(conn: &Connection) -> Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT company_key FROM dismissed_rule_offers")?;
    let rows = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(rows)
}

pub(crate) fn add_dismissed_rule_offer_conn(conn: &Connection, company_key: &str) -> Result<()> {
    let trimmed = company_key.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return Ok(());
    }
    let now = Utc::now().to_rfc3339();
    conn.execute(
        "INSERT OR IGNORE INTO dismissed_rule_offers (company_key, created_at) VALUES (?1, ?2)",
        params![trimmed, now],
    )?;
    Ok(())
}

pub(crate) fn remove_dismissed_rule_offer_conn(
    conn: &Connection,
    company_key: &str,
) -> Result<()> {
    conn.execute(
        "DELETE FROM dismissed_rule_offers WHERE company_key = ?1",
        params![company_key.trim().to_ascii_lowercase()],
    )?;
    Ok(())
}

pub(crate) fn list_dismissed_person_links_conn(
    conn: &Connection,
) -> Result<HashSet<(String, String)>> {
    let mut stmt = conn.prepare("SELECT company_key, person_key FROM dismissed_person_links")?;
    let rows = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(rows)
}

pub(crate) fn add_dismissed_person_link_conn(
    conn: &Connection,
    company_key: &str,
    person_key: &str,
) -> Result<bool> {
    let ck = company_key.trim().to_ascii_lowercase();
    let pk = person_key.trim().to_ascii_lowercase();
    if ck.is_empty() || pk.is_empty() {
        return Ok(false);
    }
    let now = Utc::now().to_rfc3339();
    let changed = conn.execute(
        "INSERT OR IGNORE INTO dismissed_person_links (company_key, person_key, created_at) VALUES (?1, ?2, ?3)",
        params![ck, pk, now],
    )?;
    Ok(changed > 0)
}

pub(crate) fn remove_dismissed_person_link_conn(
    conn: &Connection,
    company_key: &str,
    person_key: &str,
) -> Result<()> {
    conn.execute(
        "DELETE FROM dismissed_person_links WHERE company_key = ?1 AND person_key = ?2",
        params![
            company_key.trim().to_ascii_lowercase(),
            person_key.trim().to_ascii_lowercase()
        ],
    )?;
    Ok(())
}

pub(crate) fn list_voiceprints_conn(conn: &Connection) -> Result<Vec<VoiceprintRecord>> {
    let mut stmt = conn.prepare(
        "SELECT id, name, email, embedding_json, sample_count, updated_at
         FROM voiceprints ORDER BY id ASC",
    )?;
    let rows = stmt
        .query_map([], |r| {
            let raw_emb: String = r.get(3)?;
            let embedding = serde_json::from_str(&raw_emb).unwrap_or_default();
            Ok(VoiceprintRecord {
                id: r.get(0)?,
                name: r.get(1)?,
                email: r.get(2)?,
                embedding,
                sample_count: r.get(4)?,
                updated_at: r.get(5)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn upsert_voiceprint_conn(conn: &Connection, vp: &VoiceprintRecord) -> Result<()> {
    let embedding_json = serde_json::to_string(&vp.embedding)?;
    conn.execute(
        "INSERT OR REPLACE INTO voiceprints (
            id, name, email, embedding_json, sample_count, updated_at
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            vp.id,
            vp.name,
            vp.email,
            embedding_json,
            vp.sample_count,
            vp.updated_at,
        ],
    )?;
    Ok(())
}

pub(crate) fn delete_voiceprint_conn(conn: &Connection, id: &str) -> Result<bool> {
    let changed = conn.execute("DELETE FROM voiceprints WHERE id = ?1", params![id])?;
    Ok(changed > 0)
}

pub(crate) fn list_table_item_tags_conn(
    conn: &Connection,
    table: &str,
) -> Result<Vec<(String, Vec<String>)>> {
    let sql = match table {
        "dictations" => "SELECT id, tags_json FROM dictations",
        "memos" => "SELECT id, tags_json FROM memos",
        "meetings" => "SELECT id, tags_json FROM meetings",
        _ => anyhow::bail!("Unsupported tags table: {table}"),
    };
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt
        .query_map([], |r| {
            let raw: String = r.get(1)?;
            let tags: Vec<String> = serde_json::from_str(&raw).unwrap_or_default();
            Ok((r.get::<_, String>(0)?, tags))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn update_table_item_tags_conn(
    conn: &Connection,
    table: &str,
    id: &str,
    tags: &[String],
) -> Result<()> {
    let sql = match table {
        "dictations" => "UPDATE dictations SET tags_json = ?2 WHERE id = ?1",
        "memos" => "UPDATE memos SET tags_json = ?2 WHERE id = ?1",
        "meetings" => "UPDATE meetings SET tags_json = ?2 WHERE id = ?1",
        _ => anyhow::bail!("Unsupported tags table: {table}"),
    };
    let tags_json = serde_json::to_string(tags)?;
    conn.execute(sql, params![id, tags_json])?;
    Ok(())
}

pub(crate) fn delete_folder_full_conn(conn: &Connection, folder_id: &str) -> Result<usize> {
    let now = Utc::now().to_rfc3339();
    conn.execute(
        "UPDATE meeting_autofile_meta
            SET filed_reason = NULL, updated_at = ?2
          WHERE meeting_id IN (SELECT id FROM meetings WHERE folder_id = ?1)",
        params![folder_id, now],
    )?;
    conn.execute(
        "UPDATE meetings SET folder_id = NULL WHERE folder_id = ?1",
        params![folder_id],
    )?;
    let deleted_rules = conn.execute(
        "DELETE FROM filing_rules WHERE folder_id = ?1",
        params![folder_id],
    )?;
    let is_built_in: Option<i64> = conn
        .query_row(
            "SELECT built_in FROM folders WHERE id = ?1",
            params![folder_id],
            |r| r.get(0),
        )
        .optional()?;
    if is_built_in == Some(1) {
        conn.execute(
            "INSERT OR IGNORE INTO removed_built_in_folders (id) VALUES (?1)",
            params![folder_id],
        )?;
    }
    let deleted_folders = conn.execute("DELETE FROM folders WHERE id = ?1", params![folder_id])?;
    if deleted_folders == 0 {
        return Err(anyhow!("folder not found during delete: {folder_id}"));
    }
    let existing_order: Option<(String, String)> = conn
        .query_row(
            "SELECT sort_mode, custom_order_json FROM sidebar_order WHERE section = 'folders'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((sort_mode, raw_order)) = existing_order {
        let before: Vec<String> = serde_json::from_str(&raw_order).unwrap_or_default();
        let after: Vec<String> = before
            .iter()
            .filter(|k| k.as_str() != folder_id)
            .cloned()
            .collect();
        if after.len() != before.len() {
            let order_json = serde_json::to_string(&after)?;
            conn.execute(
                "INSERT OR REPLACE INTO sidebar_order (section, sort_mode, custom_order_json, updated_at)
                 VALUES ('folders', ?1, ?2, ?3)",
                params![sort_mode, order_json, now],
            )?;
        }
    }
    Ok(deleted_rules)
}

const SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS dictations (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL DEFAULT '',
    text TEXT NOT NULL,
    raw_text TEXT,
    created_at TEXT NOT NULL,
    app_name TEXT,
    bundle_id TEXT,
    url TEXT,
    duration_seconds REAL NOT NULL DEFAULT 0.0,
    word_count INTEGER NOT NULL DEFAULT 0,
    folder_path TEXT,
    audio_path TEXT,
    tags_json TEXT NOT NULL DEFAULT '[]',
    context_json TEXT,
    mode TEXT NOT NULL DEFAULT 'dictation',
    external_id TEXT
);
CREATE INDEX IF NOT EXISTS idx_dictations_created_at ON dictations(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_dictations_external_id ON dictations(external_id);

CREATE TABLE IF NOT EXISTS memos (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL DEFAULT '',
    text TEXT NOT NULL,
    created_at TEXT NOT NULL,
    duration_seconds REAL NOT NULL DEFAULT 0.0,
    word_count INTEGER NOT NULL DEFAULT 0,
    audio_path TEXT,
    tags_json TEXT NOT NULL DEFAULT '[]'
);
CREATE INDEX IF NOT EXISTS idx_memos_created_at ON memos(created_at DESC);

CREATE TABLE IF NOT EXISTS meetings (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL DEFAULT '',
    started_at TEXT NOT NULL,
    ended_at TEXT,
    scheduled_start TEXT,
    scheduled_end TEXT,
    duration_seconds REAL NOT NULL DEFAULT 0.0,
    word_count INTEGER NOT NULL DEFAULT 0,
    app_name TEXT,
    conferencing_url TEXT,
    organizer TEXT,
    calendar_name TEXT,
    location TEXT,
    calendar_account TEXT,
    is_recurring INTEGER NOT NULL DEFAULT 0,
    summary TEXT,
    enhanced_notes TEXT,
    user_notes TEXT,
    post_meeting_notes TEXT,
    action_items_json TEXT NOT NULL DEFAULT '[]',
    bookmarks_json TEXT NOT NULL DEFAULT '[]',
    people_json TEXT NOT NULL DEFAULT '[]',
    transcript_md TEXT,
    refined_transcript_md TEXT,
    speaker_aliases_json TEXT NOT NULL DEFAULT '{}',
    has_audio INTEGER NOT NULL DEFAULT 0,
    audio_path TEXT,
    folder_id TEXT,
    pinned INTEGER NOT NULL DEFAULT 0,
    template_id TEXT,
    active_jsonl_path TEXT,
    tags_json TEXT NOT NULL DEFAULT '[]',
    enhanced_notes_engine TEXT,
    screen_scenes_json TEXT NOT NULL DEFAULT '[]',
    calendar_event_id TEXT
);
CREATE INDEX IF NOT EXISTS idx_meetings_started_at ON meetings(started_at DESC);
CREATE INDEX IF NOT EXISTS idx_meetings_folder_id ON meetings(folder_id);

CREATE TABLE IF NOT EXISTS dictionary_words (
    id TEXT PRIMARY KEY,
    spoken TEXT NOT NULL,
    written TEXT NOT NULL,
    auto_learned INTEGER NOT NULL DEFAULT 0,
    suppressed INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS smart_links (
    id TEXT PRIMARY KEY,
    trigger TEXT NOT NULL,
    url TEXT NOT NULL,
    label TEXT NOT NULL DEFAULT '',
    is_enabled INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS folders (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    emoji TEXT,
    built_in INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS removed_built_in_folders (
    id TEXT PRIMARY KEY
);

CREATE TABLE IF NOT EXISTS hidden_people (
    person_key TEXT PRIMARY KEY,
    hidden_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS hidden_companies (
    domain TEXT PRIMARY KEY,
    hidden_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sidebar_order (
    section TEXT PRIMARY KEY,
    sort_mode TEXT NOT NULL,
    custom_order_json TEXT NOT NULL DEFAULT '[]',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS personalization_entities (
    id TEXT PRIMARY KEY,
    value TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    scope TEXT NOT NULL,
    confidence REAL NOT NULL DEFAULT 0.0,
    positive_count INTEGER NOT NULL DEFAULT 0,
    negative_count INTEGER NOT NULL DEFAULT 0,
    is_user_pinned INTEGER NOT NULL DEFAULT 0,
    is_suppressed INTEGER NOT NULL DEFAULT 0,
    eligibility TEXT NOT NULL DEFAULT 'eligible',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS personalization_format_prefs (
    id TEXT PRIMARY KEY,
    category TEXT NOT NULL,
    scope TEXT NOT NULL,
    preferred_value TEXT NOT NULL,
    confidence REAL NOT NULL DEFAULT 0.0,
    positive_count INTEGER NOT NULL DEFAULT 0,
    negative_count INTEGER NOT NULL DEFAULT 0,
    is_suppressed INTEGER NOT NULL DEFAULT 0,
    eligibility TEXT NOT NULL DEFAULT 'eligible',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS personalization_styles (
    id TEXT PRIMARY KEY,
    scope TEXT NOT NULL,
    evidence_count INTEGER NOT NULL DEFAULT 0,
    summary TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS correction_events (
    id TEXT PRIMARY KEY,
    spoken TEXT NOT NULL,
    corrected TEXT NOT NULL,
    app_name TEXT,
    bundle_id TEXT,
    surface_scope TEXT,
    verified_host TEXT,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_correction_events_created_at ON correction_events(created_at DESC);

CREATE TABLE IF NOT EXISTS ambient_snapshots (
    id TEXT PRIMARY KEY,
    captured_at TEXT NOT NULL,
    app_name TEXT NOT NULL,
    process_name TEXT NOT NULL,
    window_title TEXT,
    url TEXT,
    text_snippet TEXT,
    duration_seconds REAL NOT NULL DEFAULT 0.0
);
CREATE INDEX IF NOT EXISTS idx_ambient_snapshots_captured_at ON ambient_snapshots(captured_at DESC);

CREATE TABLE IF NOT EXISTS voiceprints (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    email TEXT,
    embedding_json TEXT NOT NULL,
    sample_count INTEGER NOT NULL DEFAULT 1,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS webhook_deliveries (
    id TEXT PRIMARY KEY,
    meeting_id TEXT,
    event TEXT NOT NULL,
    webhook_url TEXT NOT NULL,
    state TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    last_status_code INTEGER,
    created_at TEXT NOT NULL,
    last_attempt_at TEXT,
    next_attempt_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_webhook_deliveries_created_at ON webhook_deliveries(created_at DESC);

CREATE TABLE IF NOT EXISTS filing_rules (
    id TEXT PRIMARY KEY,
    folder_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    value TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_filing_rules_kind_value ON filing_rules(kind, value);

CREATE TABLE IF NOT EXISTS meeting_autofile_meta (
    meeting_id TEXT PRIMARY KEY,
    handled INTEGER NOT NULL DEFAULT 0,
    filed_reason TEXT,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS person_profiles (
    canonical_key TEXT PRIMARY KEY,
    preferred_name TEXT NOT NULL DEFAULT '',
    emails_json TEXT NOT NULL DEFAULT '[]',
    alias_keys_json TEXT NOT NULL DEFAULT '[]',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS dismissed_person_merges (
    pair_key TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS company_profiles (
    canonical_id TEXT PRIMARY KEY,
    preferred_name TEXT NOT NULL DEFAULT '',
    primary_domain TEXT NOT NULL DEFAULT '',
    domains_json TEXT NOT NULL DEFAULT '[]',
    alias_ids_json TEXT NOT NULL DEFAULT '[]',
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS dismissed_filing_suggestions (
    meeting_id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS dismissed_rule_offers (
    company_key TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS dismissed_person_links (
    company_key TEXT NOT NULL,
    person_key TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY (company_key, person_key)
);
"#;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::paths::AppPaths;
    use tempfile::TempDir;

    fn sample_dictation(id: &str, created_at: &str) -> DictationRecord {
        DictationRecord {
            id: id.to_string(),
            title: "Slack reply".to_string(),
            text: "Hello team, shipping today.".to_string(),
            raw_text: Some("hello team shipping today".to_string()),
            created_at: created_at.to_string(),
            app_name: Some("Slack".to_string()),
            bundle_id: Some("slack.exe".to_string()),
            url: None,
            duration_seconds: 3.5,
            word_count: 4,
            folder_path: None,
            audio_path: None,
            tags: vec!["chat".to_string()],
            context_json: None,
            mode: "dictation".to_string(),
            external_id: None,
        }
    }

    fn sample_meeting(id: &str, started_at: &str) -> MeetingRecord {
        MeetingRecord {
            id: id.to_string(),
            title: "Design Review".to_string(),
            started_at: started_at.to_string(),
            ended_at: None,
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 1800.0,
            word_count: 1200,
            app_name: Some("Zoom".to_string()),
            conferencing_url: Some("https://zoom.us/j/12345".to_string()),
            organizer: Some("Alice".to_string()),
            calendar_name: Some("Work".to_string()),
            location: Some("Zoom".to_string()),
            calendar_account: Some("Google".to_string()),
            is_recurring: true,
            summary: Some("Discussed Q4 milestones.".to_string()),
            enhanced_notes: Some("## Notes\n- Ship Windows app".to_string()),
            user_notes: Some("Check latency".to_string()),
            post_meeting_notes: None,
            action_items: vec![ActionItem {
                id: Some("ai-1".to_string()),
                text: "Benchmark DirectML".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: false,
                seconds: Some(120.0),
            }],
            bookmarks: vec![Bookmark {
                label: "Decision".to_string(),
                seconds: 340.0,
            }],
            people: vec![Person {
                name: Some("Bob".to_string()),
                email: Some("bob@acme.com".to_string()),
            }],
            transcript_md: Some("**Bob** (0:05)\nLooks good.\n".to_string()),
            refined_transcript_md: None,
            speaker_aliases: HashMap::from([("Speaker 1".to_string(), "Bob".to_string())]),
            has_audio: true,
            audio_path: Some("audio/m1.wav".to_string()),
            folder_id: Some("engineering".to_string()),
            pinned: true,
            template_id: Some("topics".to_string()),
            active_jsonl_path: None,
            tags: vec!["roadmap".to_string()],
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        }
    }

    #[test]
    fn corrupt_db_is_quarantined_and_rebuilt_cleanly() {
        let tmp = TempDir::new().unwrap();
        let db_path = tmp.path().join("db").join("resonant.db");
        fs::create_dir_all(db_path.parent().unwrap()).unwrap();
        fs::write(&db_path, b"this is definitely not a valid sqlite database file!").unwrap();

        let store = DataStore::open(&db_path).unwrap();
        let backup = store
            .quarantined_backup_path()
            .expect("corrupt DB should be quarantined");
        assert!(backup.exists());
        assert!(
            backup
                .file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("Resonant-corrupt-")
        );
        assert!(store.quick_check().unwrap());
    }

    #[test]
    fn crud_across_all_tables_retention_and_clear_all() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("resonant.db")).unwrap();

        let now = Utc::now();
        let old = (now - ChronoDuration::days(120)).to_rfc3339();
        let recent = (now - ChronoDuration::days(2)).to_rfc3339();

        store.insert_dictation(&sample_dictation("d-old", &old)).unwrap();
        store.insert_dictation(&sample_dictation("d-new", &recent)).unwrap();
        assert_eq!(store.count_dictations().unwrap(), 2);

        store
            .insert_memo(&MemoRecord {
                id: "memo-old".to_string(),
                title: "Old memo".to_string(),
                text: "Remember milk".to_string(),
                created_at: old.clone(),
                duration_seconds: 5.0,
                word_count: 2,
                audio_path: None,
                tags: vec![],
            })
            .unwrap();
        store
            .insert_memo(&MemoRecord {
                id: "memo-new".to_string(),
                title: "New memo".to_string(),
                text: "Ship Track A".to_string(),
                created_at: recent.clone(),
                duration_seconds: 4.0,
                word_count: 3,
                audio_path: None,
                tags: vec!["work".to_string()],
            })
            .unwrap();

        store.insert_meeting(&sample_meeting("m-old", &old)).unwrap();
        store.insert_meeting(&sample_meeting("m-new", &recent)).unwrap();
        assert_eq!(store.count_completed_meetings().unwrap(), 2);

        let detail = store.get_meeting("m-new").unwrap().unwrap().to_detail();
        let detail_json = serde_json::to_value(&detail).unwrap();
        assert_eq!(detail_json["conferencingURL"], "https://zoom.us/j/12345");
        assert_eq!(detail_json["appleNotesSynced"], false);

        store
            .insert_ambient_snapshot(&AmbientSnapshotRecord {
                id: "amb-1".to_string(),
                captured_at: old.clone(),
                app_name: "VS Code".to_string(),
                process_name: "code.exe".to_string(),
                window_title: Some("db.rs".to_string()),
                url: None,
                text_snippet: None,
                duration_seconds: 10.0,
            })
            .unwrap();

        store
            .upsert_voiceprint(&VoiceprintRecord {
                id: "vp-1".to_string(),
                name: "Alice".to_string(),
                email: Some("alice@acme.com".to_string()),
                embedding: vec![0.1, 0.2, 0.3],
                sample_count: 2,
                updated_at: recent.clone(),
            })
            .unwrap();
        assert_eq!(store.list_voiceprints().unwrap().len(), 1);

        store
            .upsert_webhook_delivery(&WebhookDeliveryDTO {
                id: "wh-1".to_string(),
                meeting_id: Some("meet-1".to_string()),
                event: "meeting.completed".to_string(),
                webhook_url: "https://example.com/hook".to_string(),
                state: "failed".to_string(),
                attempts: 2,
                last_error: Some("timeout".to_string()),
                last_status_code: Some(504),
                created_at: old.clone(),
                last_attempt_at: Some(old.clone()),
                next_attempt_at: None,
            })
            .unwrap();
        let wh_json =
            serde_json::to_value(&store.get_webhook_delivery("wh-1").unwrap().unwrap()).unwrap();
        assert_eq!(wh_json["webhookURL"], "https://example.com/hook");

        store
            .upsert_personalization_entity(&PersonalizationEntityDTO {
                id: "ent-1".to_string(),
                value: "Resonant".to_string(),
                entity_type: "product".to_string(),
                scope: "global".to_string(),
                confidence: 0.95,
                positive_count: 5,
                negative_count: 0,
                is_user_pinned: true,
                is_suppressed: false,
                eligibility: "eligible".to_string(),
            })
            .unwrap();
        store
            .upsert_format_pref(&PersonalizationFormatPreferenceDTO {
                id: "fp-1".to_string(),
                category: "casing".to_string(),
                scope: "chat".to_string(),
                preferred_value: "lowercase".to_string(),
                confidence: 0.8,
                positive_count: 4,
                negative_count: 0,
                is_suppressed: false,
                eligibility: "eligible".to_string(),
            })
            .unwrap();
        store
            .upsert_personalization_style(&PersonalizationStyleDTO {
                id: "st-1".to_string(),
                scope: "email".to_string(),
                evidence_count: 10,
                summary: "Concise and direct".to_string(),
            })
            .unwrap();
        store
            .insert_correction_event(&CorrectionEventRecord {
                id: "ce-1".to_string(),
                spoken: "para keet".to_string(),
                corrected: "Parakeet".to_string(),
                app_name: Some("VS Code".to_string()),
                bundle_id: Some("code.exe".to_string()),
                surface_scope: None,
                verified_host: None,
                created_at: old.clone(),
            })
            .unwrap();

        let report = store.prune_by_retention_at(30, now).unwrap();
        assert_eq!(report.dictations_deleted, 1);
        assert_eq!(report.memos_deleted, 1);
        assert_eq!(report.meetings_deleted, 1);
        assert_eq!(report.ambient_snapshots_deleted, 1);
        assert_eq!(report.correction_events_deleted, 1);
        assert_eq!(report.webhook_deliveries_deleted, 1);
        assert_eq!(store.count_dictations().unwrap(), 1);
        assert_eq!(store.count_memos().unwrap(), 1);
        assert_eq!(store.count_completed_meetings().unwrap(), 1);

        store.clear_all().unwrap();
        assert_eq!(store.count_dictations().unwrap(), 0);
        assert_eq!(store.count_memos().unwrap(), 0);
        assert_eq!(store.count_completed_meetings().unwrap(), 0);
        assert!(store.list_voiceprints().unwrap().is_empty());
        assert!(store.list_personalization_entities().unwrap().is_empty());
    }

    #[test]
    fn resonantbackup_export_and_import_roundtrip() {
        let tmp1 = TempDir::new().unwrap();
        let paths1 = AppPaths::from_root(tmp1.path());
        let settings1 = SettingsManager::load(paths1.clone()).unwrap();
        let store1 = DataStore::open(&paths1.db_path).unwrap();

        settings1
            .update(|s| {
                s.hotkey_trigger = "f14".to_string();
                s.transcription_language = "de".to_string();
                // Out of sight while Labs is off, but still the user's choice.
                s.dictation_indicator_style = "notch".to_string();
                s.meeting_indicator_style = "notch".to_string();
            })
            .unwrap();
        store1
            .insert_dictionary_word(&DictionaryWordRecord {
                id: "w1".to_string(),
                spoken: "parakeet".to_string(),
                written: "Parakeet".to_string(),
                auto_learned: false,
                suppressed: false,
                created_at: Utc::now().to_rfc3339(),
            })
            .unwrap();
        store1
            .insert_smart_link(&SmartLinkDTO {
                id: "sl1".to_string(),
                trigger: "my calendar".to_string(),
                url: "https://cal.com/alice".to_string(),
                label: "Calendar".to_string(),
                is_enabled: true,
            })
            .unwrap();

        let backup_file = tmp1.path().join("Resonant-Backup.resonantbackup");
        let export_stats = store1
            .export_backup_to_file(&settings1, &backup_file)
            .unwrap();
        assert_eq!(export_stats.entry_count, 1);
        assert_eq!(export_stats.smart_link_count, 1);
        assert!(export_stats.byte_size > 0);

        // Restore into a completely fresh workspace.
        let tmp2 = TempDir::new().unwrap();
        let paths2 = AppPaths::from_root(tmp2.path());
        let settings2 = SettingsManager::load(paths2.clone()).unwrap();
        let store2 = DataStore::open(&paths2.db_path).unwrap();

        let import_stats = store2
            .import_backup_from_file(&settings2, &backup_file)
            .unwrap();
        assert_eq!(import_stats.dictionary_imported, 1);
        assert_eq!(import_stats.smart_links_imported, 1);
        assert_eq!(settings2.snapshot().hotkey_trigger, "f14");
        assert_eq!(settings2.snapshot().transcription_language, "de");
        assert_eq!(settings2.snapshot().dictation_indicator_style, "bottomPill");
        settings2.update(|s| s.labs_all_indicators_enabled = true).unwrap();
        assert_eq!(settings2.snapshot().dictation_indicator_style, "notch");
        assert_eq!(settings2.snapshot().meeting_indicator_style, "notch");

        // Second import is idempotent (all skipped).
        let second = store2
            .import_backup_from_file(&settings2, &backup_file)
            .unwrap();
        assert_eq!(second.dictionary_imported, 0);
        assert_eq!(second.dictionary_skipped, 1);
        assert_eq!(second.smart_links_imported, 0);
        assert_eq!(second.smart_links_skipped, 1);
    }

    #[test]
    fn delete_correction_event_removes_existing_row_and_returns_false_when_missing() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(&tmp.path().join("test.db")).unwrap();

        let rec = CorrectionEventRecord {
            id: "ce-undo-1".to_string(),
            spoken: "I will".to_string(),
            corrected: "I’ll".to_string(),
            app_name: Some("Slack".to_string()),
            bundle_id: Some("com.tinyspeck.slack".to_string()),
            surface_scope: None,
            verified_host: None,
            created_at: Utc::now().to_rfc3339(),
        };
        store.insert_correction_event(&rec).unwrap();
        assert_eq!(store.list_correction_events(None).unwrap().len(), 1);

        assert!(store.delete_correction_event("ce-undo-1").unwrap());
        assert!(store.list_correction_events(None).unwrap().is_empty());
        assert!(!store.delete_correction_event("ce-undo-1").unwrap());
        assert!(!store.delete_correction_event("missing-id").unwrap());

        store
            .insert_dictionary_word(&DictionaryWordRecord {
                id: "w-manual".to_string(),
                spoken: "grafanna".to_string(),
                written: "Grafana".to_string(),
                auto_learned: false,
                suppressed: false,
                created_at: Utc::now().to_rfc3339(),
            })
            .unwrap();

        store
            .insert_dictionary_word(&DictionaryWordRecord {
                id: "w-undo-suppress".to_string(),
                spoken: "grafanna".to_string(),
                written: "Grafana".to_string(),
                auto_learned: true,
                suppressed: false,
                created_at: Utc::now().to_rfc3339(),
            })
            .unwrap();
        assert!(!store
            .suppress_auto_learned_dictionary_word("w-manual", "grafanna", "Grafana")
            .unwrap());
        assert!(!store
            .suppress_auto_learned_dictionary_word("w-undo-suppress", "grafanna", "Other")
            .unwrap());
        assert!(store
            .suppress_auto_learned_dictionary_word("w-undo-suppress", " GRAFANNA ", "Grafana")
            .unwrap());
        assert!(!store
            .suppress_auto_learned_dictionary_word("w-undo-suppress", "grafanna", "Grafana")
            .unwrap());
        assert!(store
            .list_dictionary_words(false)
            .unwrap()
            .iter()
            .all(|w| w.id != "w-undo-suppress"));
        let suppressed_row = store
            .list_dictionary_words(true)
            .unwrap()
            .into_iter()
            .find(|w| w.id == "w-undo-suppress")
            .expect("suppressed row persists for re-learn prevention");
        assert!(suppressed_row.suppressed);
    }

    #[test]
    fn clear_personalization_rolls_back_and_closes_tx_on_late_abort() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(&tmp.path().join("abort_personalization.db")).unwrap();

        {
            let conn = store.conn.lock().expect("db mutex poisoned");
            conn.execute_batch(
                "INSERT INTO personalization_entities (
                    id, value, entity_type, scope, confidence, positive_count, negative_count, is_user_pinned, is_suppressed, eligibility, updated_at
                 ) VALUES ('pe-1', 'Grafana', 'customTerm', 'global', 0.9, 2, 0, 0, 0, 'eligible', '2026-12-17T00:00:00Z');
                 INSERT INTO correction_events (
                    id, spoken, corrected, created_at
                 ) VALUES ('ce-1', 'I will', 'I''ll', '2026-12-17T00:00:00Z');
                 CREATE TRIGGER fail_correction_events_delete BEFORE DELETE ON correction_events
                 BEGIN
                     SELECT RAISE(ABORT, 'injected abort');
                 END;",
            )
            .unwrap();
        }

        assert!(store.clear_personalization().is_err());

        {
            let conn = store.conn.lock().expect("db mutex poisoned");
            let pe_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM personalization_entities", [], |r| {
                    r.get(0)
                })
                .unwrap();
            let ce_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM correction_events", [], |r| r.get(0))
                .unwrap();
            assert_eq!(pe_count, 1, "earlier table deletion must roll back");
            assert_eq!(ce_count, 1);
            conn.execute_batch("DROP TRIGGER fail_correction_events_delete;")
                .unwrap();
        }

        // Retrying after the transient failure must not hit an open transaction error.
        store.clear_personalization().unwrap();
        let conn = store.conn.lock().expect("db mutex poisoned");
        let pe_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM personalization_entities", [], |r| {
                r.get(0)
            })
            .unwrap();
        let ce_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM correction_events", [], |r| r.get(0))
            .unwrap();
        assert_eq!(pe_after, 0);
        assert_eq!(ce_after, 0);
    }

    #[test]
    fn clear_all_rolls_back_and_closes_tx_on_late_abort() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(&tmp.path().join("abort_all.db")).unwrap();

        {
            let conn = store.conn.lock().expect("db mutex poisoned");
            conn.execute_batch(
                "INSERT INTO dictations (id, text, created_at) VALUES ('d-1', 'hello', '2026-12-17T00:00:00Z');
                 INSERT INTO correction_events (id, spoken, corrected, created_at) VALUES ('ce-1', 'I will', 'I''ll', '2026-12-17T00:00:00Z');
                 CREATE TRIGGER fail_all_late_delete BEFORE DELETE ON correction_events
                 BEGIN
                     SELECT RAISE(ABORT, 'injected abort');
                 END;",
            )
            .unwrap();
        }

        let rev_before = store.company_graph_revision();
        assert!(store.clear_all().is_err());
        assert_eq!(store.company_graph_revision(), rev_before);

        {
            let conn = store.conn.lock().expect("db mutex poisoned");
            let d_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM dictations", [], |r| r.get(0))
                .unwrap();
            let ce_count: i64 = conn
                .query_row("SELECT COUNT(*) FROM correction_events", [], |r| r.get(0))
                .unwrap();
            assert_eq!(d_count, 1, "earlier dictations deletion must roll back");
            assert_eq!(ce_count, 1);
            conn.execute_batch("DROP TRIGGER fail_all_late_delete;")
                .unwrap();
        }

        // Retrying clear_all must succeed without `cannot start a transaction within a transaction`.
        store.clear_all().unwrap();
        assert_eq!(store.company_graph_revision(), rev_before + 1);
        let conn = store.conn.lock().expect("db mutex poisoned");
        let d_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM dictations", [], |r| r.get(0))
            .unwrap();
        let ce_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM correction_events", [], |r| r.get(0))
            .unwrap();
        assert_eq!(d_after, 0);
        assert_eq!(ce_after, 0);
    }

    #[test]
    fn insert_dictionary_word_if_spoken_absent_guards_conflicts_and_suppressions() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(&tmp.path().join("dict_guard.db")).unwrap();

        let make = |id: &str, spoken: &str, written: &str, auto_learned: bool, suppressed: bool| {
            DictionaryWordRecord {
                id: id.to_string(),
                spoken: spoken.to_string(),
                written: written.to_string(),
                auto_learned,
                suppressed,
                created_at: "2026-12-17T00:00:00Z".to_string(),
            }
        };

        assert!(!store
            .insert_dictionary_word_if_spoken_absent(&make("e1", " ", "Thijs", true, false))
            .unwrap());
        assert!(!store
            .insert_dictionary_word_if_spoken_absent(&make("e2", "same", "same", true, false))
            .unwrap());

        assert!(store
            .insert_dictionary_word_if_spoken_absent(&make("w1", "teece", "Thys", false, false))
            .unwrap());
        assert!(!store
            .insert_dictionary_word_if_spoken_absent(&make("w2", " Teece ", "Thijs", true, false))
            .unwrap());
        assert!(!store
            .insert_dictionary_word_if_spoken_absent(&make("w3", "teece", "Thijs", true, true))
            .unwrap());

        // Unicode case collision and suppressed entry blocking.
        assert!(store
            .insert_dictionary_word_if_spoken_absent(&make("u1", "über", "Über", true, true))
            .unwrap());
        assert!(!store
            .insert_dictionary_word_if_spoken_absent(&make("u2", "ÜBER", "Uber", true, false))
            .unwrap());

        let words = store.list_dictionary_words(true).unwrap();
        assert_eq!(words.len(), 2);
        let teece = words.iter().find(|w| w.spoken == "teece").unwrap();
        assert_eq!(teece.written, "Thys");
        assert!(!teece.auto_learned);
        assert!(!teece.suppressed);
    }
}
