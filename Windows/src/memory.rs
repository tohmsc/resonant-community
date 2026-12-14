//! Store-isolated Unified Memory index (`memory.sqlite`, `memory_state.json`,
//! `memory_overrides.json`) and deterministic $0 projection for Windows.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, NaiveDate, Utc};
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::db::{DataStore, DictationRecord, MeetingRecord, MemoRecord};
use crate::paths::atomic_write;

pub const MEMORY_SCHEMA_VERSION: i32 = 2;
pub const MEMORY_EXTRACTOR_VERSION: i32 = 3;
pub const MEMORY_MAX_CHUNK_BYTES: usize = 1000;
pub const MEMORY_DRIFT_THRESHOLD_SECONDS: f64 = 14.0 * 24.0 * 60.0 * 60.0;
pub const COVERAGE_MODE_DETERMINISTIC_ONLY: &str = "deterministic_only";
pub const COVERAGE_MODE_ENRICHED: &str = "enriched";
pub const COVERAGE_MODE_MIXED: &str = "mixed";

const GENERIC_TOPIC_TITLES: &[&str] = &[
    "meeting",
    "untitled",
    "untitled meeting",
    "call",
    "sync",
    "1:1",
    "1-1",
    "quick sync",
    "standup",
    "check-in",
    "checkin",
    "dictation",
    "memo",
    "voice memo",
    "notes",
    "note",
    "chat",
];

// ---------------------------------------------------------------------------
// Wire DTOs (mirrors WebUIBridge+Privacy.swift & WebUI/src/bridge.ts)
// ---------------------------------------------------------------------------

/// Counts of indexed sources grouped by type.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemorySourceCountsDTO {
    pub meeting: usize,
    pub dictation: usize,
    pub memo: usize,
    pub total: usize,
}

/// Counts of commitment claims grouped by drift/completion status.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryClaimCountsDTO {
    pub total: usize,
    pub open: usize,
    pub drifting: usize,
    pub completed: usize,
}

/// Unified Memory index status returned by `memory.*` RPC handlers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryStatusDTO {
    pub state: String,
    pub workspace_generation: u64,
    pub schema_version: i32,
    pub extractor_version: i32,
    pub counts_by_source_type: MemorySourceCountsDTO,
    pub chunk_count: usize,
    pub mention_count: usize,
    pub claim_counts: MemoryClaimCountsDTO,
    pub last_reconciled_at: Option<String>,
    pub coverage_mode: String,
    pub dismissed_commitment_count: usize,
    pub message: Option<String>,
}

/// Operational state of the local Unified Memory index.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MemoryIndexState {
    Ready,
    Paused,
    Rebuilding,
    Clearing,
    Unavailable,
    Stale,
}

impl MemoryIndexState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ready => "ready",
            Self::Paused => "paused",
            Self::Rebuilding => "rebuilding",
            Self::Clearing => "clearing",
            Self::Unavailable => "unavailable",
            Self::Stale => "stale",
        }
    }

    pub fn from_str(raw: &str) -> Option<Self> {
        match raw.trim() {
            "ready" => Some(Self::Ready),
            "paused" => Some(Self::Paused),
            "rebuilding" => Some(Self::Rebuilding),
            "clearing" => Some(Self::Clearing),
            "unavailable" => Some(Self::Unavailable),
            "stale" => Some(Self::Stale),
            _ => None,
        }
    }
}

/// Source record category in the Unified Memory index.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MemorySourceType {
    Meeting,
    Dictation,
    Memo,
}

