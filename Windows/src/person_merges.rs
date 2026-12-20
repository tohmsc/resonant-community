//! Person identity normalization, alias resolution, transactional merges, and strict undo.
//!
//! Direct port of macOS `AppState+PersonMerges.swift` and `OrganizationStore` person-merge state,
//! backed by single-transaction SQLite updates in [`crate::db::DataStore`] and synchronized
//! [`crate::models::diarizer::VoiceEnrollmentManager`] voiceprint merges.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use anyhow::{Result, anyhow};
use chrono::Utc;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::app_state::AppState;
use crate::db::{
    FilingRuleRecord, Person, PersonProfileRecord, SidebarOrderRow, VoiceprintRecord,
    add_dismissed_person_link_conn, add_dismissed_person_merge_conn, delete_person_profile_conn,
    delete_voiceprint_conn, list_dismissed_person_links_conn, list_dismissed_person_merges_conn,
    list_filing_rules_conn, list_hidden_people_conn, list_meeting_autofile_meta_conn,
    list_person_profiles_conn,
    list_sidebar_order_rows_conn, list_voiceprints_conn, remove_dismissed_person_link_conn,
    remove_dismissed_person_merge_conn, replace_filing_rules_conn, replace_hidden_people_conn,
    upsert_person_profile_conn, upsert_sidebar_order_row_conn, upsert_voiceprint_conn,
};
use crate::models::diarizer::{VaultMergeUndoSnapshot, combine_embeddings};

pub fn normalized_person_key(raw: &str) -> String {
    raw.trim().to_ascii_lowercase()
}

pub fn is_email_identity(key: &str) -> bool {
    let k = key.trim().to_ascii_lowercase();
    k.contains('@') && !k.starts_with("name:")
}

pub fn person_key_variants(raw: &str) -> Vec<String> {
    let norm = normalized_person_key(raw);
    if norm.is_empty() {
        return Vec::new();
    }
    if is_email_identity(&norm) {
        return vec![norm];
    }
    let bare = norm
        .strip_prefix("name:")
        .map(str::trim)
        .unwrap_or(norm.as_str());
    if bare.is_empty() {
        Vec::new()
    } else {
        vec![bare.to_string(), format!("name:{bare}")]
    }
}

pub fn canonical_merge_pair_key(a: &str, b: &str) -> Option<String> {
    let na = normalized_person_key(a);
    let nb = normalized_person_key(b);
    if na.is_empty() || nb.is_empty() || na == nb {
        return None;
    }
    if na <= nb {
        Some(format!("{na}|{nb}"))
    } else {
        Some(format!("{nb}|{na}"))
    }
}

/// Fast lookup table from any canonical key, email, or name variant to its merged [`PersonProfileRecord`].
#[derive(Debug, Clone, Default)]
pub struct PersonAliasIndex {
    profiles: Vec<PersonProfileRecord>,
    by_variant: HashMap<String, usize>,
}

impl PersonAliasIndex {
    pub fn from_profiles(profiles: Vec<PersonProfileRecord>) -> Self {
        let mut by_variant = HashMap::new();
        for (idx, p) in profiles.iter().enumerate() {
            for var in person_key_variants(&p.canonical_key) {
                by_variant.entry(var).or_insert(idx);
            }
            for email in &p.emails {
                for var in person_key_variants(email) {
                    by_variant.entry(var).or_insert(idx);
                }
            }
            for alias in &p.alias_keys {
                for var in person_key_variants(alias) {
                    by_variant.entry(var).or_insert(idx);
                }
            }
        }
        Self {
            profiles,
            by_variant,
        }
    }

    pub fn profile_for(&self, raw_key: &str) -> Option<&PersonProfileRecord> {
        for var in person_key_variants(raw_key) {
            if let Some(&idx) = self.by_variant.get(&var) {
                return Some(&self.profiles[idx]);
            }
        }
        None
    }

    pub fn canonical_key(&self, raw_key: &str) -> String {
        if let Some(p) = self.profile_for(raw_key) {
            normalized_person_key(&p.canonical_key)
        } else {
            normalized_person_key(raw_key)
        }
    }

    pub fn canonical_person_key(&self, person: &Person) -> String {
        let primary = person.key();
        if let Some(p) = self.profile_for(&primary) {
            return normalized_person_key(&p.canonical_key);
        }
        let has_explicit_email = person
            .email
            .as_deref()
            .map(str::trim)
            .is_some_and(|e| !e.is_empty());
        if has_explicit_email {
            if let Some(ref email) = person.email {
                if let Some(p) = self.profile_for(email) {
                    return normalized_person_key(&p.canonical_key);
                }
            }
            return primary;
        }
        if let Some(ref name) = person.name {
            if let Some(p) = self.profile_for(name) {
                return normalized_person_key(&p.canonical_key);
            }
        }
        primary
    }

    pub fn all_identity_keys(&self, raw_key: &str) -> HashSet<String> {
        let mut out = HashSet::new();
        for var in person_key_variants(raw_key) {
            out.insert(var);
        }
        if let Some(p) = self.profile_for(raw_key) {
            for var in person_key_variants(&p.canonical_key) {
                out.insert(var);
            }
            for e in &p.emails {
                for var in person_key_variants(e) {
                    out.insert(var);
                }
            }
            for a in &p.alias_keys {
                for var in person_key_variants(a) {
                    out.insert(var);
                }
            }
        }
        out
    }

    pub fn matches_person(&self, query: &str, person: &Person) -> bool {
        let q_canonical = self.canonical_key(query);
        let p_canonical = self.canonical_person_key(person);
        if !q_canonical.is_empty() && q_canonical == p_canonical {
            return true;
        }
        let q_keys = self.all_identity_keys(query);
        !q_keys.is_empty() && q_keys.contains(&p_canonical)
    }

    pub fn resolve_filter_keys(&self, keys: &HashSet<String>) -> HashSet<String> {
        let mut resolved = HashSet::new();
        for k in keys {
            let norm = normalized_person_key(k);
            if !norm.is_empty() {
                resolved.insert(norm.clone());
                resolved.insert(self.canonical_key(&norm));
            }
        }
        resolved
    }
}