impl MemorySourceType {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Meeting => "meeting",
            Self::Dictation => "dictation",
            Self::Memo => "memo",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryControlState {
    pub workspace_generation: u64,
    pub state: MemoryIndexState,
    pub schema_version: i32,
    pub extractor_version: i32,
    pub last_reconciled_at: Option<String>,
    pub last_reconciled_inventory_started_at: Option<String>,
    pub updated_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryOverrides {
    #[serde(default = "default_overrides_version")]
    pub version: i32,
    #[serde(default)]
    pub dismissed_commitment_keys: HashSet<String>,
    #[serde(default)]
    pub pinned_keys: HashSet<String>,
    #[serde(default)]
    pub merge_overrides: HashMap<String, String>,
    #[serde(default)]
    pub do_not_merge_pairs: HashSet<String>,
    #[serde(default)]
    pub updated_at: Option<String>,
}

fn default_overrides_version() -> i32 {
    1
}

impl Default for MemoryOverrides {
    fn default() -> Self {
        Self {
            version: 1,
            dismissed_commitment_keys: HashSet::new(),
            pinned_keys: HashSet::new(),
            merge_overrides: HashMap::new(),
            do_not_merge_pairs: HashSet::new(),
            updated_at: None,
        }
    }
}

// ---------------------------------------------------------------------------
// Deterministic Projection Structures
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct MemoryIndexedChunk {
    pub field_variant: String,
    pub chunk_index: usize,
    pub byte_start: usize,
    pub byte_end: usize,
    pub speaker_key: Option<String>,
    pub speaker_label: Option<String>,
    pub timestamp_sec: Option<f64>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct MemorySourceMention {
    pub entity_kind: String,
    pub raw_key: String,
    pub key_origin: String,
    pub display_name: String,
    pub email: Option<String>,
    pub domain: Option<String>,
    pub role: String,
    pub byte_start: Option<usize>,
    pub byte_end: Option<usize>,
    pub timestamp_sec: Option<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct MemoryClaimObservation {
    pub stable_item_id: String,
    pub kind: String,
    pub origin: String,
    pub text: String,
    pub owner_raw_key: Option<String>,
    pub owner_role: String,
    pub counterparty_raw_key: Option<String>,
    pub topic_raw_key: Option<String>,
    pub due_text: Option<String>,
    pub due_at: Option<f64>,
    pub explicit_completed: bool,
    pub field_variant: String,
    pub byte_start: usize,
    pub byte_end: usize,
    pub speaker_key: Option<String>,
    pub timestamp_sec: Option<f64>,
    pub quote: String,
    pub confidence: f64,
    pub observed_at: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct IndexedSourcePayload {
    pub source_type: MemorySourceType,
    pub source_id: String,
    pub revision_hash: String,
    pub source_updated_at: f64,
    pub started_at: Option<f64>,
    pub ended_at: Option<f64>,
    pub title: String,
    pub app_name: Option<String>,
    pub extraction_status: String,
    pub extractor_version: i32,
    pub chunks: Vec<MemoryIndexedChunk>,
    pub mentions: Vec<MemorySourceMention>,
    pub claims: Vec<MemoryClaimObservation>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UTF8TextSpan {
    pub byte_start: usize,
    pub byte_end: usize,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TranscriptUtteranceSpan {
    pub speaker_key: String,
    pub speaker_label: String,
    pub timestamp_sec: Option<f64>,
    pub byte_start: usize,
    pub byte_end: usize,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ControlStateRead {
    Missing,
    Valid(MemoryControlState),
    Corrupt(String),
}

// ---------------------------------------------------------------------------
// MemoryIndexManager
// ---------------------------------------------------------------------------

/// Coordinates the store-isolated Unified Memory SQLite FTS5 index, durable
/// sidecar control state (`memory_state.json`), and user overrides
/// (`memory_overrides.json`) on Windows.
pub struct MemoryIndexManager {
    workspace_dir: PathBuf,
    lock: Mutex<()>,
}

impl MemoryIndexManager {
    /// Creates a store-isolated manager under `<data_root>/memory/<hash16>`.
    pub fn new(data_root: &Path, db_path: &Path) -> Self {
        let canonical = canonical_store_path_string(db_path);
        let hash = sha256_hex_prefix(&canonical, 16);
        Self {
            workspace_dir: data_root.join("memory").join(hash),
            lock: Mutex::new(()),
        }
    }

    /// Creates a manager explicitly rooted at `workspace_dir` (for isolated tests).
    pub fn with_workspace_dir(workspace_dir: impl Into<PathBuf>) -> Self {
        Self {
            workspace_dir: workspace_dir.into(),
            lock: Mutex::new(()),
        }
    }

    pub fn workspace_dir(&self) -> &Path {
        &self.workspace_dir
    }

    pub fn database_path(&self) -> PathBuf {
        self.workspace_dir.join("memory.sqlite")
    }

    pub fn wal_path(&self) -> PathBuf {
        self.workspace_dir.join("memory.sqlite-wal")
    }

    pub fn shm_path(&self) -> PathBuf {
        self.workspace_dir.join("memory.sqlite-shm")
    }

    pub fn state_path(&self) -> PathBuf {
        self.workspace_dir.join("memory_state.json")
    }

    pub fn overrides_path(&self) -> PathBuf {
        self.workspace_dir.join("memory_overrides.json")
    }

    /// Reads current Unified Memory status without mutating disk or unpausing.
    pub fn status(&self) -> MemoryStatusDTO {
        self.status_at(Utc::now())
    }

    /// Reads current Unified Memory status evaluating commitment drift relative to `now`.
    pub fn status_at(&self, now: DateTime<Utc>) -> MemoryStatusDTO {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        self.status_at_unlocked(now)
    }

    /// Deterministically rebuilds `memory.sqlite` from `store` at $0 cost,
    /// preserving `memory_overrides.json` and transitioning to `ready`.
    pub fn rebuild(&self, store: &DataStore) -> Result<MemoryStatusDTO> {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        self.rebuild_unlocked(store, true)?;
        Ok(self.status_at_unlocked(Utc::now()))
    }

    /// Wipes `memory.sqlite` (+ WAL/SHM), bumps `workspaceGeneration`, and persists
    /// `state = "paused"` while preserving `memory_overrides.json`.
    pub fn clear_and_pause(&self) -> Result<MemoryStatusDTO> {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        let prev_gen = match self.read_control_state_checked() {
            ControlStateRead::Valid(s) => s.workspace_generation,
            ControlStateRead::Missing | ControlStateRead::Corrupt(_) => 0,
        };
        let next_gen = prev_gen.saturating_add(1).max(1);
        let now_iso = Utc::now().to_rfc3339();
        let paused = MemoryControlState {
            workspace_generation: next_gen,
            state: MemoryIndexState::Paused,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: None,
            last_reconciled_inventory_started_at: None,
            updated_at: now_iso,
        };
        // Fence readers FIRST before deleting database files.
        self.write_control_state(&paused)?;
        self.remove_database_family_strict()?;
        Ok(self.status_at_unlocked(Utc::now()))
    }

    /// Resumes from `paused` state and executes a deterministic rebuild from `store`.
    pub fn resume(&self, store: &DataStore) -> Result<MemoryStatusDTO> {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        let existing = match self.read_control_state_checked() {
            ControlStateRead::Valid(s) => Some(s),
            ControlStateRead::Missing => self.control_state_from_existing_sqlite()?,
            ControlStateRead::Corrupt(reason) => {
                return Err(anyhow!(
                    "Memory control state is unreadable or corrupt: {reason}"
                ));
            }
        };

        if let Some(mut ctrl) = existing {
            if ctrl.state == MemoryIndexState::Paused {
                ctrl.state = MemoryIndexState::Ready;
                ctrl.updated_at = Utc::now().to_rfc3339();
                self.write_control_state(&ctrl)?;
            }
        }

        self.rebuild_unlocked(store, true)?;
        Ok(self.status_at_unlocked(Utc::now()))
    }

    /// Reconciles the index against `store` only if not `paused`, `clearing`, or corrupt.
    /// Returns `Ok(true)` if reconciliation ran, `Ok(false)` if fenced/skipped.
    pub fn reconcile_if_ready(&self, store: &DataStore) -> Result<bool> {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        match self.read_control_state_checked() {
            ControlStateRead::Corrupt(_) => return Ok(false),
            ControlStateRead::Valid(ctrl) => {
                if matches!(
                    ctrl.state,
                    MemoryIndexState::Paused | MemoryIndexState::Clearing
                ) {
                    return Ok(false);
                }
                if ctrl.state != MemoryIndexState::Ready || !self.database_path().exists() {
                    self.rebuild_unlocked(store, true)?;
                    return Ok(true);
                }
            }
            ControlStateRead::Missing => {
                if let Ok(Some(db_ctrl)) = self.control_state_from_existing_sqlite() {
                    if matches!(
                        db_ctrl.state,
                        MemoryIndexState::Paused | MemoryIndexState::Clearing
                    ) {
                        return Ok(false);
                    }
                    if db_ctrl.state != MemoryIndexState::Ready {
                        self.rebuild_unlocked(store, true)?;
                        return Ok(true);
                    }
                } else if self.database_path().exists() {
                    // Existing SQLite file whose meta could not be safely read: do not wipe blindly,
                    // wait for explicit rebuild or valid control state.
                    return Ok(false);
                } else {
                    self.rebuild_unlocked(store, true)?;
                    return Ok(true);
                }
            }
        }

        self.reconcile_incremental_unlocked(store)?;
        Ok(true)
    }

    /// Incrementally indexes or updates a finalized meeting (or removes an active meeting).
    /// Strict no-op when paused, clearing, corrupt, or unbuilt.
    pub fn index_meeting(&self, meeting: &MeetingRecord) {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        if !self.is_ready_for_incremental_write() {
            return;
        }
        if let Some(payload) = build_meeting_payload(meeting) {
            let _ = self.upsert_single_payload_unlocked(&payload);
        } else {
            let id = normalize_source_id(&meeting.id);
            let _ = self.delete_source_unlocked(MemorySourceType::Meeting, &id);
        }
    }

    /// Incrementally indexes or updates a dictation. Strict no-op when paused/clearing/corrupt.
    pub fn index_dictation(&self, dictation: &DictationRecord) {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        if !self.is_ready_for_incremental_write() {
            return;
        }
        let payload = build_dictation_payload(dictation);
        let _ = self.upsert_single_payload_unlocked(&payload);
    }

    /// Incrementally indexes or updates a memo. Strict no-op when paused/clearing/corrupt.
    pub fn index_memo(&self, memo: &MemoRecord) {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        if !self.is_ready_for_incremental_write() {
            return;
        }
        let payload = build_memo_payload(memo);
        let _ = self.upsert_single_payload_unlocked(&payload);
    }

    /// Removes a deleted source from `memory.sqlite`. Strict no-op when paused/clearing/corrupt.
    pub fn remove_source(&self, source_type: MemorySourceType, source_id: &str) {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        if !self.is_ready_for_incremental_write() {
            return;
        }
        let id = normalize_source_id(source_id);
        let _ = self.delete_source_unlocked(source_type, &id);
    }

    /// Full workspace clear: wipes `memory.sqlite` (+ WAL/SHM), `memory_overrides.json`,
    /// and resets control state to `ready` with bumped `workspaceGeneration`.
    pub fn clear_for_workspace_wipe(&self) -> Result<()> {
        let _guard = self.lock.lock().expect("memory mutex poisoned");
        let prev_gen = match self.read_control_state_checked() {
            ControlStateRead::Valid(s) => s.workspace_generation,
            ControlStateRead::Missing | ControlStateRead::Corrupt(_) => 0,
        };
        let next_gen = prev_gen.saturating_add(1).max(1);
        let now_iso = Utc::now().to_rfc3339();

        let clearing = MemoryControlState {
            workspace_generation: next_gen,
            state: MemoryIndexState::Clearing,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: None,
            last_reconciled_inventory_started_at: None,
            updated_at: now_iso.clone(),
        };
        self.write_control_state(&clearing)?;
        self.remove_database_family_strict()?;
        remove_file_strict(&self.overrides_path())?;
        self.remove_orphaned_temps()?;

        let clean = MemoryControlState {
            workspace_generation: next_gen,
            state: MemoryIndexState::Ready,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: None,
            last_reconciled_inventory_started_at: None,
            updated_at: Utc::now().to_rfc3339(),
        };
        self.write_control_state(&clean)?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Overrides persistence (for tests & future commitment/entity features)
    // -----------------------------------------------------------------------

    pub fn load_overrides(&self) -> MemoryOverrides {
        let path = self.overrides_path();
        let Ok(bytes) = fs::read(path) else {
            return MemoryOverrides::default();
        };
        serde_json::from_slice(&bytes).unwrap_or_default()
    }

    pub fn save_overrides(&self, overrides: &MemoryOverrides) -> Result<()> {
        let bytes = serde_json::to_vec(overrides)?;
        atomic_write(&self.overrides_path(), &bytes).context("write memory_overrides.json")
    }

    // -----------------------------------------------------------------------
    // Internal unlocked implementation
    // -----------------------------------------------------------------------

    fn status_at_unlocked(&self, now: DateTime<Utc>) -> MemoryStatusDTO {
        let overrides = self.load_overrides();
        let dismissed_count = overrides.dismissed_commitment_keys.len();

        let control = match self.read_control_state_checked() {
            ControlStateRead::Missing => None,
            ControlStateRead::Valid(c) => Some(c),
            ControlStateRead::Corrupt(reason) => {
                return non_ready_status(
                    MemoryIndexState::Unavailable,
                    0,
                    MEMORY_SCHEMA_VERSION,
                    MEMORY_EXTRACTOR_VERSION,
                    None,
                    dismissed_count,
                    format!("Unified memory control state is unreadable or corrupt: {reason}"),
                );
            }
        };

        let current_gen = control.as_ref().map(|c| c.workspace_generation).unwrap_or(0);
        let ctrl_schema = control
            .as_ref()
            .map(|c| c.schema_version)
            .unwrap_or(MEMORY_SCHEMA_VERSION);
        let ctrl_extractor = control
            .as_ref()
            .map(|c| c.extractor_version)
            .unwrap_or(MEMORY_EXTRACTOR_VERSION);
        let ctrl_last_reconciled = control.as_ref().and_then(|c| c.last_reconciled_at.clone());

        if let Some(ref ctrl) = control {
            if ctrl.state != MemoryIndexState::Ready {
                return non_ready_status(
                    ctrl.state,
                    ctrl.workspace_generation,
                    ctrl.schema_version,
                    ctrl.extractor_version,
                    ctrl.last_reconciled_at.clone(),
                    dismissed_count,
                    non_ready_message(ctrl.state).to_string(),
                );
            }
        }

        let db_path = self.database_path();
        if !db_path.exists() {
            return non_ready_status(
                MemoryIndexState::Unavailable,
                current_gen,
                ctrl_schema,
                ctrl_extractor,
                ctrl_last_reconciled,
                dismissed_count,
                "Unified memory index has not been built yet for this store.".to_string(),
            );
        }

        match self.query_ready_status_from_sqlite(
            &db_path,
            control.as_ref(),
            &overrides,
            now,
        ) {
            Ok(dto) => dto,
            Err(err) => non_ready_status(
                MemoryIndexState::Unavailable,
                current_gen,
                ctrl_schema,
                ctrl_extractor,
                ctrl_last_reconciled,
                dismissed_count,
                err.to_string(),
            ),
        }
    }

    fn query_ready_status_from_sqlite(
        &self,
        db_path: &Path,
        control: Option<&MemoryControlState>,
        overrides: &MemoryOverrides,
        now: DateTime<Utc>,
    ) -> Result<MemoryStatusDTO> {
        let conn = open_readonly_sqlite(db_path)?;
        let tx = conn.unchecked_transaction()?;
        let meta = read_all_meta(&conn)?;

        let current_gen = control.map(|c| c.workspace_generation).unwrap_or(0);
        let db_gen = meta
            .get("workspace_generation")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(current_gen);
        let schema_version = meta
            .get("schema_version")
            .and_then(|v| v.parse::<i32>().ok())
            .unwrap_or(MEMORY_SCHEMA_VERSION);
        let extractor_version = meta
            .get("extractor_version")
            .and_then(|v| v.parse::<i32>().ok())
            .unwrap_or(MEMORY_EXTRACTOR_VERSION);
        let db_state = meta
            .get("state")
            .and_then(|v| MemoryIndexState::from_str(v))
            .unwrap_or(MemoryIndexState::Ready);
        let last_reconciled = meta
            .get("last_reconciled_at")
            .cloned()
            .or_else(|| control.and_then(|c| c.last_reconciled_at.clone()));
        let dismissed_count = overrides.dismissed_commitment_keys.len();

        if let Some(ctrl) = control {
            if db_gen != ctrl.workspace_generation {
                let _ = tx.commit();
                return Ok(non_ready_status(
                    MemoryIndexState::Stale,
                    ctrl.workspace_generation,
                    schema_version,
                    extractor_version,
                    last_reconciled,
                    dismissed_count,
                    "Unified memory index generation rotated; retry read.".to_string(),
                ));
            }
        }

        if db_state != MemoryIndexState::Ready {
            let _ = tx.commit();
            return Ok(non_ready_status(
                db_state,
                db_gen,
                schema_version,
                extractor_version,
                last_reconciled,
                dismissed_count,
                format!("Unified memory index is {}.", db_state.as_str()),
            ));
        }

        if has_legacy_extractor_sources(&conn)? {
            let _ = tx.commit();
            return Ok(non_ready_status(
                MemoryIndexState::Stale,
                db_gen,
                schema_version,
                extractor_version,
                last_reconciled,
                dismissed_count,
                format!(
                    "Unified memory index contains sources projected by an older extractor version than {MEMORY_EXTRACTOR_VERSION}; awaiting reconciliation."
                ),
            ));
        }

        if extractor_version < MEMORY_EXTRACTOR_VERSION && has_any_sources(&conn)? {
            let _ = tx.commit();
            return Ok(non_ready_status(
                MemoryIndexState::Stale,
                db_gen,
                schema_version,
                extractor_version,
                last_reconciled,
                dismissed_count,
                format!(
                    "Unified memory extractor version {extractor_version} is older than required version {MEMORY_EXTRACTOR_VERSION}; awaiting reconciliation."
                ),
            ));
        }

        let mut meeting_count = 0usize;
        let mut dictation_count = 0usize;
        let mut memo_count = 0usize;
        {
            let mut stmt =
                conn.prepare("SELECT source_type, COUNT(*) FROM sources GROUP BY source_type;")?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
            for row in rows {
                let (st, count) = row?;
                let c = count.max(0) as usize;
                match st.as_str() {
                    "meeting" => meeting_count = c,
                    "dictation" => dictation_count = c,
                    "memo" => memo_count = c,
                    _ => {}
                }
            }
        }

        let chunk_count: usize = conn
            .query_row("SELECT COUNT(*) FROM chunks;", [], |r| r.get::<_, i64>(0))?
            .max(0) as usize;
        let mention_count: usize = conn
            .query_row("SELECT COUNT(*) FROM source_mentions;", [], |r| {
                r.get::<_, i64>(0)
            })?
            .max(0) as usize;

        let now_sec = datetime_to_unix_sec(now);
        let mut open_claims = 0usize;
        let mut drifting_claims = 0usize;
        let mut completed_claims = 0usize;
        {
            let mut stmt = conn.prepare(
                "SELECT stable_item_id, explicit_completed, due_at, observed_at FROM claim_observations WHERE kind = 'commitment';",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)? != 0,
                    r.get::<_, Option<f64>>(2)?,
                    r.get::<_, f64>(3)?,
                ))
            })?;
            for row in rows {
                let (stable_id, completed, due_at, observed_at) = row?;
                if overrides.dismissed_commitment_keys.contains(&stable_id) {
                    continue;
                }
                match compute_claim_status(completed, due_at, observed_at, now_sec) {
                    ClaimStatus::Open => open_claims += 1,
                    ClaimStatus::Drifting => drifting_claims += 1,
                    ClaimStatus::Completed => completed_claims += 1,
                }
            }
        }

        let mut statuses = HashSet::new();
        {
            let mut stmt = conn.prepare("SELECT DISTINCT extraction_status FROM sources;")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for row in rows {
                let trimmed = row?.trim().to_ascii_lowercase();
                if !trimmed.is_empty() {
                    statuses.insert(trimmed);
                }
            }
        }
        let coverage_mode = detect_coverage_mode(&statuses);

        tx.commit()?;
        Ok(MemoryStatusDTO {
            state: MemoryIndexState::Ready.as_str().to_string(),
            workspace_generation: db_gen,
            schema_version,
            extractor_version,
            counts_by_source_type: MemorySourceCountsDTO {
                meeting: meeting_count,
                dictation: dictation_count,
                memo: memo_count,
                total: meeting_count + dictation_count + memo_count,
            },
            chunk_count,
            mention_count,
            claim_counts: MemoryClaimCountsDTO {
                total: open_claims + drifting_claims + completed_claims,
                open: open_claims,
                drifting: drifting_claims,
                completed: completed_claims,
            },
            last_reconciled_at: last_reconciled,
            coverage_mode,
            dismissed_commitment_count: dismissed_count,
            message: None,
        })
    }

    fn rebuild_unlocked(&self, store: &DataStore, bump_generation: bool) -> Result<()> {
        let (prev_gen, prev_last_reconciled, prev_inv_started) =
            match self.read_control_state_checked() {
                ControlStateRead::Valid(s) => (
                    s.workspace_generation,
                    s.last_reconciled_at,
                    s.last_reconciled_inventory_started_at,
                ),
                ControlStateRead::Missing | ControlStateRead::Corrupt(_) => (0, None, None),
            };
        let next_gen = if bump_generation {
            prev_gen.saturating_add(1).max(1)
        } else {
            prev_gen.max(1)
        };

        let rebuilding_ctrl = MemoryControlState {
            workspace_generation: next_gen,
            state: MemoryIndexState::Rebuilding,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: prev_last_reconciled,
            last_reconciled_inventory_started_at: prev_inv_started,
            updated_at: Utc::now().to_rfc3339(),
        };
        self.write_control_state(&rebuilding_ctrl)?;
        self.remove_database_family_strict()?;

        let pass_started_at = Utc::now().to_rfc3339();
        let payloads = collect_all_payloads(store)?;
        let finished_at = Utc::now().to_rfc3339();

        {
            let mut conn = open_readwrite_sqlite(&self.database_path())?;
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            write_meta_value(&tx, "schema_version", &MEMORY_SCHEMA_VERSION.to_string())?;
            write_meta_value(&tx, "extractor_version", &MEMORY_EXTRACTOR_VERSION.to_string())?;
            write_meta_value(&tx, "workspace_generation", &next_gen.to_string())?;
            write_meta_value(&tx, "state", MemoryIndexState::Rebuilding.as_str())?;

            for payload in &payloads {
                upsert_source_unlocked(&tx, payload)?;
            }

            write_meta_value(&tx, "state", MemoryIndexState::Ready.as_str())?;
            write_meta_value(&tx, "last_reconciled_at", &finished_at)?;
            tx.commit()?;
            let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }

        let ready_ctrl = MemoryControlState {
            workspace_generation: next_gen,
            state: MemoryIndexState::Ready,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: Some(finished_at),
            last_reconciled_inventory_started_at: Some(pass_started_at),
            updated_at: Utc::now().to_rfc3339(),
        };
        self.write_control_state(&ready_ctrl)?;
        Ok(())
    }

    fn reconcile_incremental_unlocked(&self, store: &DataStore) -> Result<()> {
        let pass_started_at = Utc::now().to_rfc3339();
        let payloads = collect_all_payloads(store)?;
        let finished_at = Utc::now().to_rfc3339();

        let existing_gen = match self.read_control_state_checked() {
            ControlStateRead::Valid(c) => c.workspace_generation.max(1),
            _ => 1,
        };

        {
            let mut conn = open_readwrite_sqlite(&self.database_path())?;
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;

            let mut existing = HashMap::<(String, String), (String, i32)>::new();
            {
                let mut stmt = tx.prepare(
                    "SELECT source_type, source_id, revision_hash, extractor_version FROM sources;",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, i32>(3)?,
                    ))
                })?;
                for row in rows {
                    let (st, sid, hash, ext) = row?;
                    existing.insert((st, sid), (hash, ext));
                }
            }

            let mut present = HashSet::<(String, String)>::with_capacity(payloads.len());
            for payload in &payloads {
                let key = (
                    payload.source_type.as_str().to_string(),
                    payload.source_id.clone(),
                );
                present.insert(key.clone());
                let needs_upsert = match existing.get(&key) {
                    Some((hash, ext)) => {
                        hash != &payload.revision_hash || *ext != payload.extractor_version
                    }
                    None => true,
                };
                if needs_upsert {
                    upsert_source_unlocked(&tx, payload)?;
                }
            }

            for (st, sid) in existing.keys() {
                if !present.contains(&(st.clone(), sid.clone())) {
                    tx.execute(
                        "DELETE FROM sources WHERE source_type = ?1 AND source_id = ?2;",
                        params![st, sid],
                    )?;
                }
            }

            write_meta_value(&tx, "extractor_version", &MEMORY_EXTRACTOR_VERSION.to_string())?;
            write_meta_value(&tx, "state", MemoryIndexState::Ready.as_str())?;
            write_meta_value(&tx, "last_reconciled_at", &finished_at)?;
            tx.commit()?;
            let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }

        let ctrl = MemoryControlState {
            workspace_generation: existing_gen,
            state: MemoryIndexState::Ready,
            schema_version: MEMORY_SCHEMA_VERSION,
            extractor_version: MEMORY_EXTRACTOR_VERSION,
            last_reconciled_at: Some(finished_at),
            last_reconciled_inventory_started_at: Some(pass_started_at),
            updated_at: Utc::now().to_rfc3339(),
        };
        self.write_control_state(&ctrl)?;
        Ok(())
    }

    fn is_ready_for_incremental_write(&self) -> bool {
        if !self.database_path().exists() {
            return false;
        }
        match self.read_control_state_checked() {
            ControlStateRead::Valid(c) => c.state == MemoryIndexState::Ready,
            ControlStateRead::Corrupt(_) => false,
            ControlStateRead::Missing => matches!(
                self.control_state_from_existing_sqlite(),
                Ok(Some(c)) if c.state == MemoryIndexState::Ready
            ),
        }
    }

    fn upsert_single_payload_unlocked(&self, payload: &IndexedSourcePayload) -> Result<()> {
        let mut conn = open_readwrite_sqlite(&self.database_path())?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        upsert_source_unlocked(&tx, payload)?;
        tx.commit()?;
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        Ok(())
    }

    fn delete_source_unlocked(
        &self,
        source_type: MemorySourceType,
        source_id: &str,
    ) -> Result<()> {
        let mut conn = open_readwrite_sqlite(&self.database_path())?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM sources WHERE source_type = ?1 AND source_id = ?2;",
            params![source_type.as_str(), source_id],
        )?;
        tx.commit()?;
        let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        Ok(())
    }

    fn read_control_state_checked(&self) -> ControlStateRead {
        match fs::read(self.state_path()) {
            Ok(bytes) => match serde_json::from_slice::<MemoryControlState>(&bytes) {
                Ok(state) => ControlStateRead::Valid(state),
                Err(err) => ControlStateRead::Corrupt(err.to_string()),
            },
            Err(err) if err.kind() == ErrorKind::NotFound => ControlStateRead::Missing,
            Err(err) => ControlStateRead::Corrupt(err.to_string()),
        }
    }

    fn write_control_state(&self, state: &MemoryControlState) -> Result<()> {
        fs::create_dir_all(&self.workspace_dir).context("create memory workspace dir")?;
        let bytes = serde_json::to_vec(state)?;
        atomic_write(&self.state_path(), &bytes).context("write memory_state.json")
    }

    fn control_state_from_existing_sqlite(&self) -> Result<Option<MemoryControlState>> {
        let db_path = self.database_path();
        if !db_path.exists() {
            return Ok(None);
        }
        let conn = open_readonly_sqlite(&db_path)?;
        let meta = read_all_meta(&conn)?;
        let schema_version = meta
            .get("schema_version")
            .and_then(|v| v.parse::<i32>().ok())
            .unwrap_or(MEMORY_SCHEMA_VERSION);
        if schema_version > MEMORY_SCHEMA_VERSION {
            return Err(anyhow!(
                "Memory index schema version {schema_version} is newer than supported version {MEMORY_SCHEMA_VERSION}."
            ));
        }
        let workspace_generation = meta
            .get("workspace_generation")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(1);
        let extractor_version = meta
            .get("extractor_version")
            .and_then(|v| v.parse::<i32>().ok())
            .unwrap_or(MEMORY_EXTRACTOR_VERSION);
        let raw_state = meta
            .get("state")
            .and_then(|s| MemoryIndexState::from_str(s))
            .ok_or_else(|| anyhow!("Missing or invalid meta.state in memory.sqlite"))?;
        let state = if raw_state == MemoryIndexState::Ready && has_legacy_extractor_sources(&conn)? {
            MemoryIndexState::Stale
        } else {
            raw_state
        };
        Ok(Some(MemoryControlState {
            workspace_generation,
            state,
            schema_version,
            extractor_version,
            last_reconciled_at: meta.get("last_reconciled_at").cloned(),
            last_reconciled_inventory_started_at: None,
            updated_at: Utc::now().to_rfc3339(),
        }))
    }

    fn remove_database_family_strict(&self) -> Result<()> {
        for path in [self.database_path(), self.wal_path(), self.shm_path()] {
            remove_file_strict(&path)?;
        }
        Ok(())
    }

    fn remove_orphaned_temps(&self) -> Result<()> {
        if !self.workspace_dir.exists() {
            return Ok(());
        }
        for entry in fs::read_dir(&self.workspace_dir)? {
            let entry = entry?;
            let name = entry.file_name();
            if name.to_string_lossy().ends_with(".tmp") {
                remove_file_strict(&entry.path())?;
            }
        }
        Ok(())
    }
}

fn remove_file_strict(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err).with_context(|| format!("remove {}", path.display())),
    }
}

// ---------------------------------------------------------------------------
// SQLite Schema, Helpers & Upserts
// ---------------------------------------------------------------------------

const MEMORY_SCHEMA_SQL: &str = "
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sources (
    source_type TEXT NOT NULL,
    source_id TEXT NOT NULL,
    revision_hash TEXT NOT NULL,
    source_updated_at REAL NOT NULL,
    started_at REAL,
    ended_at REAL,
    title TEXT NOT NULL,
    app_name TEXT,
    extraction_status TEXT NOT NULL,
    extractor_version INT NOT NULL,
    PRIMARY KEY(source_type, source_id)
);

CREATE INDEX IF NOT EXISTS idx_sources_extractor_version ON sources(extractor_version);

CREATE TABLE IF NOT EXISTS chunks (
    chunk_id INTEGER PRIMARY KEY,
    source_type TEXT NOT NULL,
    source_id TEXT NOT NULL,
    revision_hash TEXT NOT NULL,
    field_variant TEXT NOT NULL,
    chunk_index INT NOT NULL,
    byte_start INT NOT NULL,
    byte_end INT NOT NULL,
    speaker_key TEXT,
    speaker_label TEXT,
    timestamp_sec REAL,
    text TEXT NOT NULL,
    UNIQUE(source_type, source_id, revision_hash, field_variant, chunk_index),
    FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_chunks_source ON chunks(source_type, source_id);

CREATE TABLE IF NOT EXISTS source_mentions (
    mention_id INTEGER PRIMARY KEY,
    source_type TEXT NOT NULL,
    source_id TEXT NOT NULL,
    revision_hash TEXT NOT NULL,
    entity_kind TEXT NOT NULL,
    raw_key TEXT NOT NULL,
    key_origin TEXT NOT NULL,
    display_name TEXT NOT NULL,
    email TEXT,
    domain TEXT,
    role TEXT NOT NULL,
    byte_start INT,
    byte_end INT,
    timestamp_sec REAL,
    resolved_entity_id TEXT,
    FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_source_mentions_source ON source_mentions(source_type, source_id);
CREATE INDEX IF NOT EXISTS idx_source_mentions_raw_key ON source_mentions(raw_key);
CREATE INDEX IF NOT EXISTS idx_source_mentions_resolved_entity ON source_mentions(resolved_entity_id);
CREATE INDEX IF NOT EXISTS idx_source_mentions_resolved_entity_source ON source_mentions(resolved_entity_id, source_type, source_id);

CREATE TABLE IF NOT EXISTS claim_observations (
    obs_id INTEGER PRIMARY KEY,
    source_type TEXT NOT NULL,
    source_id TEXT NOT NULL,
    revision_hash TEXT NOT NULL,
    stable_item_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    origin TEXT NOT NULL,
    text TEXT NOT NULL,
    owner_raw_key TEXT,
    owner_role TEXT NOT NULL,
    counterparty_raw_key TEXT,
    topic_raw_key TEXT,
    due_text TEXT,
    due_at REAL,
    explicit_completed INT NOT NULL,
    field_variant TEXT NOT NULL,
    byte_start INT NOT NULL,
    byte_end INT NOT NULL,
    speaker_key TEXT,
    timestamp_sec REAL,
    quote TEXT NOT NULL,
    confidence REAL NOT NULL,
    observed_at REAL NOT NULL,
    owner_entity_id TEXT,
    FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_claim_observations_source ON claim_observations(source_type, source_id);
CREATE INDEX IF NOT EXISTS idx_claim_observations_kind_status_observed ON claim_observations(kind, explicit_completed, observed_at DESC);
CREATE INDEX IF NOT EXISTS idx_claim_observations_owner ON claim_observations(owner_raw_key);
CREATE INDEX IF NOT EXISTS idx_claim_observations_owner_entity ON claim_observations(owner_entity_id);
CREATE INDEX IF NOT EXISTS idx_claim_observations_owner_entity_source ON claim_observations(owner_entity_id, source_type, source_id);

CREATE TABLE IF NOT EXISTS resolved_entities (
    entity_id TEXT PRIMARY KEY,
    entity_kind TEXT NOT NULL,
    canonical_key TEXT NOT NULL,
    display_name TEXT NOT NULL,
    email TEXT,
    domain TEXT,
    primary_key_origin TEXT NOT NULL,
    roles_json TEXT NOT NULL,
    mention_count INT NOT NULL,
    source_count INT NOT NULL,
    last_seen_at REAL
);

CREATE INDEX IF NOT EXISTS idx_resolved_entities_kind_canonical ON resolved_entities(entity_kind, canonical_key);
CREATE INDEX IF NOT EXISTS idx_resolved_entities_email ON resolved_entities(email);
CREATE INDEX IF NOT EXISTS idx_resolved_entities_domain ON resolved_entities(domain);

CREATE TABLE IF NOT EXISTS resolved_aliases (
    alias_id INTEGER PRIMARY KEY,
    entity_id TEXT NOT NULL,
    entity_kind TEXT NOT NULL,
    raw_key TEXT NOT NULL,
    alias_text TEXT NOT NULL,
    alias_normalized TEXT NOT NULL,
    key_origin TEXT NOT NULL,
    email TEXT,
    domain TEXT,
    mention_count INT NOT NULL,
    source_count INT NOT NULL,
    last_seen_at REAL,
    FOREIGN KEY(entity_id) REFERENCES resolved_entities(entity_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_resolved_aliases_entity_id ON resolved_aliases(entity_id);
CREATE INDEX IF NOT EXISTS idx_resolved_aliases_normalized ON resolved_aliases(alias_normalized);
CREATE INDEX IF NOT EXISTS idx_resolved_aliases_raw_key ON resolved_aliases(raw_key);

CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
    text,
    speaker_label,
    content='chunks',
    content_rowid='chunk_id',
    tokenize='porter unicode61'
);

CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
    INSERT INTO chunks_fts(rowid, text, speaker_label)
    VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
END;

CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
    INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
    VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
END;

CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
    INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
    VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
    INSERT INTO chunks_fts(rowid, text, speaker_label)
    VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
END;
";

fn open_readwrite_sqlite(db_path: &Path) -> Result<Connection> {
    if let Some(parent) = db_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let mut conn = Connection::open(db_path)
        .with_context(|| format!("open memory sqlite {}", db_path.display()))?;
    conn.busy_timeout(Duration::from_millis(5000))?;
    conn.execute_batch(
        "PRAGMA foreign_keys = ON;
         PRAGMA journal_mode = WAL;
         PRAGMA synchronous = NORMAL;",
    )?;
    validate_existing_schema_version(&conn)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute_batch(MEMORY_SCHEMA_SQL)?;
    tx.execute_batch("INSERT INTO chunks_fts(chunks_fts, rank) VALUES('integrity-check', 1);")?;
    tx.commit()?;
    Ok(conn)
}

fn open_readonly_sqlite(db_path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("open memory sqlite read-only {}", db_path.display()))?;
    conn.busy_timeout(Duration::from_millis(5000))?;
    conn.execute_batch("PRAGMA query_only = ON;")?;
    validate_existing_schema_version(&conn)?;
    Ok(conn)
}

fn validate_existing_schema_version(conn: &Connection) -> Result<()> {
    let has_meta: Option<String> = conn
        .query_row(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'meta';",
            [],
            |r| r.get(0),
        )
        .optional()?;
    if has_meta.is_none() {
        return Ok(());
    }
    let raw: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'schema_version';",
            [],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(ver) = raw.and_then(|s| s.parse::<i32>().ok()) {
        if ver > MEMORY_SCHEMA_VERSION {
            return Err(anyhow!(
                "Memory index schema version {ver} is newer than supported version {MEMORY_SCHEMA_VERSION}."
            ));
        }
    }
    Ok(())
}

fn read_all_meta(conn: &Connection) -> Result<HashMap<String, String>> {
    let mut stmt = conn.prepare("SELECT key, value FROM meta;")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    let mut out = HashMap::new();
    for row in rows {
        let (k, v) = row?;
        out.insert(k, v);
    }
    Ok(out)
}

fn write_meta_value(conn: &Connection, key: &str, value: &str) -> Result<()> {
    conn.execute(
        "INSERT INTO meta(key, value) VALUES(?1, ?2) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
        params![key, value],
    )?;
    Ok(())
}

fn has_legacy_extractor_sources(conn: &Connection) -> Result<bool> {
    let exists: i64 = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sources WHERE extractor_version < ?1);",
        params![MEMORY_EXTRACTOR_VERSION],
        |r| r.get(0),
    )?;
    Ok(exists != 0)
}

fn has_any_sources(conn: &Connection) -> Result<bool> {
    let exists: i64 = conn.query_row("SELECT EXISTS(SELECT 1 FROM sources);", [], |r| r.get(0))?;
    Ok(exists != 0)
}

fn upsert_source_unlocked(conn: &Connection, payload: &IndexedSourcePayload) -> Result<bool> {
    let st = payload.source_type.as_str();
    let existing: Option<(String, i32)> = conn
        .query_row(
            "SELECT revision_hash, extractor_version FROM sources WHERE source_type = ?1 AND source_id = ?2;",
            params![st, payload.source_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;

    if let Some((ref hash, ext)) = existing {
        if hash == &payload.revision_hash && ext == payload.extractor_version {
            return Ok(false);
        }
        conn.execute(
            "DELETE FROM sources WHERE source_type = ?1 AND source_id = ?2;",
            params![st, payload.source_id],
        )?;
    }

    conn.execute(
        "INSERT INTO sources(
            source_type, source_id, revision_hash, source_updated_at,
            started_at, ended_at, title, app_name, extraction_status, extractor_version
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);",
        params![
            st,
            payload.source_id,
            payload.revision_hash,
            payload.source_updated_at,
            payload.started_at,
            payload.ended_at,
            payload.title,
            payload.app_name,
            payload.extraction_status,
            payload.extractor_version,
        ],
    )?;

    {
        let mut stmt = conn.prepare(
            "INSERT INTO chunks(
                source_type, source_id, revision_hash, field_variant, chunk_index,
                byte_start, byte_end, speaker_key, speaker_label, timestamp_sec, text
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);",
        )?;
        for chunk in &payload.chunks {
            stmt.execute(params![
                st,
                payload.source_id,
                payload.revision_hash,
                chunk.field_variant,
                chunk.chunk_index as i64,
                chunk.byte_start as i64,
                chunk.byte_end as i64,
                chunk.speaker_key,
                chunk.speaker_label,
                chunk.timestamp_sec,
                chunk.text,
            ])?;
        }
    }

    {
        let mut stmt = conn.prepare(
            "INSERT INTO source_mentions(
                source_type, source_id, revision_hash, entity_kind, raw_key,
                key_origin, display_name, email, domain, role,
                byte_start, byte_end, timestamp_sec
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);",
        )?;
        for mention in &payload.mentions {
            stmt.execute(params![
                st,
                payload.source_id,
                payload.revision_hash,
                mention.entity_kind,
                mention.raw_key,
                mention.key_origin,
                mention.display_name,
                mention.email,
                mention.domain,
                mention.role,
                mention.byte_start.map(|v| v as i64),
                mention.byte_end.map(|v| v as i64),
                mention.timestamp_sec,
            ])?;
        }
    }

    {
        let mut stmt = conn.prepare(
            "INSERT INTO claim_observations(
                source_type, source_id, revision_hash, stable_item_id, kind, origin,
                text, owner_raw_key, owner_role, counterparty_raw_key, topic_raw_key,
                due_text, due_at, explicit_completed, field_variant,
                byte_start, byte_end, speaker_key, timestamp_sec, quote,
                confidence, observed_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22);",
        )?;
        for claim in &payload.claims {
            stmt.execute(params![
                st,
                payload.source_id,
                payload.revision_hash,
                claim.stable_item_id,
                claim.kind,
                claim.origin,
                claim.text,
                claim.owner_raw_key,
                claim.owner_role,
                claim.counterparty_raw_key,
                claim.topic_raw_key,
                claim.due_text,
                claim.due_at,
                if claim.explicit_completed { 1i64 } else { 0i64 },
                claim.field_variant,
                claim.byte_start as i64,
                claim.byte_end as i64,
                claim.speaker_key,
                claim.timestamp_sec,
                claim.quote,
                claim.confidence,
                claim.observed_at,
            ])?;
        }
    }

    Ok(true)
}