#[derive(Debug, Clone, PartialEq)]
struct SqliteMergeSnapshot {
    profiles: Vec<PersonProfileRecord>,
    rules: Vec<FilingRuleRecord>,
    people_sidebar_row: Option<SidebarOrderRow>,
    hidden_people: Vec<String>,
    dismissed_merges: Vec<String>,
    dismissed_links: Vec<(String, String)>,
    voiceprints: Vec<VoiceprintRecord>,
}

#[derive(Debug, Clone)]
struct MergeUndoRecord {
    primary_key: String,
    expected_revision: u64,
    pre: SqliteMergeSnapshot,
    post: SqliteMergeSnapshot,
    vault_undo: Option<VaultMergeUndoSnapshot>,
    /// Meetings that already had a filing decision when the merge ran.
    handled_meetings: HashSet<String>,
}

#[derive(Default)]
pub struct PersonMergeCoordinator {
    mutation_lock: Mutex<()>,
    undo_records: Mutex<HashMap<String, MergeUndoRecord>>,
}

impl PersonMergeCoordinator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn invalidate_undo_snapshots(&self) {
        if let Ok(mut guard) = self.undo_records.lock() {
            guard.clear();
        }
    }
}

fn capture_sqlite_snapshot(conn: &rusqlite::Connection) -> Result<SqliteMergeSnapshot> {
    let profiles = list_person_profiles_conn(conn)?;
    let rules = list_filing_rules_conn(conn)?;
    let people_sidebar_row = list_sidebar_order_rows_conn(conn)?
        .into_iter()
        .find(|r| r.section == "people");
    let hidden_people = list_hidden_people_conn(conn)?;
    let dismissed_merges = list_dismissed_person_merges_conn(conn)?;
    let mut dismissed_links: Vec<(String, String)> =
        list_dismissed_person_links_conn(conn)?.into_iter().collect();
    dismissed_links.sort();
    let voiceprints = list_voiceprints_conn(conn)?;
    Ok(SqliteMergeSnapshot {
        profiles,
        rules,
        people_sidebar_row,
        hidden_people,
        dismissed_merges,
        dismissed_links,
        voiceprints,
    })
}

fn apply_sqlite_snapshot(
    conn: &rusqlite::Connection,
    snap: &SqliteMergeSnapshot,
    current_profiles: &[PersonProfileRecord],
    current_voiceprints: &[VoiceprintRecord],
    current_dismissed_merges: &[String],
    current_dismissed_links: &[(String, String)],
) -> Result<()> {
    let want_profile_keys: HashSet<&str> = snap
        .profiles
        .iter()
        .map(|p| p.canonical_key.as_str())
        .collect();
    for cur in current_profiles {
        if !want_profile_keys.contains(cur.canonical_key.as_str()) {
            delete_person_profile_conn(conn, &cur.canonical_key)?;
        }
    }
    for prof in &snap.profiles {
        upsert_person_profile_conn(conn, prof)?;
    }

    replace_filing_rules_conn(conn, &snap.rules)?;
    if let Some(ref row) = snap.people_sidebar_row {
        upsert_sidebar_order_row_conn(conn, row)?;
    } else {
        conn.execute("DELETE FROM sidebar_order WHERE section = 'people'", [])?;
    }
    replace_hidden_people_conn(conn, &snap.hidden_people)?;

    let want_merges: HashSet<&str> = snap.dismissed_merges.iter().map(String::as_str).collect();
    for cur in current_dismissed_merges {
        if !want_merges.contains(cur.as_str()) {
            remove_dismissed_person_merge_conn(conn, cur)?;
        }
    }
    for want in &snap.dismissed_merges {
        add_dismissed_person_merge_conn(conn, want)?;
    }

    let want_links: HashSet<(&str, &str)> = snap
        .dismissed_links
        .iter()
        .map(|(a, b)| (a.as_str(), b.as_str()))
        .collect();
    for (a, b) in current_dismissed_links {
        if !want_links.contains(&(a.as_str(), b.as_str())) {
            remove_dismissed_person_link_conn(conn, a, b)?;
        }
    }
    for (a, b) in &snap.dismissed_links {
        add_dismissed_person_link_conn(conn, a, b)?;
    }

    let want_vp_ids: HashSet<&str> = snap.voiceprints.iter().map(|v| v.id.as_str()).collect();
    for cur in current_voiceprints {
        if !want_vp_ids.contains(cur.id.as_str()) {
            delete_voiceprint_conn(conn, &cur.id)?;
        }
    }
    for vp in &snap.voiceprints {
        upsert_voiceprint_conn(conn, vp)?;
    }
    Ok(())
}

/// Whether a stored voiceprint belongs to any of `variants`. Shared by the SQLite table and the
/// vault so one merge can't pick different voices in each. The name only counts when nothing
/// else identifies the person: two people called Alex with different emails stay apart.
pub(crate) fn voiceprint_belongs_to(
    key: &str,
    email: Option<&str>,
    name: &str,
    variants: &HashSet<String>,
) -> bool {
    let hits = |raw: &str| person_key_variants(raw).iter().any(|v| variants.contains(v));
    let email = email.map(str::trim).filter(|e| !e.is_empty());
    if hits(key) || email.is_some_and(hits) {
        return true;
    }
    let has_identity =
        email.is_some() || is_email_identity(key) || normalized_person_key(key).starts_with("name:");
    !has_identity && hits(name)
}

/// Takes meetings back out of folders they were auto-filed into since `handled_before` was
/// recorded. The next home refresh files them again if a remaining rule still matches.
fn unfile_meetings_filed_since(
    conn: &rusqlite::Connection,
    handled_before: &HashSet<String>,
) -> Result<()> {
    for (id, meta) in list_meeting_autofile_meta_conn(conn)? {
        if handled_before.contains(&id) || meta.filed_reason.as_deref() != Some("rule") {
            continue;
        }
        let changed = conn.execute(
            "UPDATE meetings SET folder_id = NULL WHERE id = ?1 AND active_jsonl_path IS NULL",
            [&id],
        )?;
        if changed > 0 {
            conn.execute("DELETE FROM meeting_autofile_meta WHERE meeting_id = ?1", [&id])?;
        }
    }
    Ok(())
}