fn collect_all_payloads(store: &DataStore) -> Result<Vec<IndexedSourcePayload>> {
    let meetings = store.list_meetings(None)?;
    let dictations = store.list_dictations(None)?;
    let memos = store.list_memos(None)?;

    let mut payloads = Vec::with_capacity(meetings.len() + dictations.len() + memos.len());
    for meeting in &meetings {
        if let Some(payload) = build_meeting_payload(meeting) {
            payloads.push(payload);
        }
    }
    for dictation in &dictations {
        payloads.push(build_dictation_payload(dictation));
    }
    for memo in &memos {
        payloads.push(build_memo_payload(memo));
    }
    Ok(payloads)
}

// ---------------------------------------------------------------------------
// Status & Drift Helpers
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClaimStatus {
    Open,
    Drifting,
    Completed,
}

/// Evaluates commitment status relative to `now_sec` (Unix epoch seconds).
pub fn compute_claim_status(
    explicit_completed: bool,
    due_at: Option<f64>,
    observed_at: f64,
    now_sec: f64,
) -> ClaimStatus {
    if explicit_completed {
        return ClaimStatus::Completed;
    }
    if let Some(due) = due_at {
        if due < now_sec {
            return ClaimStatus::Drifting;
        }
    }
    if now_sec - observed_at > MEMORY_DRIFT_THRESHOLD_SECONDS {
        return ClaimStatus::Drifting;
    }
    ClaimStatus::Open
}

fn detect_coverage_mode(statuses: &HashSet<String>) -> String {
    if statuses.is_empty() || (statuses.len() == 1 && statuses.contains("deterministic")) {
        COVERAGE_MODE_DETERMINISTIC_ONLY.to_string()
    } else if statuses.len() == 1 && statuses.contains("enriched") {
        COVERAGE_MODE_ENRICHED.to_string()
    } else {
        COVERAGE_MODE_MIXED.to_string()
    }
}

fn non_ready_status(
    state: MemoryIndexState,
    workspace_generation: u64,
    schema_version: i32,
    extractor_version: i32,
    last_reconciled_at: Option<String>,
    dismissed_commitment_count: usize,
    message: String,
) -> MemoryStatusDTO {
    MemoryStatusDTO {
        state: state.as_str().to_string(),
        workspace_generation,
        schema_version,
        extractor_version,
        counts_by_source_type: MemorySourceCountsDTO {
            meeting: 0,
            dictation: 0,
            memo: 0,
            total: 0,
        },
        chunk_count: 0,
        mention_count: 0,
        claim_counts: MemoryClaimCountsDTO {
            total: 0,
            open: 0,
            drifting: 0,
            completed: 0,
        },
        last_reconciled_at,
        coverage_mode: COVERAGE_MODE_DETERMINISTIC_ONLY.to_string(),
        dismissed_commitment_count,
        message: Some(message),
    }
}

fn non_ready_message(state: MemoryIndexState) -> &'static str {
    match state {
        MemoryIndexState::Paused => {
            "Unified memory index is paused. Resume or rebuild it in Privacy settings."
        }
        MemoryIndexState::Rebuilding => {
            "Unified memory index is currently rebuilding. Try again shortly."
        }
        MemoryIndexState::Clearing => "Unified memory index is being cleared.",
        MemoryIndexState::Unavailable => "Unified memory index is unavailable.",
        MemoryIndexState::Stale => {
            "Unified memory index is stale and requires reconciliation or rebuild."
        }
        MemoryIndexState::Ready => "",
    }
}

// ---------------------------------------------------------------------------
// Deterministic Projection (`MemorySourceSnapshot.swift` parity)
// ---------------------------------------------------------------------------

/// Projects a finalized meeting into deterministic chunks, mentions, and claims.
/// Returns `None` for active in-progress captures (`active_jsonl_path` non-empty).
pub fn build_meeting_payload(meeting: &MeetingRecord) -> Option<IndexedSourcePayload> {
    if let Some(active) = meeting.active_jsonl_path.as_deref() {
        if !active.trim().is_empty() {
            return None;
        }
    }

    let source_id = normalize_source_id(&meeting.id);
    let (transcript_kind, transcript_content) = active_meeting_transcript(meeting);
    let started_sec = parse_timestamp_to_unix_sec(&meeting.started_at).unwrap_or(0.0);
    let ended_sec = meeting
        .ended_at
        .as_deref()
        .and_then(parse_timestamp_to_unix_sec);
    let observed_at = ended_sec.unwrap_or(started_sec);

    let rev_hash = meeting_revision_hash(meeting, &source_id, started_sec, transcript_kind, transcript_content);

    let mut chunks = Vec::new();
    let mut mentions = Vec::new();
    let mut claims = Vec::new();

    if !meeting.title.trim().is_empty() {
        chunks.push(MemoryIndexedChunk {
            field_variant: "title".to_string(),
            chunk_index: 0,
            byte_start: 0,
            byte_end: meeting.title.len(),
            speaker_key: None,
            speaker_label: None,
            timestamp_sec: None,
            text: meeting.title.clone(),
        });
    }

    let mut speaker_keys_by_norm_alias: HashMap<String, HashSet<String>> = HashMap::new();
    for (raw_key, raw_label) in &meeting.speaker_aliases {
        let norm_key = raw_key.trim().to_ascii_lowercase();
        let norm_label = normalize_name(raw_label);
        if !norm_key.is_empty() && !norm_label.is_empty() {
            speaker_keys_by_norm_alias
                .entry(norm_label)
                .or_default()
                .insert(norm_key);
        }
    }
    let duplicate_alias_labels: HashSet<String> = speaker_keys_by_norm_alias
        .into_iter()
        .filter_map(|(label, keys)| (keys.len() >= 2).then_some(label))
        .collect();

    if let Some(content) = transcript_content {
        if !content.is_empty() {
            let utterances = parse_transcript_utterances_with_byte_spans(
                content,
                &meeting.speaker_aliases,
            );
            let mut chunk_idx = 0usize;
            let mut seen_speakers = HashSet::new();
            for utt in utterances {
                let spans = split_utf8_spans(
                    content,
                    utt.byte_start,
                    utt.byte_end,
                    MEMORY_MAX_CHUNK_BYTES,
                );
                for span in spans {
                    chunks.push(MemoryIndexedChunk {
                        field_variant: "transcript".to_string(),
                        chunk_index: chunk_idx,
                        byte_start: span.byte_start,
                        byte_end: span.byte_end,
                        speaker_key: Some(utt.speaker_key.clone()),
                        speaker_label: Some(utt.speaker_label.clone()),
                        timestamp_sec: utt.timestamp_sec,
                        text: span.text,
                    });
                    chunk_idx += 1;
                }
                if utt.speaker_key != "transcript" && seen_speakers.insert(utt.speaker_key.clone()) {
                    let norm_label = normalize_name(&utt.speaker_label);
                    let key_origin = if utt.speaker_key == "you" {
                        "self"
                    } else if duplicate_alias_labels.contains(&norm_label) {
                        "ambiguous_speaker_name"
                    } else if meeting.speaker_aliases.contains_key(&utt.speaker_key) {
                        "extracted_name"
                    } else {
                        "speaker_key"
                    };
                    mentions.push(MemorySourceMention {
                        entity_kind: "person".to_string(),
                        raw_key: utt.speaker_key,
                        key_origin: key_origin.to_string(),
                        display_name: utt.speaker_label,
                        email: None,
                        domain: None,
                        role: "speaker".to_string(),
                        byte_start: Some(utt.byte_start),
                        byte_end: Some(utt.byte_end),
                        timestamp_sec: utt.timestamp_sec,
                    });
                }
            }
        }
    }

    append_note_chunks(
        &mut chunks,
        "user_notes",
        meeting.user_notes.as_deref(),
    );
    append_note_chunks(
        &mut chunks,
        "post_meeting_notes",
        meeting.post_meeting_notes.as_deref(),
    );

    let mut seen_attendee_keys = HashSet::new();
    let mut seen_domains = HashSet::new();
    let mut email_by_lower_name = HashMap::new();

    for person in &meeting.people {
        if let Some(email) = person
            .email
            .as_deref()
            .map(|e| e.trim().to_ascii_lowercase())
            .filter(|e| !e.is_empty())
        {
            let raw_key = format!("email:{email}");
            let domain = person.domain();
            if seen_attendee_keys.insert(raw_key.clone()) {
                mentions.push(MemorySourceMention {
                    entity_kind: "person".to_string(),
                    raw_key,
                    key_origin: "email".to_string(),
                    display_name: person.display_name(),
                    email: Some(email.clone()),
                    domain: domain.clone(),
                    role: "attendee".to_string(),
                    byte_start: None,
                    byte_end: None,
                    timestamp_sec: None,
                });
            }
            if let Some(name) = person
                .name
                .as_deref()
                .map(|n| n.trim().to_ascii_lowercase())
                .filter(|n| !n.is_empty())
            {
                email_by_lower_name.insert(name, email);
            }
            if let Some(dom) = domain {
                if seen_domains.insert(dom.clone()) {
                    mentions.push(domain_mention(dom, "attendee"));
                }
            }
        } else if let Some(name) = person
            .name
            .as_deref()
            .map(str::trim)
            .filter(|n| !n.is_empty())
        {
            let raw_key = format!("name:{}", name.to_ascii_lowercase());
            if seen_attendee_keys.insert(raw_key.clone()) {
                mentions.push(MemorySourceMention {
                    entity_kind: "person".to_string(),
                    raw_key,
                    key_origin: "calendar_name".to_string(),
                    display_name: name.to_string(),
                    email: None,
                    domain: None,
                    role: "attendee".to_string(),
                    byte_start: None,
                    byte_end: None,
                    timestamp_sec: None,
                });
            }
        }
    }

    if let Some(org) = meeting
        .organizer
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let lower_org = org.to_ascii_lowercase();
        if lower_org.contains('@') {
            let raw_key = format!("email:{lower_org}");
            let domain = lower_org
                .rsplit_once('@')
                .map(|(_, d)| d.to_string())
                .filter(|d| !d.is_empty());
            if seen_attendee_keys.insert(raw_key.clone()) {
                mentions.push(MemorySourceMention {
                    entity_kind: "person".to_string(),
                    raw_key,
                    key_origin: "email".to_string(),
                    display_name: org.to_string(),
                    email: Some(lower_org),
                    domain: domain.clone(),
                    role: "attendee".to_string(),
                    byte_start: None,
                    byte_end: None,
                    timestamp_sec: None,
                });
                if let Some(dom) = domain {
                    if seen_domains.insert(dom.clone()) {
                        mentions.push(domain_mention(dom, "attendee"));
                    }
                }
            }
        } else if !email_by_lower_name.contains_key(&lower_org) {
            let raw_key = format!("name:{lower_org}");
            if seen_attendee_keys.insert(raw_key.clone()) {
                mentions.push(MemorySourceMention {
                    entity_kind: "person".to_string(),
                    raw_key,
                    key_origin: "calendar_name".to_string(),
                    display_name: org.to_string(),
                    email: None,
                    domain: None,
                    role: "attendee".to_string(),
                    byte_start: None,
                    byte_end: None,
                    timestamp_sec: None,
                });
            }
        }
    }

    let extracted_topics = extract_deterministic_topics(
        Some(&meeting.title),
        &[
            &meeting.title,
            meeting.user_notes.as_deref().unwrap_or(""),
            meeting.post_meeting_notes.as_deref().unwrap_or(""),
        ],
        5,
    );
    let primary_topic_raw_key = extracted_topics.first().map(|(k, _)| k.clone());
    for (raw_key, display_name) in extracted_topics {
        mentions.push(topic_mention(raw_key, display_name));
    }

    let mut action_byte_offset = 0usize;
    for (idx, item) in meeting.action_items.iter().enumerate() {
        let len = item.text.len();
        let byte_start = action_byte_offset;
        let byte_end = action_byte_offset + len;
        action_byte_offset = byte_end + 1;

        if item.text.trim().is_empty() {
            continue;
        }
        chunks.push(MemoryIndexedChunk {
            field_variant: "action_item".to_string(),
            chunk_index: idx,
            byte_start,
            byte_end,
            speaker_key: None,
            speaker_label: item.owner.clone(),
            timestamp_sec: item.seconds,
            text: item.text.clone(),
        });

        let (owner_role, owner_raw_key) =
            resolve_action_item_owner(item.owner.as_deref(), &email_by_lower_name);
        if let Some(email_addr) = owner_raw_key.strip_prefix("email:") {
            if let Some((_, dom)) = email_addr.rsplit_once('@') {
                if !dom.is_empty() && seen_domains.insert(dom.to_string()) {
                    mentions.push(domain_mention(dom.to_string(), "action_owner"));
                }
            }
        }

        let stable_item_id = match item
            .id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(aid) => format!("meeting:{source_id}:action:{}", aid.to_ascii_lowercase()),
            None => format!("meeting:{source_id}:action:idx-{idx}"),
        };
        let due_text = item
            .due
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let due_at = parse_due_date(due_text.as_deref());

        claims.push(MemoryClaimObservation {
            stable_item_id,
            kind: "commitment".to_string(),
            origin: "meeting_action_item".to_string(),
            text: item.text.clone(),
            owner_raw_key: Some(owner_raw_key),
            owner_role: owner_role.to_string(),
            counterparty_raw_key: None,
            topic_raw_key: primary_topic_raw_key.clone(),
            due_text,
            due_at,
            explicit_completed: item.done,
            field_variant: "action_item".to_string(),
            byte_start,
            byte_end,
            speaker_key: None,
            timestamp_sec: item.seconds,
            quote: item.text.clone(),
            confidence: 1.0,
            observed_at,
        });
    }

    Some(IndexedSourcePayload {
        source_type: MemorySourceType::Meeting,
        source_id,
        revision_hash: rev_hash,
        source_updated_at: observed_at,
        started_at: Some(started_sec),
        ended_at: ended_sec,
        title: meeting.title.clone(),
        app_name: meeting
            .app_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from),
        extraction_status: "deterministic".to_string(),
        extractor_version: MEMORY_EXTRACTOR_VERSION,
        chunks,
        mentions,
        claims,
    })
}