/// Merges `source_keys` into `primary_key` atomically in SQLite + `VoiceEnrollmentManager`.
pub fn merge_people(
    state: &Arc<AppState>,
    primary_key_raw: &str,
    source_keys_raw: &[String],
    display_name_raw: Option<&str>,
    rejected_keys_raw: &[String],
) -> Result<Value> {
    let _op_guard = state
        .person_merges
        .mutation_lock
        .lock()
        .map_err(|_| anyhow!("PersonMergeCoordinator mutex poisoned"))?;

    let primary_key = normalized_person_key(primary_key_raw);
    let mut source_keys: Vec<String> = Vec::new();
    let mut seen_src = HashSet::new();
    for raw in source_keys_raw {
        let k = normalized_person_key(raw);
        if !k.is_empty() && k != primary_key && seen_src.insert(k.clone()) {
            source_keys.push(k);
        }
    }
    let rejected_keys: Vec<String> = rejected_keys_raw
        .iter()
        .map(|s| normalized_person_key(s))
        .filter(|s| !s.is_empty())
        .collect();

    anyhow::ensure!(
        !primary_key.is_empty() && !source_keys.is_empty(),
        "Invalid person merge parameters."
    );

    let preferred_name_input = display_name_raw
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    // Hold vault exclusive lock continuously across SQLite mutation, commit, and rollback
    // compensation (`mutation_lock -> vault_lock -> db.conn`) so background resets or writes
    // cannot interleave between vault updates and SQLite commit.
    let vault_tx = state.voice_enrollment.lock_vault_exclusive()?;
    let mut written_vault_undo: Option<VaultMergeUndoSnapshot> = None;
    let tx_outcome = state.store.run_org_tx(|e| e, |tx, _rev| {
        let pre = capture_sqlite_snapshot(tx)?;
        let handled_meetings: HashSet<String> =
            list_meeting_autofile_meta_conn(tx)?.into_keys().collect();

        let lookup_variants: HashSet<String> = std::iter::once(primary_key.clone())
            .chain(source_keys.iter().cloned())
            .flat_map(|k| person_key_variants(&k))
            .collect();

        let mut affected_profiles: Vec<PersonProfileRecord> = Vec::new();
        let mut collected_keys: HashSet<String> = HashSet::new();
        collected_keys.insert(primary_key.clone());
        for s in &source_keys {
            collected_keys.insert(s.clone());
        }

        let mut preferred_name = preferred_name_input.clone().unwrap_or_default();
        let mut primary_existing_email: Option<String> = if is_email_identity(&primary_key) {
            Some(primary_key.clone())
        } else {
            None
        };

        for prof in &pre.profiles {
            let mut prof_vars: HashSet<String> =
                person_key_variants(&prof.canonical_key).into_iter().collect();
            for e in &prof.emails {
                prof_vars.extend(person_key_variants(e));
            }
            for a in &prof.alias_keys {
                prof_vars.extend(person_key_variants(a));
            }
            if !prof_vars.is_disjoint(&lookup_variants) {
                affected_profiles.push(prof.clone());
                collected_keys.insert(normalized_person_key(&prof.canonical_key));
                for e in &prof.emails {
                    let ne = normalized_person_key(e);
                    if !ne.is_empty() {
                        collected_keys.insert(ne);
                    }
                }
                for a in &prof.alias_keys {
                    let na = normalized_person_key(a);
                    if !na.is_empty() {
                        collected_keys.insert(na);
                    }
                }
                if preferred_name.is_empty() && !prof.preferred_name.trim().is_empty() {
                    preferred_name = prof.preferred_name.trim().to_string();
                }
                if primary_existing_email.is_none()
                    && normalized_person_key(&prof.canonical_key) == primary_key
                {
                    if let Some(first_email) = prof.emails.iter().find(|e| is_email_identity(e)) {
                        primary_existing_email = Some(normalized_person_key(first_email));
                    }
                }
            }
        }

        let mut alias_keys: Vec<String> = collected_keys
            .iter()
            .filter(|k| *k != &primary_key)
            .cloned()
            .collect();
        alias_keys.sort();

        let mut email_set: Vec<String> = Vec::new();
        if let Some(pe) = primary_existing_email {
            email_set.push(pe);
        }
        for k in std::iter::once(&primary_key).chain(alias_keys.iter()) {
            if is_email_identity(k) && !email_set.contains(k) {
                email_set.push(k.clone());
            }
        }

        let now = Utc::now().to_rfc3339();
        let new_profile = PersonProfileRecord {
            canonical_key: primary_key.clone(),
            preferred_name: preferred_name.clone(),
            emails: email_set,
            alias_keys: alias_keys.clone(),
            updated_at: now.clone(),
        };

        for old in &affected_profiles {
            if old.canonical_key != primary_key {
                delete_person_profile_conn(tx, &old.canonical_key)?;
            }
        }
        upsert_person_profile_conn(tx, &new_profile)?;

        let all_merged_set: HashSet<String> = std::iter::once(primary_key.clone())
            .chain(alias_keys.iter().cloned())
            .collect();
        let all_merged_variants: HashSet<String> =
            all_merged_set.iter().flat_map(|k| person_key_variants(k)).collect();
        let primary_variants: HashSet<String> =
            person_key_variants(&primary_key).into_iter().collect();
        let consumed_variants: HashSet<String> = alias_keys
            .iter()
            .flat_map(|k| person_key_variants(k))
            .filter(|v| !primary_variants.contains(v))
            .collect();

        // Migrate `person` filing rules onto `primary_key`, deduplicating collisions.
        let mut has_primary_rule = pre.rules.iter().any(|r| {
            r.kind == "person" && primary_variants.contains(&normalized_person_key(&r.value))
        });
        let mut next_rules = Vec::with_capacity(pre.rules.len());
        for mut r in pre.rules.iter().cloned() {
            if r.kind == "person" {
                let norm_val = normalized_person_key(&r.value);
                if consumed_variants.contains(&norm_val) {
                    if has_primary_rule {
                        continue;
                    }
                    r.value = primary_key.clone();
                    has_primary_rule = true;
                }
            }
            next_rules.push(r);
        }
        if next_rules != pre.rules {
            replace_filing_rules_conn(tx, &next_rules)?;
        }

        // Rewrite `sidebar_order` for `people`, replacing consumed keys with `primary_key`.
        if let Some(ref row) = pre.people_sidebar_row {
            let mut next_order = Vec::with_capacity(row.custom_order.len());
            let mut seen_order = HashSet::new();
            for item in &row.custom_order {
                let norm_item = normalized_person_key(item);
                let replacement = if consumed_variants.contains(&norm_item)
                    || primary_variants.contains(&norm_item)
                {
                    primary_key.clone()
                } else {
                    item.clone()
                };
                if seen_order.insert(replacement.to_ascii_lowercase()) {
                    next_order.push(replacement);
                }
            }
            if next_order != row.custom_order {
                upsert_sidebar_order_row_conn(
                    tx,
                    &SidebarOrderRow {
                        section: row.section.clone(),
                        sort_mode: row.sort_mode.clone(),
                        custom_order: next_order,
                    },
                )?;
            }
        }

        // Strip consumed aliases from `hidden_people` while preserving `primary_key`'s own hidden status.
        let next_hidden: Vec<String> = pre
            .hidden_people
            .iter()
            .filter(|h| !consumed_variants.contains(&normalized_person_key(h)))
            .cloned()
            .collect();
        if next_hidden != pre.hidden_people {
            replace_hidden_people_conn(tx, &next_hidden)?;
        }

        // Rewrite dismissed_person_links from consumed keys onto primary_key.
        for (cid, pk) in &pre.dismissed_links {
            if consumed_variants.contains(&normalized_person_key(pk)) {
                remove_dismissed_person_link_conn(tx, cid, pk)?;
                add_dismissed_person_link_conn(tx, cid, &primary_key)?;
            }
        }

        // Remove now-merged dismissed_person_merges pairs; persist rejected keys.
        for pair in &pre.dismissed_merges {
            if let Some((a, b)) = pair.split_once('|') {
                if all_merged_variants.contains(&normalized_person_key(a))
                    && all_merged_variants.contains(&normalized_person_key(b))
                {
                    remove_dismissed_person_merge_conn(tx, pair)?;
                }
            }
        }
        for rejected in &rejected_keys {
            for merged in &all_merged_set {
                if let Some(pair) = canonical_merge_pair_key(rejected, merged) {
                    add_dismissed_person_merge_conn(tx, &pair)?;
                }
            }
        }

        // Merge matching SQLite voiceprints table rows if present.
        let mut matched_vps: Vec<VoiceprintRecord> = pre
            .voiceprints
            .iter()
            .filter(|vp| {
                voiceprint_belongs_to(&vp.id, vp.email.as_deref(), &vp.name, &all_merged_variants)
            })
            .cloned()
            .collect();
        // Same order and same choice of surviving entry as the vault merge.
        matched_vps.sort_by_key(|vp| normalized_person_key(&vp.id));
        if matched_vps.len() > 1
            || (matched_vps.len() == 1
                && normalized_person_key(&matched_vps[0].id) != primary_key)
        {
            let primary_vp = matched_vps
                .iter()
                .find(|v| normalized_person_key(&v.id) == primary_key)
                .or_else(|| {
                    matched_vps.iter().find(|v| {
                        voiceprint_belongs_to(&v.id, v.email.as_deref(), &v.name, &primary_variants)
                    })
                });
            let (combined_emb, used) = combine_embeddings(
                &matched_vps
                    .iter()
                    .map(|v| (v.embedding.as_slice(), v.sample_count.max(0) as usize))
                    .collect::<Vec<_>>(),
                primary_vp.map(|v| v.embedding.len()),
            );
            let total_samples = matched_vps
                .iter()
                .zip(&used)
                .filter(|(_, used)| **used)
                .fold(0i64, |n, (v, _)| n.saturating_add(v.sample_count));
            let vp_name = if !preferred_name.is_empty() {
                preferred_name.clone()
            } else {
                primary_vp
                    .map(|v| v.display_name_or_name())
                    .or_else(|| matched_vps.first().map(|v| v.name.clone()))
                    .unwrap_or_else(|| primary_key.clone())
            };
            let vp_email = if is_email_identity(&primary_key) {
                Some(primary_key.clone())
            } else {
                primary_vp
                    .and_then(|v| v.email.clone())
                    .or_else(|| matched_vps.iter().find_map(|v| v.email.clone()))
            };
            for old in &matched_vps {
                if old.id != primary_key {
                    delete_voiceprint_conn(tx, &old.id)?;
                }
            }
            upsert_voiceprint_conn(
                tx,
                &VoiceprintRecord {
                    id: primary_key.clone(),
                    name: vp_name,
                    email: vp_email,
                    embedding: combined_emb,
                    sample_count: total_samples.max(1),
                    updated_at: now.clone(),
                },
            )?;
        }

        let post = capture_sqlite_snapshot(tx)?;
        let mut all_merged_list: Vec<String> = all_merged_set.into_iter().collect();
        all_merged_list.sort();

        // Perform the vault merge under the held exclusive vault guard inside SQLite tx lock.
        let vault_undo = vault_tx.merge_voiceprints(
            &primary_key,
            &alias_keys,
            (!preferred_name.is_empty()).then_some(preferred_name.as_str()),
        )?;
        written_vault_undo = vault_undo.clone();
        Ok((
            (pre, post, all_merged_list, alias_keys, vault_undo, handled_meetings),
            true,
        ))
    });

    let ((pre, post, merged_keys, consumed_keys, vault_undo, handled_meetings), final_rev) = match tx_outcome {
        Ok(ok) => ok,
        Err(err) => {
            if let Some(ref vu) = written_vault_undo {
                let _ = vault_tx.restore_merge_snapshot(vu);
            }
            return Err(err);
        }
    };
    drop(vault_tx);

    let undo_token = Uuid::new_v4().to_string();
    let record = MergeUndoRecord {
        primary_key: primary_key.clone(),
        expected_revision: final_rev,
        pre,
        post,
        vault_undo,
        handled_meetings,
    };
    if let Ok(mut guard) = state.person_merges.undo_records.lock() {
        // Strict revision policy invalidates all earlier tokens once a new merge commits.
        guard.clear();
        guard.insert(undo_token.clone(), record);
    }

    Ok(json!({
        "ok": true,
        "primaryKey": primary_key,
        "mergedKeys": merged_keys,
        "consumedKeys": consumed_keys,
        "undoToken": undo_token,
    }))
}

trait VoiceprintNameExt {
    fn display_name_or_name(&self) -> String;
}

impl VoiceprintNameExt for VoiceprintRecord {
    fn display_name_or_name(&self) -> String {
        self.name.clone()
    }
}

/// Strictly reverses a prior merge if neither SQLite org state nor `VoiceEnrollmentManager` drifted.
pub fn undo_merge_people(state: &Arc<AppState>, undo_token: &str) -> Result<Value> {
    let _op_guard = state
        .person_merges
        .mutation_lock
        .lock()
        .map_err(|_| anyhow!("PersonMergeCoordinator mutex poisoned"))?;

    let token = undo_token.trim();
    if token.is_empty() {
        return Ok(json!({ "ok": true, "primaryKey": Value::Null, "restored": false }));
    }

    let maybe_record = state
        .person_merges
        .undo_records
        .lock()
        .ok()
        .and_then(|guard| guard.get(token).cloned());
    let Some(record) = maybe_record else {
        return Ok(json!({ "ok": true, "primaryKey": Value::Null, "restored": false }));
    };

    enum UndoTxErr {
        VaultDrift,
        Other(anyhow::Error),
    }

    impl From<anyhow::Error> for UndoTxErr {
        fn from(err: anyhow::Error) -> Self {
            Self::Other(err)
        }
    }

    let vault_tx = state.voice_enrollment.lock_vault_exclusive()?;
    let mut vault_restored = false;
    let tx_outcome = state.store.run_org_tx(UndoTxErr::Other, |tx, current_rev| {
        if current_rev != record.expected_revision {
            return Ok((false, false));
        }
        let cur = capture_sqlite_snapshot(tx)?;
        if cur != record.post {
            return Ok((false, false));
        }
        apply_sqlite_snapshot(
            tx,
            &record.pre,
            &cur.profiles,
            &cur.voiceprints,
            &cur.dismissed_merges,
            &cur.dismissed_links,
        )?;
        unfile_meetings_filed_since(tx, &record.handled_meetings)?;
        if let Some(ref vu) = record.vault_undo {
            if !vault_tx.restore_merge_snapshot(vu)? {
                return Err(UndoTxErr::VaultDrift);
            }
            vault_restored = true;
        }
        Ok((true, true))
    });

    match tx_outcome {
        Ok((restored, _)) => {
            drop(vault_tx);
            if let Ok(mut guard) = state.person_merges.undo_records.lock() {
                guard.remove(token);
            }
            Ok(json!({
                "ok": true,
                "primaryKey": record.primary_key,
                "restored": restored,
            }))
        }
        Err(UndoTxErr::VaultDrift) => {
            drop(vault_tx);
            if let Ok(mut guard) = state.person_merges.undo_records.lock() {
                guard.remove(token);
            }
            Ok(json!({
                "ok": true,
                "primaryKey": record.primary_key,
                "restored": false,
            }))
        }
        Err(UndoTxErr::Other(err)) => {
            if vault_restored {
                if let Some(ref vu) = record.vault_undo {
                    let _ = vault_tx.reapply_post_merge_snapshot(vu);
                }
            }
            Err(err)
        }
    }
}