/// Projects a dictation using ONLY allowlisted fields (`text`, `app_name`, `bundle_id`, `created_at`).
/// Never inspects `context_json` (`windowTitle`, `url`) or `url`.
pub fn build_dictation_payload(dictation: &DictationRecord) -> IndexedSourcePayload {
    let source_id = normalize_source_id(&dictation.id);
    let created_sec = parse_timestamp_to_unix_sec(&dictation.created_at).unwrap_or(0.0);
    let app_name = dictation
        .app_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    let bundle_id = dictation
        .bundle_id
        .as_deref()
        .map(str::trim)
        .unwrap_or("");

    let rev_hash = dictation_revision_hash(
        &source_id,
        &dictation.text,
        app_name.as_deref().unwrap_or(""),
        bundle_id,
        created_sec,
    );

    let mut chunks = Vec::new();
    if !dictation.text.trim().is_empty() {
        for (idx, span) in
            split_utf8_spans(&dictation.text, 0, dictation.text.len(), MEMORY_MAX_CHUNK_BYTES)
                .into_iter()
                .enumerate()
        {
            chunks.push(MemoryIndexedChunk {
                field_variant: "dictation_text".to_string(),
                chunk_index: idx,
                byte_start: span.byte_start,
                byte_end: span.byte_end,
                speaker_key: Some("you".to_string()),
                speaker_label: Some("You".to_string()),
                timestamp_sec: None,
                text: span.text,
            });
        }
    }

    let mentions = extract_deterministic_topics(None, &[&dictation.text], 5)
        .into_iter()
        .map(|(k, d)| topic_mention(k, d))
        .collect();

    let preview_title = match &app_name {
        Some(app) => format!("Dictation ({app})"),
        None => "Dictation".to_string(),
    };

    IndexedSourcePayload {
        source_type: MemorySourceType::Dictation,
        source_id,
        revision_hash: rev_hash,
        source_updated_at: created_sec,
        started_at: Some(created_sec),
        ended_at: Some(created_sec),
        title: preview_title,
        app_name,
        extraction_status: "deterministic".to_string(),
        extractor_version: MEMORY_EXTRACTOR_VERSION,
        chunks,
        mentions,
        claims: Vec::new(),
    }
}

/// Projects a voice memo into deterministic chunks and topic mentions.
pub fn build_memo_payload(memo: &MemoRecord) -> IndexedSourcePayload {
    let source_id = normalize_source_id(&memo.id);
    let created_sec = parse_timestamp_to_unix_sec(&memo.created_at).unwrap_or(0.0);
    let rev_hash = memo_revision_hash(&source_id, &memo.title, &memo.text, created_sec);

    let mut chunks = Vec::new();
    if !memo.title.trim().is_empty() {
        chunks.push(MemoryIndexedChunk {
            field_variant: "title".to_string(),
            chunk_index: 0,
            byte_start: 0,
            byte_end: memo.title.len(),
            speaker_key: None,
            speaker_label: None,
            timestamp_sec: None,
            text: memo.title.clone(),
        });
    }
    if !memo.text.trim().is_empty() {
        for (idx, span) in
            split_utf8_spans(&memo.text, 0, memo.text.len(), MEMORY_MAX_CHUNK_BYTES)
                .into_iter()
                .enumerate()
        {
            chunks.push(MemoryIndexedChunk {
                field_variant: "memo_text".to_string(),
                chunk_index: idx,
                byte_start: span.byte_start,
                byte_end: span.byte_end,
                speaker_key: Some("you".to_string()),
                speaker_label: Some("You".to_string()),
                timestamp_sec: None,
                text: span.text,
            });
        }
    }

    let title_opt = (!memo.title.trim().is_empty()).then_some(memo.title.as_str());
    let mentions = extract_deterministic_topics(title_opt, &[&memo.title, &memo.text], 5)
        .into_iter()
        .map(|(k, d)| topic_mention(k, d))
        .collect();

    let display_title = if memo.title.trim().is_empty() {
        memo.text.chars().take(50).collect()
    } else {
        memo.title.clone()
    };

    IndexedSourcePayload {
        source_type: MemorySourceType::Memo,
        source_id,
        revision_hash: rev_hash,
        source_updated_at: created_sec,
        started_at: Some(created_sec),
        ended_at: Some(created_sec),
        title: display_title,
        app_name: None,
        extraction_status: "deterministic".to_string(),
        extractor_version: MEMORY_EXTRACTOR_VERSION,
        chunks,
        mentions,
        claims: Vec::new(),
    }
}

fn active_meeting_transcript(meeting: &MeetingRecord) -> (&'static str, Option<&str>) {
    if let Some(refined) = meeting.refined_transcript_md.as_deref() {
        if !refined.trim().is_empty() {
            return ("refined", Some(refined));
        }
    }
    if let Some(orig) = meeting.transcript_md.as_deref() {
        if !orig.trim().is_empty() {
            return ("original", Some(orig));
        }
    }
    ("none", None)
}

fn append_note_chunks(
    chunks: &mut Vec<MemoryIndexedChunk>,
    field_variant: &str,
    raw: Option<&str>,
) {
    let Some(text) = raw else { return };
    if text.trim().is_empty() {
        return;
    }
    for (idx, span) in split_utf8_spans(text, 0, text.len(), MEMORY_MAX_CHUNK_BYTES)
        .into_iter()
        .enumerate()
    {
        chunks.push(MemoryIndexedChunk {
            field_variant: field_variant.to_string(),
            chunk_index: idx,
            byte_start: span.byte_start,
            byte_end: span.byte_end,
            speaker_key: None,
            speaker_label: None,
            timestamp_sec: None,
            text: span.text,
        });
    }
}

fn domain_mention(domain: String, role: &str) -> MemorySourceMention {
    MemorySourceMention {
        entity_kind: "domain".to_string(),
        raw_key: format!("domain:{domain}"),
        key_origin: "domain".to_string(),
        display_name: domain.clone(),
        email: None,
        domain: Some(domain),
        role: role.to_string(),
        byte_start: None,
        byte_end: None,
        timestamp_sec: None,
    }
}

fn topic_mention(raw_key: String, display_name: String) -> MemorySourceMention {
    MemorySourceMention {
        entity_kind: "topic".to_string(),
        raw_key,
        key_origin: "topic_label".to_string(),
        display_name,
        email: None,
        domain: None,
        role: "topic".to_string(),
        byte_start: None,
        byte_end: None,
        timestamp_sec: None,
    }
}

fn resolve_action_item_owner(
    raw_owner: Option<&str>,
    email_by_lower_name: &HashMap<String, String>,
) -> (&'static str, String) {
    let Some(trimmed) = raw_owner.map(str::trim).filter(|s| !s.is_empty()) else {
        return ("me", "self".to_string());
    };
    let lower = trimmed.to_ascii_lowercase();
    if matches!(lower.as_str(), "you" | "me" | "self" | "i") {
        return ("me", "self".to_string());
    }
    if matches!(lower.as_str(), "unknown" | "unassigned" | "tbd") {
        return ("other", "unknown".to_string());
    }
    if lower.contains('@') {
        return ("other", format!("email:{lower}"));
    }
    if let Some(email) = email_by_lower_name.get(&lower) {
        return ("other", format!("email:{email}"));
    }
    ("other", format!("name:{lower}"))
}

// ---------------------------------------------------------------------------
// Transcript Parsing & UTF-8 Chunk Splitting
// ---------------------------------------------------------------------------

/// Parses transcript utterances preserving exact UTF-8 byte offsets into `content`.
pub fn parse_transcript_utterances_with_byte_spans(
    content: &str,
    speaker_aliases: &HashMap<String, String>,
) -> Vec<TranscriptUtteranceSpan> {
    let lines = scan_line_byte_ranges(content);
    let has_transcript_heading = lines
        .iter()
        .any(|&(s, e)| content[s..e].starts_with("## Transcript"));
    let mut in_transcript = !has_transcript_heading;

    let mut results = Vec::new();
    let mut current_key = String::new();
    let mut current_label = String::new();
    let mut current_ts: Option<f64> = None;
    let mut span_start: Option<usize> = None;
    let mut span_end: Option<usize> = None;
    let mut unattributed_start: Option<usize> = None;
    let mut unattributed_end: Option<usize> = None;

    let flush = |key: &str,
                 label: &str,
                 ts: Option<f64>,
                 start: &mut Option<usize>,
                 end: &mut Option<usize>,
                 out: &mut Vec<TranscriptUtteranceSpan>| {
        if let (Some(lo), Some(hi)) = (*start, *end) {
            if !key.is_empty() && lo < hi {
                out.push(TranscriptUtteranceSpan {
                    speaker_key: key.to_string(),
                    speaker_label: label.to_string(),
                    timestamp_sec: ts,
                    byte_start: lo,
                    byte_end: hi,
                    text: content[lo..hi].to_string(),
                });
            }
        }
        *start = None;
        *end = None;
    };

    for (line_start, line_end) in lines {
        let line = &content[line_start..line_end];
        if line.starts_with("## Transcript") {
            in_transcript = true;
            continue;
        }
        if in_transcript && line.starts_with("## ") {
            flush(
                &current_key,
                &current_label,
                current_ts,
                &mut span_start,
                &mut span_end,
                &mut results,
            );
            break;
        }
        if !in_transcript {
            continue;
        }

        if let Some((key, label, ts)) = parse_transcript_header_line(line, speaker_aliases) {
            flush(
                &current_key,
                &current_label,
                current_ts,
                &mut span_start,
                &mut span_end,
                &mut results,
            );
            current_key = key;
            current_label = label;
            current_ts = ts;
        } else if let Some((lo, hi)) = trim_ascii_whitespace_range(content, line_start, line_end) {
            if current_key.is_empty() {
                if unattributed_start.is_none() {
                    unattributed_start = Some(lo);
                }
                unattributed_end = Some(hi);
            } else {
                if span_start.is_none() {
                    span_start = Some(lo);
                }
                span_end = Some(hi);
            }
        }
    }

    flush(
        &current_key,
        &current_label,
        current_ts,
        &mut span_start,
        &mut span_end,
        &mut results,
    );

    if results.is_empty() {
        if let (Some(lo), Some(hi)) = (unattributed_start, unattributed_end) {
            if lo < hi {
                results.push(TranscriptUtteranceSpan {
                    speaker_key: "transcript".to_string(),
                    speaker_label: "Transcript".to_string(),
                    timestamp_sec: None,
                    byte_start: lo,
                    byte_end: hi,
                    text: content[lo..hi].to_string(),
                });
            }
        }
    }

    results
}