/// Removes `alias_key` from `primary_key`'s merged identity profile and dismisses re-suggestion.
pub fn unmerge_person_alias(
    state: &Arc<AppState>,
    primary_key_raw: &str,
    alias_key_raw: &str,
) -> Result<Value> {
    let _op_guard = state
        .person_merges
        .mutation_lock
        .lock()
        .map_err(|_| anyhow!("PersonMergeCoordinator mutex poisoned"))?;

    let primary_key = normalized_person_key(primary_key_raw);
    let alias_key = normalized_person_key(alias_key_raw);
    if primary_key.is_empty() || alias_key.is_empty() || primary_key == alias_key {
        return Ok(json!({ "ok": true, "changed": false }));
    }

    let primary_vars: HashSet<String> = person_key_variants(&primary_key).into_iter().collect();
    let alias_vars: HashSet<String> = person_key_variants(&alias_key).into_iter().collect();

    let (changed, _) = state.store.run_org_tx(|e| e, |tx, _| {
        let profiles = list_person_profiles_conn(tx)?;
        let Some(mut rec) = profiles.into_iter().find(|p| {
            person_key_variants(&p.canonical_key)
                .into_iter()
                .any(|v| primary_vars.contains(&v))
                || p.emails
                    .iter()
                    .flat_map(|e| person_key_variants(e))
                    .any(|v| primary_vars.contains(&v))
                || p.alias_keys
                    .iter()
                    .flat_map(|a| person_key_variants(a))
                    .any(|v| primary_vars.contains(&v))
        }) else {
            return Ok((false, false));
        };

        let prev_aliases = rec.alias_keys.len();
        let prev_emails = rec.emails.len();
        rec.alias_keys.retain(|a| {
            person_key_variants(a)
                .into_iter()
                .all(|v| !alias_vars.contains(&v))
        });
        rec.emails.retain(|e| {
            person_key_variants(e)
                .into_iter()
                .all(|v| !alias_vars.contains(&v))
        });
        if rec.alias_keys.len() == prev_aliases && rec.emails.len() == prev_emails {
            return Ok((false, false));
        }

        if rec.alias_keys.is_empty() {
            delete_person_profile_conn(tx, &rec.canonical_key)?;
        } else {
            rec.updated_at = Utc::now().to_rfc3339();
            upsert_person_profile_conn(tx, &rec)?;
        }
        if let Some(pair) = canonical_merge_pair_key(&rec.canonical_key, &alias_key) {
            add_dismissed_person_merge_conn(tx, &pair)?;
        }
        Ok((true, true))
    })?;

    if changed {
        state.person_merges.invalidate_undo_snapshots();
    }

    Ok(json!({ "ok": true, "changed": changed }))
}