fn parse_transcript_header_line(
    line: &str,
    speaker_aliases: &HashMap<String, String>,
) -> Option<(String, String, Option<f64>)> {
    let rest = line.strip_prefix("**")?;
    let end_bold = rest.find("**")?;
    let raw_label = rest[..end_bold].trim();
    if raw_label.is_empty() {
        return None;
    }
    let after = &rest[end_bold + 2..];
    let ts_str = extract_delimited(after, '(', ')')
        .or_else(|| extract_delimited(after, '[', ']'))?;
    let ts_secs = parse_clock_timestamp(ts_str)?;

    let explicit_key = extract_explicit_speaker_key(line);
    let speaker_key = explicit_key
        .or_else(|| resolve_storage_key_from_aliases(raw_label, speaker_aliases))
        .unwrap_or_else(|| format!("named:{}", raw_label.to_ascii_lowercase()));
    let speaker_label = speaker_aliases
        .get(&speaker_key)
        .cloned()
        .unwrap_or_else(|| raw_label.to_string());
    Some((speaker_key, speaker_label, Some(ts_secs)))
}

fn extract_delimited(s: &str, open: char, close: char) -> Option<&str> {
    let start = s.find(open)? + open.len_utf8();
    let end = s[start..].find(close)? + start;
    Some(s[start..end].trim())
}

fn parse_clock_timestamp(raw: &str) -> Option<f64> {
    let parts: Vec<u64> = raw
        .trim()
        .split(':')
        .map(|p| p.trim().parse::<u64>().ok())
        .collect::<Option<Vec<_>>>()?;
    match parts.as_slice() {
        [m, s] => Some((m * 60 + s) as f64),
        [h, m, s] => Some((h * 3600 + m * 60 + s) as f64),
        _ => None,
    }
}

fn extract_explicit_speaker_key(line: &str) -> Option<String> {
    let start = line.find("<!-- speaker:")? + "<!-- speaker:".len();
    let end = line[start..].find("-->")? + start;
    let trimmed = line[start..end].trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

fn resolve_storage_key_from_aliases(
    raw_label: &str,
    aliases: &HashMap<String, String>,
) -> Option<String> {
    if raw_label.eq_ignore_ascii_case("you") || raw_label.eq_ignore_ascii_case("me") {
        return Some("you".to_string());
    }
    if aliases.contains_key(raw_label) {
        return Some(raw_label.to_string());
    }
    let norm = normalize_name(raw_label);
    let mut matched: Option<String> = None;
    for (k, v) in aliases {
        if normalize_name(v) == norm {
            match &matched {
                None => matched = Some(k.clone()),
                Some(prev) if prev != k => return None,
                Some(_) => {}
            }
        }
    }
    matched
}

/// Splits `content[start..end]` into UTF-8 char-boundary-safe spans of at most `max_bytes` bytes.
pub fn split_utf8_spans(
    content: &str,
    start: usize,
    end: usize,
    max_bytes: usize,
) -> Vec<UTF8TextSpan> {
    let len = content.len();
    let mut lo = start.min(len);
    let mut hi = end.min(len).max(lo);
    while lo < hi && !content.is_char_boundary(lo) {
        lo += 1;
    }
    while hi > lo && !content.is_char_boundary(hi) {
        hi -= 1;
    }
    if lo >= hi {
        return Vec::new();
    }

    if hi - lo <= max_bytes {
        return trim_ascii_whitespace_range(content, lo, hi)
            .map(|(a, b)| {
                vec![UTF8TextSpan {
                    byte_start: a,
                    byte_end: b,
                    text: content[a..b].to_string(),
                }]
            })
            .unwrap_or_default();
    }

    let bytes = content.as_bytes();
    let mut spans = Vec::new();
    let mut cursor = lo;
    let step_max = max_bytes.max(1);

    while cursor < hi {
        while cursor < hi && bytes[cursor].is_ascii_whitespace() {
            cursor += 1;
        }
        if cursor >= hi {
            break;
        }

        let ideal_end = (cursor + step_max).min(hi);
        let mut split_end = ideal_end;

        if ideal_end < hi {
            while split_end > cursor && !content.is_char_boundary(split_end) {
                split_end -= 1;
            }
            let search_floor = cursor + ((split_end - cursor) / 2).max(1);
            let mut candidate = split_end;
            while candidate > search_floor {
                let b = bytes[candidate - 1];
                if b == b'\n' || b == b' ' || b == b'\t' {
                    split_end = candidate;
                    break;
                }
                candidate -= 1;
            }
            if split_end <= cursor {
                split_end = cursor + 1;
                while split_end < hi && !content.is_char_boundary(split_end) {
                    split_end += 1;
                }
            }
        }

        if let Some((a, b)) = trim_ascii_whitespace_range(content, cursor, split_end) {
            spans.push(UTF8TextSpan {
                byte_start: a,
                byte_end: b,
                text: content[a..b].to_string(),
            });
        }
        cursor = split_end;
    }

    spans
}

fn scan_line_byte_ranges(content: &str) -> Vec<(usize, usize)> {
    let bytes = content.as_bytes();
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\n' {
            let end = if i > start && bytes[i - 1] == b'\r' {
                i - 1
            } else {
                i
            };
            out.push((start, end));
            start = i + 1;
        }
        i += 1;
    }
    if start <= bytes.len() {
        let end = if bytes.len() > start && bytes[bytes.len() - 1] == b'\r' {
            bytes.len() - 1
        } else {
            bytes.len()
        };
        out.push((start, end));
    }
    out
}

fn trim_ascii_whitespace_range(content: &str, start: usize, end: usize) -> Option<(usize, usize)> {
    let bytes = content.as_bytes();
    let mut lo = start;
    let mut hi = end;
    while lo < hi && bytes[lo].is_ascii_whitespace() {
        lo += 1;
    }
    while hi > lo && bytes[hi - 1].is_ascii_whitespace() {
        hi -= 1;
    }
    (lo < hi).then_some((lo, hi))
}

// ---------------------------------------------------------------------------
// Deterministic Topics & Hashing
// ---------------------------------------------------------------------------

fn try_push_topic(
    display: &str,
    max_count: usize,
    seen: &mut HashSet<String>,
    out: &mut Vec<(String, String)>,
) {
    if out.len() >= max_count {
        return;
    }
    let trimmed = display.trim();
    if trimmed.is_empty() {
        return;
    }
    let norm = normalize_topic_label(trimmed);
    if norm.chars().count() < 2 || GENERIC_TOPIC_TITLES.contains(&norm.as_str()) {
        return;
    }
    let raw_key = format!("topic:{norm}");
    if seen.insert(raw_key.clone()) {
        out.push((raw_key, trimmed.to_string()));
    }
}

fn extract_deterministic_topics(
    title: Option<&str>,
    texts: &[&str],
    max_count: usize,
) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();

    if let Some(title_raw) = title.map(str::trim).filter(|s| !s.is_empty()) {
        try_push_topic(title_raw, max_count, &mut seen, &mut out);
        for sep in [": ", " | ", " - ", " — ", " / "] {
            if title_raw.contains(sep) {
                for seg in title_raw.split(sep) {
                    let clean = seg.trim();
                    if clean.chars().count() >= 3 {
                        try_push_topic(clean, max_count, &mut seen, &mut out);
                    }
                }
            }
        }
    }

    for text in texts {
        if out.len() >= max_count {
            break;
        }
        if !text.contains('#') {
            continue;
        }
        let chars: Vec<(usize, char)> = text.char_indices().collect();
        let mut idx = 0usize;
        while idx < chars.len() && out.len() < max_count {
            if chars[idx].1 == '#' {
                let prev_is_word = idx > 0
                    && (chars[idx - 1].1.is_alphanumeric() || chars[idx - 1].1 == '_');
                if !prev_is_word {
                    let mut j = idx + 1;
                    let mut tag = String::new();
                    while j < chars.len() {
                        let ch = chars[j].1;
                        if ch.is_alphanumeric() || ch == '-' || ch == '_' {
                            tag.push(ch);
                            j += 1;
                        } else {
                            break;
                        }
                    }
                    if tag.chars().count() >= 2
                        && tag.chars().next().is_some_and(|c| c.is_alphabetic())
                    {
                        try_push_topic(&tag, max_count, &mut seen, &mut out);
                    }
                    idx = j;
                    continue;
                }
            }
            idx += 1;
        }
    }

    out
}

fn normalize_topic_label(raw: &str) -> String {
    raw.trim_matches(|c: char| c == '#' || c.is_whitespace())
        .to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn normalize_name(raw: &str) -> String {
    raw.trim()
        .to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn normalize_source_id(id: &str) -> String {
    id.trim().to_ascii_lowercase()
}

fn feed_hash(hasher: &mut Sha256, tag: &str, value: &str) {
    hasher.update(format!("{tag}:{}:", value.len()).as_bytes());
    hasher.update(value.as_bytes());
    hasher.update(b"\n");
}

fn meeting_revision_hash(
    m: &MeetingRecord,
    source_id: &str,
    started_sec: f64,
    transcript_kind: &str,
    transcript_content: Option<&str>,
) -> String {
    let mut h = Sha256::new();
    feed_hash(&mut h, "type", "meeting");
    feed_hash(&mut h, "id", source_id);
    feed_hash(&mut h, "title", &m.title);
    feed_hash(&mut h, "started_at", &format!("{started_sec:.3}"));
    feed_hash(&mut h, "organizer", m.organizer.as_deref().unwrap_or(""));

    let names: Vec<String> = m
        .people
        .iter()
        .map(|p| p.name.clone().unwrap_or_default())
        .collect();
    let emails: Vec<String> = m
        .people
        .iter()
        .map(|p| p.email.clone().unwrap_or_default())
        .collect();
    feed_hash(&mut h, "attendee_names", &names.join("\x1f"));
    feed_hash(&mut h, "attendee_emails", &emails.join("\x1f"));

    let mut alias_keys: Vec<&String> = m.speaker_aliases.keys().collect();
    alias_keys.sort();
    let aliases_joined: Vec<String> = alias_keys
        .into_iter()
        .map(|k| format!("{k}={}", m.speaker_aliases.get(k).map(String::as_str).unwrap_or("")))
        .collect();
    feed_hash(&mut h, "speaker_aliases", &aliases_joined.join("\x1f"));
    feed_hash(&mut h, "user_notes", m.user_notes.as_deref().unwrap_or(""));
    feed_hash(
        &mut h,
        "post_meeting_notes",
        m.post_meeting_notes.as_deref().unwrap_or(""),
    );

    let actions_canonical: Vec<String> = m
        .action_items
        .iter()
        .map(|a| {
            let ts = a.seconds.map(|s| format!("{s:.3}")).unwrap_or_default();
            [
                a.id.as_deref().unwrap_or("").to_ascii_lowercase(),
                a.text.clone(),
                a.owner.clone().unwrap_or_default(),
                a.due.clone().unwrap_or_default(),
                if a.done { "1".into() } else { "0".into() },
                ts,
            ]
            .join("\x1e")
        })
        .collect();
    feed_hash(&mut h, "action_items", &actions_canonical.join("\x1f"));
    feed_hash(&mut h, "transcript_kind", transcript_kind);
    feed_hash(&mut h, "transcript_bytes", transcript_content.unwrap_or(""));
    hex::encode(h.finalize())
}

fn dictation_revision_hash(
    source_id: &str,
    text: &str,
    app_name: &str,
    bundle_id: &str,
    created_sec: f64,
) -> String {
    let mut h = Sha256::new();
    feed_hash(&mut h, "type", "dictation");
    feed_hash(&mut h, "id", source_id);
    feed_hash(&mut h, "text", text);
    feed_hash(&mut h, "app_name", app_name);
    feed_hash(&mut h, "bundle_id", bundle_id);
    feed_hash(&mut h, "date", &format!("{created_sec:.3}"));
    hex::encode(h.finalize())
}

fn memo_revision_hash(source_id: &str, title: &str, text: &str, created_sec: f64) -> String {
    let mut h = Sha256::new();
    feed_hash(&mut h, "type", "memo");
    feed_hash(&mut h, "id", source_id);
    feed_hash(&mut h, "title", title);
    feed_hash(&mut h, "text", text);
    feed_hash(&mut h, "date", &format!("{created_sec:.3}"));
    hex::encode(h.finalize())
}

fn parse_timestamp_to_unix_sec(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
        return Some(datetime_to_unix_sec(dt.with_timezone(&Utc)));
    }
    if let Ok(d) = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d") {
        return d
            .and_hms_opt(0, 0, 0)
            .map(|ndt| datetime_to_unix_sec(ndt.and_utc()));
    }
    None
}

fn parse_due_date(raw: Option<&str>) -> Option<f64> {
    parse_timestamp_to_unix_sec(raw?)
}

fn datetime_to_unix_sec(dt: DateTime<Utc>) -> f64 {
    dt.timestamp_millis() as f64 / 1000.0
}

fn canonical_store_path_string(db_path: &Path) -> String {
    let canonical = match (db_path.parent(), db_path.file_name()) {
        (Some(parent), Some(name)) if !parent.as_os_str().is_empty() => {
            fs::canonicalize(parent)
                .unwrap_or_else(|_| parent.to_path_buf())
                .join(name)
        }
        _ => fs::canonicalize(db_path).unwrap_or_else(|_| db_path.to_path_buf()),
    };
    canonical.to_string_lossy().to_string()
}

fn sha256_hex_prefix(input: &str, prefix_len: usize) -> String {
    let hex = hex::encode(Sha256::digest(input.as_bytes()));
    hex.chars().take(prefix_len.max(1)).collect()
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::{ActionItem, Person};
    use chrono::Duration as ChronoDuration;
    use tempfile::TempDir;

    fn sample_meeting(id: &str, active_jsonl_path: Option<&str>, started_at: &str) -> MeetingRecord {
        MeetingRecord {
            id: id.into(),
            title: "Project Apollo: Billing Review".into(),
            started_at: started_at.into(),
            ended_at: Some(started_at.into()),
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 120.0,
            word_count: 25,
            app_name: Some("Zoom".into()),
            conferencing_url: None,
            organizer: Some("Alice Lead <alice@acme.io>".into()),
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: None,
            enhanced_notes: None,
            user_notes: Some("Discussed #roadmap milestones".into()),
            post_meeting_notes: Some("Follow up on #billing".into()),
            action_items: vec![
                ActionItem {
                    id: Some("a-open".into()),
                    text: "Send contract".into(),
                    owner: Some("You".into()),
                    due: None,
                    done: false,
                    seconds: Some(10.0),
                },
                ActionItem {
                    id: Some("a-overdue".into()),
                    text: "Submit budget".into(),
                    owner: Some("Bob".into()),
                    due: Some("2020-01-01".into()),
                    done: false,
                    seconds: Some(25.0),
                },
                ActionItem {
                    id: Some("a-done".into()),
                    text: "Book room".into(),
                    owner: None,
                    due: None,
                    done: true,
                    seconds: None,
                },
            ],
            bookmarks: Vec::new(),
            people: vec![Person {
                name: Some("Bob".into()),
                email: Some("bob@partner.org".into()),
            }],
            transcript_md: Some(
                "**You** (0:05)\nLet's review billing.\n\n**Bob** (0:20)\nSounds good, I'll submit the budget."
                    .into(),
            ),
            refined_transcript_md: None,
            speaker_aliases: HashMap::from([("you".into(), "You".into())]),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: active_jsonl_path.map(String::from),
            tags: Vec::new(),
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        }
    }

    #[test]
    fn utf8_chunk_splitting_respects_boundaries_and_max_bytes() {
        let text = format!(
            "{} 🚀 日本語テスト {}",
            "word ".repeat(220),
            "alpha ".repeat(80)
        );
        let spans = split_utf8_spans(&text, 0, text.len(), 200);
        assert!(spans.len() > 2);
        for span in &spans {
            assert!(span.text.len() <= 200, "chunk exceeded max bytes");
            assert_eq!(&text[span.byte_start..span.byte_end], span.text);
        }

        let long_emoji = "😀".repeat(10);
        let emoji_spans = split_utf8_spans(&long_emoji, 0, long_emoji.len(), 7);
        assert!(!emoji_spans.is_empty());
        for span in &emoji_spans {
            assert_eq!(&long_emoji[span.byte_start..span.byte_end], span.text);
        }
    }

    #[test]
    fn transcript_utterances_and_mentions_preserve_byte_spans() {
        let content = "## Notes\nIgnored\n\n## Transcript\n**You** (0:12)\nHello team\n\n**Alice** (1:05)\nGreat update!\n";
        let aliases = HashMap::from([("you".into(), "You".into())]);
        let spans = parse_transcript_utterances_with_byte_spans(content, &aliases);
        assert_eq!(spans.len(), 2);
        assert_eq!(spans[0].speaker_key, "you");
        assert_eq!(spans[0].timestamp_sec, Some(12.0));
        assert_eq!(&content[spans[0].byte_start..spans[0].byte_end], "Hello team");
        assert_eq!(spans[1].speaker_key, "named:alice");
        assert_eq!(spans[1].speaker_label, "Alice");
        assert_eq!(spans[1].timestamp_sec, Some(65.0));
        assert_eq!(
            &content[spans[1].byte_start..spans[1].byte_end],
            "Great update!"
        );
    }

    #[test]
    fn commitment_drift_and_dismissed_overrides_filter_accurately() {
        let tmp = TempDir::new().unwrap();
        let db_path = tmp.path().join("db").join("resonant.db");
        let store = DataStore::open(&db_path).unwrap();
        let now = Utc::now();
        let recent = (now - ChronoDuration::days(2)).to_rfc3339();
        let old = (now - ChronoDuration::days(20)).to_rfc3339();

        let mut m1 = sample_meeting("M-1", None, &recent);
        m1.action_items.push(ActionItem {
            id: Some("a-aged".into()),
            text: "Aged item".into(),
            owner: None,
            due: None,
            done: false,
            seconds: None,
        });
        store.insert_meeting(&m1).unwrap();

        let mut m2 = sample_meeting("M-2", None, &old);
        m2.action_items = vec![ActionItem {
            id: Some("a-stale".into()),
            text: "Old commitment".into(),
            owner: None,
            due: None,
            done: false,
            seconds: None,
        }];
        store.insert_meeting(&m2).unwrap();

        let manager = MemoryIndexManager::new(tmp.path(), &db_path);
        let status = manager.rebuild(&store).unwrap();
        assert_eq!(status.state, "ready");
        assert_eq!(status.counts_by_source_type.meeting, 2);
        // M-1: a-open (open), a-overdue (drifting via past due), a-done (completed), a-aged (open)
        // M-2: a-stale (drifting via >14 days old)
        assert_eq!(status.claim_counts.total, 5);
        assert_eq!(status.claim_counts.open, 2);
        assert_eq!(status.claim_counts.drifting, 2);
        assert_eq!(status.claim_counts.completed, 1);

        let mut overrides = MemoryOverrides::default();
        overrides
            .dismissed_commitment_keys
            .insert("meeting:m-1:action:a-overdue".into());
        manager.save_overrides(&overrides).unwrap();

        let after_dismiss = manager.status_at(now);
        assert_eq!(after_dismiss.dismissed_commitment_count, 1);
        assert_eq!(after_dismiss.claim_counts.drifting, 1);
        assert_eq!(after_dismiss.claim_counts.total, 4);

        // Overrides survive clear_and_pause + rebuild, and are wiped on workspace clear.
        let paused = manager.clear_and_pause().unwrap();
        assert_eq!(paused.state, "paused");
        assert_eq!(paused.dismissed_commitment_count, 1);
        assert!(manager.overrides_path().exists());

        let rebuilt = manager.rebuild(&store).unwrap();
        assert_eq!(rebuilt.dismissed_commitment_count, 1);
        assert_eq!(rebuilt.claim_counts.drifting, 1);

        manager.clear_for_workspace_wipe().unwrap();
        assert!(!manager.overrides_path().exists());
        assert!(!manager.database_path().exists());
    }

    #[test]
    fn corrupt_control_state_fails_closed_until_rebuild() {
        let tmp = TempDir::new().unwrap();
        let db_path = tmp.path().join("db").join("resonant.db");
        let store = DataStore::open(&db_path).unwrap();
        let manager = MemoryIndexManager::new(tmp.path(), &db_path);

        manager.rebuild(&store).unwrap();
        fs::write(manager.state_path(), b"{corrupt json").unwrap();

        let status = manager.status();
        assert_eq!(status.state, "unavailable");
        assert!(status.message.unwrap().contains("corrupt"));
        assert!(!manager.reconcile_if_ready(&store).unwrap());
        assert!(manager.resume(&store).is_err());

        // Explicit rebuild recovers from corrupt control state.
        let recovered = manager.rebuild(&store).unwrap();
        assert_eq!(recovered.state, "ready");
        assert!(recovered.workspace_generation >= 1);
    }

    #[test]
    fn fts5_integrity_and_search_work_on_indexed_chunks() {
        let tmp = TempDir::new().unwrap();
        let db_path = tmp.path().join("db").join("resonant.db");
        let store = DataStore::open(&db_path).unwrap();
        let now_iso = Utc::now().to_rfc3339();

        // Active capture must be excluded, finalized included.
        store
            .insert_meeting(&sample_meeting("M-ACTIVE", Some("active.jsonl"), &now_iso))
            .unwrap();
        store
            .insert_meeting(&sample_meeting("M-FINAL", None, &now_iso))
            .unwrap();
        store
            .insert_dictation(&DictationRecord {
                id: "D-1".into(),
                title: "Quantum telemetry".into(),
                text: "Quarterly telemetry review for quantum compiler".into(),
                raw_text: None,
                created_at: now_iso.clone(),
                app_name: Some("Notepad".into()),
                bundle_id: Some("notepad.exe".into()),
                url: Some("https://secret.example.com/private".into()),
                duration_seconds: 4.0,
                word_count: 6,
                folder_path: None,
                audio_path: None,
                tags: Vec::new(),
                context_json: Some(r#"{"windowTitle":"Secret Window","url":"https://secret.example.com"}"#.into()),
                mode: "dictation".into(),
                external_id: None,
            })
            .unwrap();

        let manager = MemoryIndexManager::new(tmp.path(), &db_path);
        let status = manager.rebuild(&store).unwrap();
        assert_eq!(status.counts_by_source_type.meeting, 1);
        assert_eq!(status.counts_by_source_type.dictation, 1);
        assert_eq!(status.counts_by_source_type.total, 2);

        let conn = open_readonly_sqlite(&manager.database_path()).unwrap();
        let hit_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM chunks_fts WHERE chunks_fts MATCH 'quantum';",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(hit_count, 1);

        // Sensitive context_json fields must never leak into chunks.
        let secret_hits: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM chunks_fts WHERE chunks_fts MATCH 'Secret';",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(secret_hits, 0);
    }
}