/// Persists pair dismissals so suppressed duplicate pairs stay dismissed (`org.dismissPersonMerge`).
pub fn dismiss_person_merge(state: &Arc<AppState>, keys_raw: &[String]) -> Result<Value> {
    let cleaned: Vec<String> = keys_raw
        .iter()
        .map(|s| normalized_person_key(s))
        .filter(|s| !s.is_empty())
        .collect();
    if cleaned.len() >= 2 {
        let _ = state.store.run_org_tx(|e| e, |tx, _| {
            let mut any = false;
            for i in 0..(cleaned.len() - 1) {
                for j in (i + 1)..cleaned.len() {
                    if let Some(pair) = canonical_merge_pair_key(&cleaned[i], &cleaned[j]) {
                        if add_dismissed_person_merge_conn(tx, &pair)? {
                            any = true;
                        }
                    }
                }
            }
            Ok(((), any))
        })?;
        state.person_merges.invalidate_undo_snapshots();
    }
    Ok(json!({ "ok": true }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::FolderRecord;
    use crate::models::diarizer::VOICEPRINT_DIM;
    use crate::organization::{
        Item, OrgGraphContext, SidebarOrderSnapshot, add_rule, aggregate_people_with_context,
        load_sidebar_order, set_hidden, set_sidebar_order,
    };
    use crate::paths::AppPaths;

    fn test_state() -> (tempfile::TempDir, Arc<AppState>, tokio::runtime::Runtime) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let state = rt.block_on(async {
            AppState::new(
                AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap()
        });
        (tmp, state, rt)
    }

    fn unit_emb(axis: usize) -> Vec<f32> {
        let mut v = vec![0.0f32; VOICEPRINT_DIM];
        v[axis % VOICEPRINT_DIM] = 1.0;
        v
    }

    #[test]
    fn merge_migrates_rules_sidebar_hidden_links_voiceprints_and_exact_undo_restores() {
        let (_tmp, state, _rt) = test_state();
        state
            .store
            .insert_folder(&FolderRecord {
                id: "f-vip".into(),
                name: "VIP".into(),
                emoji: None,
                built_in: false,
                created_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();

        add_rule(&state.store, "f-vip", "person", "alice@personal.com").unwrap();
        set_sidebar_order(
            &state.store,
            crate::organization::SidebarSection::People,
            None,
            Some(&[
                "alice@personal.com".into(),
                "alice@acme.com".into(),
                "bob@acme.com".into(),
            ]),
        )
        .unwrap();
        set_hidden(
            &state.store,
            crate::organization::SidebarSection::People,
            &["alice@personal.com".into()],
            true,
        )
        .unwrap();
        state
            .store
            .add_dismissed_person_link("co_dom_acme.com", "alice@personal.com")
            .unwrap();

        // Seed both SQLite voiceprints and disk voiceprint vault.
        state
            .store
            .upsert_voiceprint(&VoiceprintRecord {
                id: "alice@acme.com".into(),
                name: "Alice".into(),
                email: Some("alice@acme.com".into()),
                embedding: unit_emb(0),
                sample_count: 2,
                updated_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        state
            .store
            .upsert_voiceprint(&VoiceprintRecord {
                id: "alice@personal.com".into(),
                name: "Alice P".into(),
                email: Some("alice@personal.com".into()),
                embedding: unit_emb(1),
                sample_count: 1,
                updated_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        let mut s_alice_w = vec![0.0f32; 48_000];
        let mut s_alice_p = vec![0.0f32; 48_000];
        for (i, v) in s_alice_w.iter_mut().enumerate() {
            *v = (i as f32 * 0.08).sin() * 0.4;
        }
        for (i, v) in s_alice_p.iter_mut().enumerate() {
            *v = (i as f32 * 0.14).sin() * 0.4;
        }
        state
            .voice_enrollment
            .learn_speaker_voiceprint("alice@acme.com", "Alice", Some("alice@acme.com"), &s_alice_w)
            .unwrap();
        state
            .voice_enrollment
            .learn_speaker_voiceprint(
                "alice@personal.com",
                "Alice P",
                Some("alice@personal.com"),
                &s_alice_p,
            )
            .unwrap();

        let merge_res = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice Johnson"),
            &["bob@acme.com".into()],
        )
        .unwrap();
        assert_eq!(merge_res["ok"], json!(true));
        assert_eq!(merge_res["primaryKey"], json!("alice@acme.com"));
        assert_eq!(
            merge_res["consumedKeys"],
            json!(["alice@personal.com"])
        );
        let undo_token = merge_res["undoToken"].as_str().unwrap().to_string();

        // Check migrated state.
        let profiles = state.store.list_person_profiles().unwrap();
        assert_eq!(profiles.len(), 1);
        assert_eq!(profiles[0].preferred_name, "Alice Johnson");
        assert_eq!(
            profiles[0].emails,
            vec!["alice@acme.com", "alice@personal.com"]
        );
        assert_eq!(profiles[0].alias_keys, vec!["alice@personal.com"]);

        let rules = state.store.list_filing_rules().unwrap();
        assert_eq!(rules.len(), 1);
        assert_eq!(rules[0].value, "alice@acme.com");

        let sb = load_sidebar_order(&state.store).unwrap();
        assert_eq!(sb.custom_order.people, vec!["alice@acme.com", "bob@acme.com"]);
        assert!(sb.hidden.people.is_empty());

        let vps_db = state.store.list_voiceprints().unwrap();
        assert_eq!(vps_db.len(), 1);
        assert_eq!(vps_db[0].id, "alice@acme.com");
        assert_eq!(vps_db[0].sample_count, 3);
        assert_eq!(
            state.voice_enrollment.status(true, true, false, true).voiceprint_count,
            1
        );

        let links = state.store.list_dismissed_person_links().unwrap();
        assert!(links.contains(&("co_dom_acme.com".into(), "alice@acme.com".into())));
        assert!(!links.contains(&("co_dom_acme.com".into(), "alice@personal.com".into())));

        // Rejected key pair persisted in dismissed_person_merges.
        let dismissed = state.store.list_dismissed_person_merges().unwrap();
        assert!(dismissed.contains(&"alice@acme.com|bob@acme.com".to_string()));
        assert!(dismissed.contains(&"alice@personal.com|bob@acme.com".to_string()));

        // Undo restores everything back cleanly!
        let undo_res = undo_merge_people(&state, &undo_token).unwrap();
        assert_eq!(undo_res["restored"], json!(true));
        assert!(state.store.list_person_profiles().unwrap().is_empty());
        assert_eq!(state.store.list_filing_rules().unwrap()[0].value, "alice@personal.com");
        let sb_after = load_sidebar_order(&state.store).unwrap();
        assert_eq!(
            sb_after.custom_order.people,
            vec!["alice@personal.com", "alice@acme.com", "bob@acme.com"]
        );
        assert_eq!(sb_after.hidden.people, vec!["alice@personal.com"]);
        assert_eq!(state.store.list_voiceprints().unwrap().len(), 2);
        assert_eq!(
            state.voice_enrollment.status(true, true, false, true).voiceprint_count,
            2
        );
    }

    #[test]
    fn voiceprint_name_only_counts_without_another_identity() {
        let alex: HashSet<String> = person_key_variants("name:alex").into_iter().collect();
        assert!(voiceprint_belongs_to("name:alex", None, "Alex", &alex));
        assert!(voiceprint_belongs_to("3f2a-legacy-id", None, "Alex", &alex));
        assert!(!voiceprint_belongs_to("alex@other.com", None, "Alex", &alex));
        assert!(!voiceprint_belongs_to("3f2a-legacy-id", Some("alex@other.com"), "Alex", &alex));
        assert!(!voiceprint_belongs_to("name:alexander", None, "Alex", &alex));
    }

    #[test]
    fn undo_takes_back_meetings_the_merge_caused_to_be_filed() {
        let (_tmp, state, _rt) = test_state();
        state
            .store
            .insert_folder(&FolderRecord {
                id: "f-vip".into(),
                name: "VIP".into(),
                emoji: None,
                built_in: false,
                created_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        add_rule(&state.store, "f-vip", "person", "alice@acme.com").unwrap();
        let meeting = |id: &str, email: &str| {
            let mut m = crate::organization::make_meeting_record(id, None);
            m.people = vec![Person {
                name: Some("Alice".into()),
                email: Some(email.into()),
            }];
            state.store.insert_meeting(&m).unwrap();
        };
        let folder = |id: &str| state.store.get_meeting(id).unwrap().unwrap().folder_id;
        let file = || crate::organization::auto_file_meetings(&state.store, None).unwrap();

        meeting("m-work-before", "alice@acme.com");
        meeting("m-personal", "alice@personal.com");
        assert_eq!(file(), 1);
        let merged = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice"),
            &[],
        )
        .unwrap();
        meeting("m-work-after", "alice@acme.com");
        assert_eq!(file(), 2);
        assert_eq!(folder("m-personal").as_deref(), Some("f-vip"));

        let undone = undo_merge_people(&state, merged["undoToken"].as_str().unwrap()).unwrap();
        assert_eq!(undone["restored"], json!(true));
        file();
        assert_eq!(folder("m-personal"), None);
        // Meetings the original rule covers stay filed.
        assert_eq!(folder("m-work-before").as_deref(), Some("f-vip"));
        assert_eq!(folder("m-work-after").as_deref(), Some("f-vip"));
    }

    #[test]
    fn undo_refuses_without_corrupting_if_org_state_changed_since_merge() {
        let (_tmp, state, _rt) = test_state();
        let merge_res = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice"),
            &[],
        )
        .unwrap();
        let undo_token = merge_res["undoToken"].as_str().unwrap().to_string();

        // Mutate org state after the merge.
        state
            .store
            .insert_folder(&FolderRecord {
                id: "f-other".into(),
                name: "Other".into(),
                emoji: None,
                built_in: false,
                created_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        add_rule(&state.store, "f-other", "person", "alice@acme.com").unwrap();

        let undo_res = undo_merge_people(&state, &undo_token).unwrap();
        assert_eq!(undo_res["restored"], json!(false));
        // Merged profile and post-merge rule must stay intact.
        assert_eq!(state.store.list_person_profiles().unwrap().len(), 1);
        assert_eq!(state.store.list_filing_rules().unwrap().len(), 1);
    }

    #[test]
    fn unmerge_alias_and_aggregate_people_resolve_merged_identities() {
        let (_tmp, state, _rt) = test_state();
        merge_people(
            &state,
            "alice@acme.com",
            &["alice personal".into(), "alice@personal.com".into()],
            Some("Alice Smith"),
            &[],
        )
        .unwrap();

        let items = vec![
            Item {
                calendar_event_id: None,
                can_continue: None,
                id: "m1".into(),
                kind: "meeting".into(),
                title: "A".into(),
                text: String::new(),
                date: "2026-12-01T10:00:00Z".into(),
                app_name: None,
                bundle_id: None,
                url: None,
                duration_seconds: None,
                word_count: None,
                folder_path: None,
                people: vec![Person {
                    name: Some("Alice S".into()),
                    email: Some("alice@acme.com".into()),
                }],
                company_ids: vec![],
                folder_ids: vec![],
                tags: vec![],
                suggestions: vec![],
                filed_reason: None,
                notes_preview: None,
                has_notes: false,
                has_transcript: false,
                reply_text: None,
                command_steps: None,
            },
            Item {
                calendar_event_id: None,
                can_continue: None,
                id: "m2".into(),
                kind: "meeting".into(),
                title: "B".into(),
                text: String::new(),
                date: "2026-12-02T10:00:00Z".into(),
                app_name: None,
                bundle_id: None,
                url: None,
                duration_seconds: None,
                word_count: None,
                folder_path: None,
                people: vec![Person {
                    name: Some("Alice Personal".into()),
                    email: None,
                }],
                company_ids: vec![],
                folder_ids: vec![],
                tags: vec![],
                suggestions: vec![],
                filed_reason: None,
                notes_preview: None,
                has_notes: false,
                has_transcript: false,
                reply_text: None,
                command_steps: None,
            },
        ];

        let ctx = OrgGraphContext::load_from_store(&state.store).unwrap();
        let hidden = HashSet::new();
        let sb = SidebarOrderSnapshot::default();
        let aggregated = aggregate_people_with_context(
            &items,
            None,
            None,
            sb.sort.people,
            &sb.custom_order.people,
            &hidden,
            None,
            &ctx,
        );
        assert_eq!(aggregated.len(), 1);
        assert_eq!(aggregated[0].key, "alice@acme.com");
        assert_eq!(aggregated[0].name, "Alice Smith");
        assert_eq!(aggregated[0].count, 2);
        assert_eq!(
            aggregated[0].emails,
            vec!["alice@acme.com", "alice@personal.com"]
        );
        assert_eq!(
            aggregated[0].alias_keys,
            vec!["alice personal", "alice@personal.com"]
        );

        let unmerge_res =
            unmerge_person_alias(&state, "alice@acme.com", "alice personal").unwrap();
        assert_eq!(unmerge_res["changed"], json!(true));
        let ctx_after = OrgGraphContext::load_from_store(&state.store).unwrap();
        let after = aggregate_people_with_context(
            &items,
            None,
            None,
            sb.sort.people,
            &sb.custom_order.people,
            &hidden,
            None,
            &ctx_after,
        );
        assert_eq!(after.len(), 2);
    }

    #[test]
    fn canonical_person_key_does_not_collapse_distinct_email_with_matching_name_alias() {
        let index = PersonAliasIndex::from_profiles(vec![PersonProfileRecord {
            canonical_key: "alex@acme.com".into(),
            preferred_name: "Alex".into(),
            emails: vec!["alex@acme.com".into()],
            alias_keys: vec!["name:alex".into()],
            updated_at: "2026-12-01T00:00:00Z".into(),
        }]);

        let name_only = Person {
            name: Some("Alex".into()),
            email: None,
        };
        assert_eq!(index.canonical_person_key(&name_only), "alex@acme.com");

        let other_email = Person {
            name: Some("Alex".into()),
            email: Some("alex@other.com".into()),
        };
        assert_eq!(index.canonical_person_key(&other_email), "alex@other.com");
    }

    #[test]
    fn merge_and_undo_roll_back_sqlite_cleanly_on_vault_io_errors() {
        let (_tmp, state, _rt) = test_state();
        state
            .store
            .insert_folder(&FolderRecord {
                id: "f-ops".into(),
                name: "Ops".into(),
                emoji: None,
                built_in: false,
                created_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        add_rule(&state.store, "f-ops", "person", "alice@personal.com").unwrap();

        let mut s1 = vec![0.0f32; 48_000];
        let mut s2 = vec![0.0f32; 48_000];
        for (i, v) in s1.iter_mut().enumerate() {
            *v = (i as f32 * 0.08).sin() * 0.4;
        }
        for (i, v) in s2.iter_mut().enumerate() {
            *v = (i as f32 * 0.15).sin() * 0.4;
        }
        state
            .voice_enrollment
            .learn_speaker_voiceprint("alice@acme.com", "Alice", Some("alice@acme.com"), &s1)
            .unwrap();
        state
            .voice_enrollment
            .learn_speaker_voiceprint("alice@personal.com", "Alice P", Some("alice@personal.com"), &s2)
            .unwrap();

        // Block vault write via directory at voiceprints.json.tmp -> merge must roll back SQLite.
        let tmp_blocker = state.paths.voiceprints_dir.join("voiceprints.json.tmp");
        std::fs::create_dir_all(&tmp_blocker).unwrap();
        let failed_merge = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice"),
            &[],
        );
        assert!(failed_merge.is_err());
        assert!(state.store.list_person_profiles().unwrap().is_empty());
        assert_eq!(
            state.store.list_filing_rules().unwrap()[0].value,
            "alice@personal.com"
        );
        assert_eq!(
            state.voice_enrollment.status(true, true, false, true).voiceprint_count,
            2
        );

        // Remove blocker, let merge succeed, then block undo vault write -> SQLite must stay post-merge.
        std::fs::remove_dir_all(&tmp_blocker).unwrap();
        let ok_merge = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice"),
            &[],
        )
        .unwrap();
        let token = ok_merge["undoToken"].as_str().unwrap().to_string();
        assert_eq!(
            state.voice_enrollment.status(true, true, false, true).voiceprint_count,
            1
        );

        std::fs::create_dir_all(&tmp_blocker).unwrap();
        let failed_undo = undo_merge_people(&state, &token);
        assert!(failed_undo.is_err());
        assert_eq!(state.store.list_person_profiles().unwrap().len(), 1);
        assert_eq!(
            state.store.list_filing_rules().unwrap()[0].value,
            "alice@acme.com"
        );
        assert_eq!(
            state.voice_enrollment.status(true, true, false, true).voiceprint_count,
            1
        );
        let _ = std::fs::remove_dir_all(&tmp_blocker);
    }

    #[test]
    fn consecutive_merges_evict_superseded_undo_snapshots() {
        let (_tmp, state, _rt) = test_state();
        let first = merge_people(
            &state,
            "alice@acme.com",
            &["alice@personal.com".into()],
            Some("Alice"),
            &[],
        )
        .unwrap();
        let first_token = first["undoToken"].as_str().unwrap().to_string();

        let second = merge_people(
            &state,
            "bob@acme.com",
            &["bob@personal.com".into()],
            Some("Bob"),
            &[],
        )
        .unwrap();
        let second_token = second["undoToken"].as_str().unwrap().to_string();

        let guard = state.person_merges.undo_records.lock().unwrap();
        assert_eq!(guard.len(), 1);
        assert!(!guard.contains_key(&first_token));
        assert!(guard.contains_key(&second_token));
    }
}
