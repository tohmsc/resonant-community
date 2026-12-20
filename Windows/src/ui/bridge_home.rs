use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;

use chrono::{Local, Utc};
use serde_json::{json, Map, Value};
use zip::write::SimpleFileOptions;

use crate::app_state::{AppState, HostEvent, Surface};
use crate::diagnostics::{
    build_support_diagnostic_report, diagnostic_posthog_id, sanitize_url_for_diagnostics,
};
use crate::importers::{import_transcript_files, ImportProgress};
use crate::memory::MemorySourceType;
use crate::organization::{
    add_rule, add_to_folder, auto_file_meetings, auto_tags, create_folder_with_emoji, delete_folder,
    delete_tag, dismiss_filing_suggestion, dismiss_person_link, dismiss_rule_offer,
    ensure_built_in_folders, load_sidebar_order, merge_companies, normalize_folder_emoji,
    organize_feed_items_with_context, remove_from_folder, remove_rule, rename_folder_with_emoji,
    rename_tag, set_entity_rule, set_hidden, set_item_tags, set_sidebar_order, undo_entity_rule,
    EntityRuleUndo, FolderEmojiUpdate, Item, OrgGraphContext, SidebarSection, SidebarSortMode,
};
use crate::paths::sanitize_filename_component;
use crate::person_merges::{
    dismiss_person_merge, merge_people, undo_merge_people, unmerge_person_alias,
};
use crate::ui::bridge::{opt_str, req_str, BridgeError};
use crate::win32::icons::icon_data_url_for_app;
use crate::win32::paste::{copy_to_clipboard, read_clipboard_text};
use crate::win32::shell::{open_url, pick_open_files, reveal_in_explorer, FileDialogFilter};

fn parse_str_array(
    params: &Map<String, Value>,
    key: &str,
    required: bool,
) -> Result<Vec<String>, BridgeError> {
    let Some(val) = params.get(key) else {
        return if required {
            Err(BridgeError::new("Malformed parameters"))
        } else {
            Ok(Vec::new())
        };
    };
    let Some(arr) = val.as_array() else {
        return Err(BridgeError::new("Malformed parameters"));
    };
    Ok(arr
        .iter()
        .filter_map(Value::as_str)
        .map(String::from)
        .collect())
}

pub async fn handle(
    state: Arc<AppState>,
    surface: Surface,
    method: &str,
    params: &Map<String, Value>,
) -> Result<Value, BridgeError> {
    match method {
        "home.snapshot" => home_snapshot(&state),
        "item.copy" => {
            let id = req_str(params, "id")?;
            let text = find_item_text(&state, &id)?
                .ok_or_else(|| BridgeError::new("Item not found"))?;
            copy_to_clipboard(&text)?;
            Ok(json!({ "ok": true }))
        }
        "item.delete" => {
            let id = req_str(params, "id")?;
            let mut deleted = false;
            if state.store.delete_dictation(&id)? {
                let _ = state.archive.delete_dictation(&id);
                state.memory.remove_source(MemorySourceType::Dictation, &id);
                state.refresh_has_any_dictation();
                deleted = true;
            } else if state.store.delete_memo(&id)? {
                let _ = state.archive.delete_memo(&id);
                state.memory.remove_source(MemorySourceType::Memo, &id);
                deleted = true;
            } else if state.store.delete_meeting(&id)? {
                let _ = state.archive.delete_meeting(&id);
                if let Ok(screens_dir) = state.paths.meeting_screens_session_dir(&id) {
                    let _ = std::fs::remove_dir_all(screens_dir);
                }
                state.memory.remove_source(MemorySourceType::Meeting, &id);
                deleted = true;
            }
            if deleted {
                state.push("feed.changed", Value::Null);
            }
            Ok(json!({ "ok": deleted }))
        }
        "clipboard.write" => {
            let text = req_str(params, "text")?;
            copy_to_clipboard(&text)?;
            Ok(json!({ "ok": true }))
        }
        "clipboard.read" => Ok(json!({ "text": read_clipboard_text() })),
        "app.exportDiagnostics" => {
            let out_path = export_diagnostics_zip(&state)?;
            let _ = reveal_in_explorer(&out_path);
            Ok(json!({ "ok": true }))
        }
        "app.openCommunity" => {
            let _ = open_url("https://discord.gg/resonant");
            Ok(json!({ "ok": true }))
        }
        "app.ready" => {
            replay_surface_state(&state, surface);
            Ok(json!({ "ok": true }))
        }
        "app.updateState" => Ok(json!({
            "available": false,
            "version": null,
            "displayVersion": env!("CARGO_PKG_VERSION"),
            "phase": null,
            "title": null,
            "subtitle": null,
            "canRelaunch": false,
        })),
        "app.checkForUpdates" => {
            let _ = open_url("https://www.onresonant.com/download?platform=windows&auto=0");
            Ok(json!({ "ok": true }))
        }
        "app.relaunchForUpdate" => Ok(json!({ "ok": false })),
        "vault.info" => {
            let s = state.settings.snapshot();
            let d_cnt = state.store.count_dictations().unwrap_or(0);
            let m_cnt = state.store.count_completed_meetings().unwrap_or(0);
            let memo_cnt = state.store.count_memos().unwrap_or(0);
            let mcp = state.mcp_manager.clients_snapshot(s.mcp_server_enabled);
            Ok(json!({
                "workspacePath": state.paths.data_root.to_string_lossy(),
                "dictationCount": d_cnt,
                "meetingCount": m_cnt,
                "memoCount": memo_cnt,
                "historyRetentionDays": s.history_retention_days,
                "mcpEnabled": s.mcp_server_enabled,
                "mcpActive": mcp.active,
            }))
        }
        "vault.reveal" => {
            let target = opt_str(params, "path")
                .map(PathBuf::from)
                .filter(|p| p.exists())
                .unwrap_or_else(|| state.paths.data_root.clone());
            let _ = reveal_in_explorer(&target);
            Ok(json!({ "ok": true }))
        }
        "vault.revealArchive" => {
            let _ = reveal_in_explorer(&state.paths.archive_dir);
            Ok(json!({ "ok": true }))
        }
        "import.sources" => {
            let local_app = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
            let app_data = std::env::var_os("APPDATA").map(PathBuf::from);
            let wispr_avail = app_data
                .as_ref()
                .map(|p| p.join("Wispr Flow").exists())
                .unwrap_or(false)
                || local_app
                    .as_ref()
                    .map(|p| p.join("Wispr Flow").exists())
                    .unwrap_or(false);
            let granola_avail = app_data
                .as_ref()
                .map(|p| p.join("Granola").exists())
                .unwrap_or(false);
            let zoom_avail = app_data
                .as_ref()
                .map(|p| p.join("Zoom").exists())
                .unwrap_or(false);
            let aqua_avail = local_app
                .as_ref()
                .map(|p| p.join("AquaVoice").exists())
                .unwrap_or(false);

            Ok(json!([
                {
                    "id": "wisprFlow",
                    "name": "Wispr Flow",
                    "kind": "dictations",
                    "available": wispr_avail,
                    "detail": if wispr_avail { "Local Wispr Flow data detected" } else { "Import dictations from transcript export" },
                    "needsKey": false,
                    "bundleId": "win.wispr-flow.exe"
                },
                {
                    "id": "fireflies",
                    "name": "Fireflies.ai",
                    "kind": "meetings",
                    "available": true,
                    "detail": "Requires Fireflies API key",
                    "needsKey": true,
                    "bundleId": null
                },
                {
                    "id": "granola",
                    "name": "Granola",
                    "kind": "meetings",
                    "available": granola_avail,
                    "detail": if granola_avail { "Granola local cache detected" } else { "Import exported transcripts (.md / .json)" },
                    "needsKey": false,
                    "bundleId": "win.granola.exe"
                },
                {
                    "id": "zoomLocal",
                    "name": "Zoom Local Transcripts",
                    "kind": "meetings",
                    "available": zoom_avail,
                    "detail": "Import VTT / TXT / SRT transcripts from Zoom",
                    "needsKey": false,
                    "bundleId": "win.zoom.exe"
                },
                {
                    "id": "aquaVoice",
                    "name": "Aqua Voice",
                    "kind": "dictations",
                    "available": aqua_avail,
                    "detail": "Import transcript history",
                    "needsKey": false,
                    "bundleId": null
                }
            ]))
        }
        "import.run" => {
            let source = req_str(params, "source")?;
            let files = pick_open_files(
                0,
                "Import Transcripts",
                &[FileDialogFilter {
                    name: "Transcripts (*.vtt, *.srt, *.md, *.txt, *.json)".to_string(),
                    spec: "*.vtt;*.srt;*.md;*.txt;*.json".to_string(),
                }],
                true,
            )
            .unwrap_or_default();
            if files.is_empty() {
                return Ok(json!({ "imported": 0, "skipped": 0 }));
            }
            let refs: Vec<&std::path::Path> = files.iter().map(|p| p.as_path()).collect();
            let push_state = Arc::clone(&state);
            let src_clone = source.clone();
            let res = import_transcript_files(&refs, &state.store, &state.archive, |mut p: ImportProgress| {
                p.source = src_clone.clone();
                push_state.push(
                    "import.progress",
                    serde_json::to_value(p).unwrap_or(Value::Null),
                );
            })
            .map_err(|e| BridgeError::new(e.to_string()))?;
            if res.imported > 0 {
                let _ = state.memory.reconcile_if_ready(&state.store);
                state.push("feed.changed", Value::Null);
            }
            Ok(serde_json::to_value(res).unwrap_or_else(|_| json!({ "imported": 0, "skipped": 0 })))
        }
        "org.createFolder" => {
            let name = req_str(params, "name")?;
            let item_id = opt_str(params, "itemId");
            let emoji = opt_str(params, "emoji");
            let folder =
                create_folder_with_emoji(&state.store, &name, item_id.as_deref(), emoji.as_deref())
                    .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "folderId": folder.id }))
        }
        "org.renameFolder" => {
            let folder_id = req_str(params, "folderId")?;
            let name = req_str(params, "name")?;
            let emoji_update = match params.get("emoji") {
                None => FolderEmojiUpdate::Keep,
                Some(Value::Null) => FolderEmojiUpdate::Set(None),
                Some(Value::String(raw)) => {
                    let trimmed = raw.trim();
                    if trimmed.is_empty() {
                        FolderEmojiUpdate::Set(None)
                    } else if let Some(valid) = normalize_folder_emoji(Some(trimmed)) {
                        FolderEmojiUpdate::Set(Some(valid))
                    } else {
                        FolderEmojiUpdate::Keep
                    }
                }
                Some(_) => FolderEmojiUpdate::Keep,
            };
            rename_folder_with_emoji(&state.store, &folder_id, &name, emoji_update)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.deleteFolder" => {
            let folder_id = req_str(params, "folderId")?;
            delete_folder(&state.store, &folder_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.addToFolder" => {
            let item_id = req_str(params, "itemId")?;
            let folder_id = req_str(params, "folderId")?;
            add_to_folder(&state.store, &item_id, &folder_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.removeFromFolder" => {
            let item_id = req_str(params, "itemId")?;
            let _folder_id = opt_str(params, "folderId");
            remove_from_folder(&state.store, &item_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.setTags" => {
            let item_id = req_str(params, "itemId")?;
            let raw_tags = params
                .get("tags")
                .and_then(Value::as_array)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let tags: Vec<String> = raw_tags
                .iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect();
            let normalized = set_item_tags(&state.store, &item_id, &tags)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let _ = normalized;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.autoTag" => {
            let item_id = req_str(params, "itemId")?;
            let snap_items = build_feed_items(&state)?;
            let Some(item) = snap_items.iter().find(|i| i.id == item_id) else {
                return Err(BridgeError::new("Item not found"));
            };
            let existing_tags = item.tags.clone();
            let suggested = auto_tags(
                &item.title,
                &item.text,
                item.app_name.as_deref(),
                item.bundle_id.as_deref(),
                item.url.as_deref(),
                &item.kind,
            );
            let final_tags = if suggested.is_empty() {
                existing_tags
            } else {
                let mut merged = existing_tags;
                for t in suggested {
                    if !merged.iter().any(|e| e.eq_ignore_ascii_case(&t)) {
                        merged.push(t);
                    }
                }
                set_item_tags(&state.store, &item_id, &merged)
                    .map_err(|e| BridgeError::new(e.to_string()))?
            };
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "tags": final_tags }))
        }
        "org.setSidebarOrder" => {
            let sec_str = req_str(params, "section")?;
            let section = SidebarSection::parse(&sec_str)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let sort = match opt_str(params, "sort") {
                Some(ref raw) => Some(
                    SidebarSortMode::parse(raw)
                        .ok_or_else(|| BridgeError::new("Malformed parameters"))?,
                ),
                None => None,
            };
            let order_vec: Option<Vec<String>> = params
                .get("order")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(String::from)
                        .collect()
                });
            let updated = set_sidebar_order(
                &state.store,
                section,
                sort,
                order_vec.as_deref(),
            )
            .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({
                "ok": true,
                "sidebarOrder": updated,
            }))
        }
        "org.setHidden" => {
            let sec_str = req_str(params, "section")?;
            let section = SidebarSection::parse(&sec_str)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let hidden = params
                .get("hidden")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let keys: Vec<String> = params
                .get("keys")
                .and_then(Value::as_array)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?
                .iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect();
            let updated = set_hidden(&state.store, section, &keys, hidden)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({
                "ok": true,
                "sidebarOrder": updated,
            }))
        }
        "org.deleteTag" => {
            let name = req_str(params, "name")?;
            delete_tag(&state.store, &name)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.hideEntity" => {
            let kind = req_str(params, "kind")?;
            let key = req_str(params, "key")?;
            let hidden = params
                .get("hidden")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let section = match kind.as_str() {
                "company" => SidebarSection::Companies,
                "person" => SidebarSection::People,
                _ => return Err(BridgeError::new("Malformed parameters")),
            };
            let _ = set_hidden(&state.store, section, &[key], hidden)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.mergePeople" => {
            let primary_key = req_str(params, "primaryKey")?;
            let source_keys = parse_str_array(params, "sourceKeys", true)?;
            let display_name = opt_str(params, "displayName");
            let rejected_keys = parse_str_array(params, "rejectedKeys", false)?;
            let res = merge_people(
                &state,
                &primary_key,
                &source_keys,
                display_name.as_deref(),
                &rejected_keys,
            )
            .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            state.push(
                "voice.enrollState",
                serde_json::to_value(state.voice_status_dto()).unwrap_or(Value::Null),
            );
            Ok(res)
        }
        "org.undoMergePeople" => {
            let undo_token = req_str(params, "undoToken")?;
            let res = undo_merge_people(&state, &undo_token)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            if res.get("restored").and_then(Value::as_bool) == Some(true) {
                state.push("feed.changed", Value::Null);
                state.push(
                    "voice.enrollState",
                    serde_json::to_value(state.voice_status_dto()).unwrap_or(Value::Null),
                );
            }
            Ok(res)
        }
        "org.unmergePersonAlias" => {
            let primary_key = req_str(params, "primaryKey")?;
            let alias_key = req_str(params, "aliasKey")?;
            let res = unmerge_person_alias(&state, &primary_key, &alias_key)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            if res.get("changed").and_then(Value::as_bool) == Some(true) {
                state.push("feed.changed", Value::Null);
                state.push(
                    "voice.enrollState",
                    serde_json::to_value(state.voice_status_dto()).unwrap_or(Value::Null),
                );
            }
            Ok(res)
        }
        "org.dismissPersonMerge" => {
            let keys = parse_str_array(params, "keys", true)?;
            let res =
                dismiss_person_merge(&state, &keys).map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(res)
        }
        "org.renameTag" => {
            let old_name = req_str(params, "oldName")?;
            let new_name = req_str(params, "newName")?;
            rename_tag(&state.store, &old_name, &new_name)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.mergeCompanies" => {
            let from_id = req_str(params, "fromId")?;
            let into_id = req_str(params, "intoId")?;
            merge_companies(&state.store, &from_id, &into_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.setSelf" => {
            let email = req_str(params, "email")?;
            let is_self = params
                .get("isSelf")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            state.settings.update(|s| {
                s.set_self_email(&email, is_self);
            })?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.dismissFilingSuggestion" => {
            let meeting_id = req_str(params, "meetingId")?;
            dismiss_filing_suggestion(&state.store, &meeting_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.dismissRuleOffer" => {
            let company_id = req_str(params, "companyId")?;
            dismiss_rule_offer(&state.store, &company_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.dismissPersonLink" => {
            let company_id = req_str(params, "companyId")?;
            let email = req_str(params, "email")?;
            dismiss_person_link(&state.store, &company_id, &email)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "ui.setSidebarPrefs" => {
            let mut patch = serde_json::Map::new();
            if let Some(arr) = params.get("collapsedSections") {
                patch.insert("sidebarCollapsedSections".to_string(), arr.clone());
            }
            if let Some(arr) = params.get("hiddenShortcuts") {
                patch.insert("sidebarHiddenShortcuts".to_string(), arr.clone());
            }
            if !patch.is_empty() {
                state.settings.apply_settings_patch(&Value::Object(patch))?;
                state.push(
                    "settings.changed",
                    serde_json::to_value(state.full_settings_dto()).unwrap_or(Value::Null),
                );
            }
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.addRule" => {
            let folder_id = req_str(params, "folderId")?;
            let kind = req_str(params, "kind")?;
            let value = req_str(params, "value")?;
            let rule = add_rule(&state.store, &folder_id, &kind, &value)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.person_merges.invalidate_undo_snapshots();
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "folderId": rule.folder_id, "ruleId": rule.id }))
        }
        "org.removeRule" => {
            let rule_id = req_str(params, "ruleId")?;
            let removed = remove_rule(&state.store, &rule_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            if removed {
                state.person_merges.invalidate_undo_snapshots();
            }
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.setEntityRule" => {
            let kind = req_str(params, "kind")?;
            let value = req_str(params, "value")?;
            let folder_id = opt_str(params, "folderId");
            let apply_to_existing = params.get("applyToExisting").and_then(|v| v.as_bool());
            let max_affected_count = params
                .get("maxAffectedCount")
                .and_then(|v| v.as_u64())
                .and_then(|n| usize::try_from(n).ok());
            let user_email = state.settings.snapshot().user_email;
            let outcome = set_entity_rule(
                &state.store,
                &kind,
                &value,
                folder_id.as_deref(),
                apply_to_existing,
                max_affected_count,
                user_email.as_deref(),
            )
            .map_err(|e| BridgeError::new(e.to_string()))?;
            if outcome.changed {
                state.person_merges.invalidate_undo_snapshots();
                state.push("feed.changed", Value::Null);
            }
            let mut body = json!({
                "ok": true,
                "changed": outcome.changed,
                "filedCount": outcome.filed_count,
                "ruleUndo": outcome.rule_undo,
            });
            if let Some(conf) = outcome.confirmation_required {
                body["confirmationRequired"] = Value::Bool(conf);
            }
            if let Some(cnt) = outcome.affected_count {
                body["affectedCount"] = json!(cnt);
            }
            Ok(body)
        }
        "org.undoEntityRule" => {
            let undo: EntityRuleUndo = serde_json::from_value(Value::Object(params.clone()))
                .map_err(|_| BridgeError::new("Malformed parameters"))?;
            let outcome =
                undo_entity_rule(&state.store, &undo).map_err(|e| BridgeError::new(e.to_string()))?;
            if outcome.changed {
                state.person_merges.invalidate_undo_snapshots();
                state.push("feed.changed", Value::Null);
            }
            Ok(json!({
                "ok": true,
                "changed": outcome.changed,
                "restoredCount": outcome.restored_count,
            }))
        }
        "org.setPersonCompany"
        | "org.addCompanyDomain"
        | "org.removeCompanyDomain"
        | "org.undoCompanyLink" => {
            // Say so instead of reporting a change that was never saved.
            Err(BridgeError::new(
                "Changing who or what belongs to a company isn\u{2019}t available on Windows yet.",
            ))
        }
        "icons.native" => {
            let bids: Vec<String> = params
                .get("bundleIds")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(String::from)
                        .collect()
                })
                .unwrap_or_default();
            let mut map = serde_json::Map::new();
            for bid in bids {
                if let Some(url) = icon_data_url_for_app(&bid) {
                    map.insert(bid, Value::String(url));
                }
            }
            Ok(Value::Object(map))
        }
        "icons.domains" => Ok(json!({})),
        "icons.people" => Ok(json!({})),
        "window.drag" => {
            state.emit_host(HostEvent::DragWindow(surface));
            Ok(json!({ "ok": true }))
        }
        "window.zoom" => {
            state.emit_host(HostEvent::ZoomWindow(surface));
            Ok(json!({ "ok": true }))
        }
        "workspace.clear" => {
            state.cancel_pending_auth();
            let next_gen = state.clear_workspace_store_serialized()?;
            state.emit_host(HostEvent::SyncGeneration(next_gen));
            state.has_any_dictation.store(false, Ordering::Relaxed);
            state.archive.clear_all()?;
            let _ = std::fs::remove_dir_all(&state.paths.meeting_screens_dir);
            let _ = std::fs::create_dir_all(&state.paths.meeting_screens_dir);
            state.memory.clear_for_workspace_wipe()?;
            let _ = state.voice_enrollment.clear_voiceprints();
            let _ = state.voice_enrollment.delete_self_profile();
            state.person_merges.invalidate_undo_snapshots();
            let _ = ensure_built_in_folders(&state.store);
            state.push("feed.changed", Value::Null);
            state.push(
                "voice.enrollState",
                serde_json::to_value(state.voice_status_dto()).unwrap_or(Value::Null),
            );
            Ok(json!({ "ok": true }))
        }
        "memo.record" => {
            let res = Arc::clone(&state)
                .start_dictation("memo")
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "memo.stop" => {
            let res = Arc::clone(&state)
                .stop_dictation()
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        _ => Err(BridgeError::new("Unhandled home bridge method")),
    }
}

fn replay_surface_state(state: &Arc<AppState>, surface: Surface) {
    match surface {
        Surface::Main => {
            state.push_to(
                Surface::Main,
                "models.changed",
                serde_json::to_value(state.models_snapshot()).unwrap_or(Value::Null),
            );
            state.push_to(
                Surface::Main,
                "voice.enrollState",
                serde_json::to_value(state.voice_status_dto()).unwrap_or(Value::Null),
            );
            let rec_payload = {
                let d = state.dictation.lock().expect("dictation lock poisoned");
                json!({
                    "isRecording": d.is_recording,
                    "startedAt": d.started_at_iso,
                    "source": if d.is_recording { Some(d.mode.clone()) } else { None },
                    "micName": d.active_mic_name,
                })
            };
            state.push_to(Surface::Main, "recording.changed", rec_payload);
            state.push_to(Surface::Main, "meeting.changed", Value::Null);
            if let Some(pending_route) = state
                .pending_main_route
                .lock()
                .ok()
                .and_then(|mut g| g.take())
            {
                state.push_to(Surface::Main, "nav.open", pending_route);
            }
            if let Some(pending) = state.command_pairing.pending_pairing() {
                if let Ok(val) = serde_json::to_value(pending) {
                    state.push_to(Surface::Main, "commands.pairing", val);
                }
            }
        }
        Surface::Companion => {
            let mode = state
                .companion
                .lock()
                .map(|c| c.mode.wire().to_string())
                .unwrap_or_else(|_| "closed".to_string());
            if mode != "closed" {
                state.push_to(
                    Surface::Companion,
                    "companion.mode",
                    json!({ "mode": mode }),
                );
            }
            state.push_to(Surface::Companion, "meeting.changed", Value::Null);
        }
        Surface::Onboarding => {
            state.push_to(
                Surface::Onboarding,
                "onboarding.changed",
                serde_json::to_value(state.onboarding_snapshot_dto()).unwrap_or(Value::Null),
            );
        }
        Surface::Auth => {}
    }
}

fn find_item_text(state: &AppState, id: &str) -> Result<Option<String>, BridgeError> {
    if let Some(d) = state.store.get_dictation(id)? {
        return Ok(Some(d.text));
    }
    if let Some(m) = state.store.get_memo(id)? {
        return Ok(Some(m.text));
    }
    if let Some(mtg) = state.store.get_meeting(id)? {
        let mut sections = Vec::new();
        if let Some(ref s) = mtg.summary {
            if !s.trim().is_empty() {
                sections.push(s.clone());
            }
        }
        if let Some(ref notes) = mtg.enhanced_notes {
            if !notes.trim().is_empty() {
                sections.push(notes.clone());
            }
        }
        if let Some(ref tr) = mtg.refined_transcript_md.or(mtg.transcript_md) {
            if !tr.trim().is_empty() {
                sections.push(tr.clone());
            }
        }
        if sections.is_empty() {
            sections.push(mtg.title);
        }
        return Ok(Some(sections.join("\n\n")));
    }
    Ok(None)
}

pub fn build_feed_items(state: &AppState) -> Result<Vec<Item>, BridgeError> {
    let mut items = Vec::new();
    for d in state.store.list_dictations(Some(400))? {
        let kind = if d.mode == "command" {
            "command"
        } else {
            "dictation"
        };
        let (reply_text, command_steps) = if d.mode == "command" {
            d.context_json
                .as_deref()
                .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
                .map(|val| {
                    let reply = val
                        .get("commandReply")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToOwned::to_owned);
                    let steps = val
                        .get("commandSteps")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(ToOwned::to_owned)
                                .collect::<Vec<String>>()
                        })
                        .filter(|v| !v.is_empty());
                    (reply, steps)
                })
                .unwrap_or((None, None))
        } else {
            (None, None)
        };
        items.push(Item {
            id: d.id,
            kind: kind.to_string(),
            title: d.title,
            text: d.text,
            date: d.created_at,
            app_name: d.app_name,
            bundle_id: d.bundle_id,
            url: d.url,
            duration_seconds: Some(d.duration_seconds),
            word_count: Some(d.word_count),
            folder_path: d.folder_path,
            people: Vec::new(),
            company_ids: Vec::new(),
            folder_ids: Vec::new(),
            tags: d.tags,
            suggestions: Vec::new(),
            filed_reason: None,
            notes_preview: None,
            has_notes: false,
            has_transcript: false,
            calendar_event_id: None,
            can_continue: None,
            reply_text,
            command_steps,
        });
    }
    for m in state.store.list_memos(None)? {
        items.push(Item {
            id: m.id,
            kind: "memo".to_string(),
            title: m.title,
            text: m.text,
            date: m.created_at,
            app_name: None,
            bundle_id: None,
            url: None,
            duration_seconds: Some(m.duration_seconds),
            word_count: Some(m.word_count),
            folder_path: None,
            people: Vec::new(),
            company_ids: Vec::new(),
            folder_ids: Vec::new(),
            tags: m.tags,
            suggestions: Vec::new(),
            filed_reason: None,
            notes_preview: None,
            has_notes: false,
            has_transcript: false,
            calendar_event_id: None,
            can_continue: None,
            reply_text: None,
            command_steps: None,
        });
    }
    for mtg in state.store.list_completed_meetings(None)? {
        let preview_str = crate::meetings::summary_gist::feed_preview(
            mtg.summary.as_deref(),
            mtg.enhanced_notes.as_deref(),
            mtg.user_notes.as_deref(),
            mtg.post_meeting_notes.as_deref(),
            &mtg.title,
        );
        let notes_preview = (!preview_str.is_empty()).then_some(preview_str);
        let has_body_notes = [
            mtg.enhanced_notes.as_deref(),
            mtg.user_notes.as_deref(),
            mtg.post_meeting_notes.as_deref(),
        ]
        .into_iter()
        .flatten()
        .any(|s| !s.trim().is_empty());
        let has_notes = notes_preview.is_some() || has_body_notes || !mtg.action_items.is_empty();
        let has_transcript = mtg.word_count > 0
            || mtg
                .refined_transcript_md
                .as_deref()
                .is_some_and(|t| !t.trim().is_empty())
            || mtg
                .transcript_md
                .as_deref()
                .is_some_and(|t| !t.trim().is_empty());
        let clean_summary = crate::meetings::summary_gist::cleaned_non_empty(mtg.summary.as_deref())
            .filter(|s| !crate::meetings::summary_gist::is_synthetic_noise(s, Some(&mtg.title)));
        let preview = notes_preview
            .clone()
            .or(clean_summary)
            .or(mtg.enhanced_notes.clone())
            .or(mtg.transcript_md.clone())
            .unwrap_or_default();
        let mut folder_ids = Vec::new();
        if let Some(fid) = mtg.folder_id {
            folder_ids.push(fid);
        }
        let can_continue = mtg.active_jsonl_path.is_none();
        items.push(Item {
            id: mtg.id,
            kind: "meeting".to_string(),
            title: mtg.title,
            text: preview,
            date: mtg.started_at,
            app_name: mtg.app_name,
            bundle_id: None,
            url: mtg.conferencing_url,
            duration_seconds: Some(mtg.duration_seconds),
            word_count: Some(mtg.word_count),
            folder_path: None,
            people: mtg.people,
            company_ids: Vec::new(),
            folder_ids,
            tags: mtg.tags,
            suggestions: Vec::new(),
            filed_reason: None,
            notes_preview,
            has_notes,
            has_transcript,
            calendar_event_id: mtg.calendar_event_id,
            can_continue: Some(can_continue),
            reply_text: None,
            command_steps: None,
        });
    }
    items.sort_by(|a, b| b.date.cmp(&a.date));
    Ok(items)
}

pub fn home_snapshot(state: &AppState) -> Result<Value, BridgeError> {
    let s = state.settings.snapshot();
    let _ = auto_file_meetings(&state.store, s.user_email.as_deref());
    let folders = ensure_built_in_folders(&state.store)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let rules = state
        .store
        .list_filing_rules()
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let autofile_meta = state
        .store
        .list_meeting_autofile_meta()
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let sidebar_order =
        load_sidebar_order(&state.store).map_err(|e| BridgeError::new(e.to_string()))?;
    let org_ctx =
        OrgGraphContext::load_from_store(&state.store).map_err(|e| BridgeError::new(e.to_string()))?;

    let mut items = build_feed_items(state)?;
    let org = organize_feed_items_with_context(
        &mut items,
        &folders,
        &rules,
        &autofile_meta,
        s.user_email.as_deref(),
        sidebar_order,
        24,
        None,
        &org_ctx,
    );

    let today_local = Local::now().format("%Y-%m-%d").to_string();
    let mut words_today: i64 = 0;
    let mut dictation_cnt: usize = 0;
    let mut command_cnt: usize = 0;
    let mut memo_cnt: usize = 0;
    let mut meeting_cnt: usize = 0;

    for it in &items {
        match it.kind.as_str() {
            "dictation" => dictation_cnt += 1,
            "command" => command_cnt += 1,
            "memo" => memo_cnt += 1,
            "meeting" => meeting_cnt += 1,
            _ => {}
        }
        if it.date.starts_with(&today_local) {
            words_today += it.word_count.unwrap_or(0);
        }
    }

    let first_name = s
        .user_display_name
        .as_deref()
        .and_then(|n| n.split_whitespace().next())
        .map(String::from);

    let (is_recording, started_at, active_mic_name, active_audio_source) = match state.dictation.lock() {
        Ok(d) => (
            d.is_recording,
            d.started_at_iso.clone(),
            d.active_mic_name.clone(),
            if d.is_recording {
                Some(d.mode.clone())
            } else {
                None
            },
        ),
        Err(_) => (false, None, None, None),
    };

    let self_emails = s.effective_self_emails();

    Ok(json!({
        "firstName": first_name,
        "wordsToday": words_today.max(0),
        "counts": {
            "dictation": dictation_cnt,
            "meeting": meeting_cnt,
            "memo": memo_cnt,
            "command": command_cnt,
        },
        "items": items,
        "folders": org.folders,
        "rules": org.rules,
        "people": org.people,
        "companies": org.companies,
        "hiddenPeople": org.hidden_people,
        "hiddenCompanies": org.hidden_companies,
        "tags": org.tags,
        "selfEmails": self_emails,
        "ownDomains": org.own_domains,
        "sidebarOrder": org.sidebar_order,
        "sidebarCollapsedSections": s.sidebar_collapsed_sections,
        "sidebarHiddenShortcuts": s.sidebar_hidden_shortcuts,
        "isRecording": is_recording,
        "recordingStartedAt": started_at,
        "activeMicName": active_mic_name,
        "activeAudioSource": active_audio_source,
    }))
}

fn export_diagnostics_zip(state: &AppState) -> Result<PathBuf, BridgeError> {
    std::fs::create_dir_all(&state.paths.logs_dir)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let ts = Utc::now().format("%Y%m%d-%H%M%S").to_string();
    let safe_name = sanitize_filename_component(&format!("resonant-diagnostics-{ts}.zip"))
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let out_path = state.paths.logs_dir.join(safe_name);

    let file = std::fs::File::create(&out_path)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    let mut zip = zip::ZipWriter::new(file);
    let opts = SimpleFileOptions::default();

    let ps = state.settings.snapshot();
    let s = state.full_settings_dto();
    let has_webhook_secret = !s.meeting_webhook_secret.is_empty();
    let posthog_id = diagnostic_posthog_id(state, &ps);
    let sanitized_settings = json!({
        "platform": "windows",
        "hipaaMode": s.hipaa_mode,
        "analyticsEnabled": s.analytics_enabled,
        "postHogId": posthog_id,
        "selectedModelId": ps.selected_model_id,
        "transcriptionLanguage": s.transcription_language,
        "primedLanguages": s.primed_languages,
        "meetingTranscriptionBackend": ps.meeting_transcription_backend,
        "hotkeyMode": s.hotkey_mode,
        "hotkeyTrigger": s.hotkey_trigger,
        "pasteDeliveryMode": s.paste_delivery_mode,
        "dictationIndicatorStyle": s.dictation_indicator_style,
        "meetingIndicatorStyle": s.meeting_indicator_style,
        "aiProcessingMode": ps.ai_processing_mode,
        "aiByokProvider": ps.ai_byok_provider,
        "aiByokModel": ps.ai_byok_model,
        "aiByokBaseUrl": sanitize_url_for_diagnostics(&ps.ai_byok_base_url),
        "localAIProviderPreset": ps.local_ai_provider_preset,
        "localAIEndpointUrl": sanitize_url_for_diagnostics(&ps.local_ai_endpoint_url),
        "localAIModelName": ps.local_ai_model_name,
        "meetingWebhookEnabled": s.meeting_webhook_enabled,
        "meetingWebhookURL": sanitize_url_for_diagnostics(&s.meeting_webhook_url),
        "hasWebhookSecret": has_webhook_secret,
        "aiCommandsEnabled": s.ai_commands_enabled,
        "aiCommandWebhooksCount": ps.ai_command_webhooks.len(),
        "localAPIEnabled": s.local_api_enabled,
        "localAPIPort": s.local_api_port,
        "historyRetentionDays": s.history_retention_days,
        "saveAudioEnabled": s.save_audio_enabled,
        "meetingSaveAudio": s.meeting_save_audio,
    });
    let settings_json = serde_json::to_vec_pretty(&sanitized_settings).unwrap_or_default();
    zip.start_file("settings_sanitized.json", opts)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    zip.write_all(&settings_json)
        .map_err(|e| BridgeError::new(e.to_string()))?;

    let summary_json = serde_json::to_vec_pretty(&json!({
        "platform": "windows",
        "version": env!("CARGO_PKG_VERSION"),
        "arch": std::env::consts::ARCH,
        "postHogId": posthog_id,
        "dictationCount": state.store.count_dictations().unwrap_or(0),
        "meetingCount": state.store.count_completed_meetings().unwrap_or(0),
        "memoCount": state.store.count_memos().unwrap_or(0),
        "models": state.models_snapshot(),
    }))
    .unwrap_or_default();
    zip.start_file("runtime_summary.json", opts)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    zip.write_all(&summary_json)
        .map_err(|e| BridgeError::new(e.to_string()))?;

    let (report_filename, report_body) = build_support_diagnostic_report(state, Utc::now());
    let entry_name = format!("logs/{report_filename}");
    zip.start_file(&entry_name, opts)
        .map_err(|e| BridgeError::new(e.to_string()))?;
    zip.write_all(report_body.as_bytes())
        .map_err(|e| BridgeError::new(e.to_string()))?;

    zip.finish().map_err(|e| BridgeError::new(e.to_string()))?;
    Ok(out_path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::diagnostics::{sanitize_log_text, sanitize_log_text_with_extra_keys};

    #[test]
    fn diagnostics_scrubs_webhook_urls_and_log_tokens() {
        assert_eq!(
            sanitize_url_for_diagnostics("https://user:pass@hooks.example.com:8443/services/T123/secret?tok=abc"),
            "https://hooks.example.com:8443/[REDACTED]"
        );
        let scrubbed = sanitize_log_text(
            "POST https://alice:secret_pw@hooks.slack.com/services/T1/B2/very_secret_path \
             Authorization: Bearer abc.def.ghi sk-ant-secret123 webhook?token=xyz_99 \
             {\"token\":\"tok_json_1\",\"apiKey\":\"ak_json_2\",\"password\": \"pw\\\"esc\\\"3\"} \
             jwt=eyJhbGciOiJIUzI1NiJ9.payload.sig\n\
             Cookie: sid=\"alpha\"; session=bravo; theme=light\n\
             {\"cookie\":\"sid=\\\"alpha\\\"; session=bravo\",\"ok\":true}\n\
             Set-Cookie: session=third_cookie; HttpOnly; Secure",
        );
        assert!(!scrubbed.contains("alice:secret_pw"));
        assert!(!scrubbed.contains("very_secret_path"));
        assert!(!scrubbed.contains("abc.def.ghi"));
        assert!(!scrubbed.contains("secret123"));
        assert!(!scrubbed.contains("xyz_99"));
        assert!(!scrubbed.contains("tok_json_1"));
        assert!(!scrubbed.contains("ak_json_2"));
        assert!(!scrubbed.contains("pw\\\"esc\\\"3"));
        assert!(!scrubbed.contains("esc"));
        assert!(!scrubbed.contains("payload.sig"));
        assert!(!scrubbed.contains("alpha"));
        assert!(!scrubbed.contains("bravo"));
        assert!(!scrubbed.contains("third_cookie"));
        assert!(scrubbed.contains("\"ok\":true"));
        assert!(scrubbed.contains("hooks.slack.com/[REDACTED]"));

        let custom_scrubbed = sanitize_log_text_with_extra_keys(
            "X-Agent-Credential: my-super-secret-value {\"X-Thread-Auth\": \"hdr-999\"} ok=true",
            &["X-Agent-Credential".to_string(), "X-Thread-Auth".to_string()],
        );
        assert!(!custom_scrubbed.contains("my-super-secret-value"));
        assert!(!custom_scrubbed.contains("hdr-999"));
        assert!(custom_scrubbed.contains("ok=true"));
    }

    #[test]
    fn org_merge_and_gap3_rpc_handlers_persist_end_to_end() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let state = rt.block_on(async {
            AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap()
        });

        state
            .store
            .insert_memo(&crate::db::MemoRecord {
                id: "memo-1".into(),
                title: "M".into(),
                text: "hello".into(),
                created_at: "2026-12-01T10:00:00Z".into(),
                duration_seconds: 1.0,
                word_count: 1,
                audio_path: None,
                tags: vec!["OldTag".into()],
            })
            .unwrap();

        rt.block_on(async {
            let merge_p = serde_json::from_value::<Map<String, Value>>(json!({
                "primaryKey": "alice@acme.com",
                "sourceKeys": ["alice@personal.com"],
                "displayName": "Alice A"
            }))
            .unwrap();
            let merged = handle(Arc::clone(&state), Surface::Main, "org.mergePeople", &merge_p)
                .await
                .unwrap();
            assert_eq!(merged["ok"], json!(true));
            let token = merged["undoToken"].as_str().unwrap().to_string();

            let rename_p = serde_json::from_value::<Map<String, Value>>(json!({
                "oldName": "OldTag",
                "newName": "NewTag"
            }))
            .unwrap();
            let renamed = handle(Arc::clone(&state), Surface::Main, "org.renameTag", &rename_p)
                .await
                .unwrap();
            assert_eq!(renamed["ok"], json!(true));
            assert_eq!(state.store.list_memos(None).unwrap()[0].tags, vec!["NewTag"]);

            let co_p = serde_json::from_value::<Map<String, Value>>(json!({
                "fromId": "co_dom_sub.io",
                "intoId": "co_dom_acme.com"
            }))
            .unwrap();
            let co_res = handle(Arc::clone(&state), Surface::Main, "org.mergeCompanies", &co_p)
                .await
                .unwrap();
            assert_eq!(co_res["ok"], json!(true));
            assert_eq!(state.store.list_company_profiles().unwrap().len(), 1);

            let dismiss_f = serde_json::from_value::<Map<String, Value>>(json!({
                "meetingId": "mtg-1"
            }))
            .unwrap();
            assert_eq!(
                handle(
                    Arc::clone(&state),
                    Surface::Main,
                    "org.dismissFilingSuggestion",
                    &dismiss_f
                )
                .await
                .unwrap()["ok"],
                json!(true)
            );
            assert!(
                state
                    .store
                    .list_dismissed_filing_suggestions()
                    .unwrap()
                    .contains("mtg-1")
            );

            // Undo was invalidated by org.mergeCompanies (returns restored: false safely without corrupting).
            let undo_p =
                serde_json::from_value::<Map<String, Value>>(json!({ "undoToken": token }))
                    .unwrap();
            let undo_res =
                handle(Arc::clone(&state), Surface::Main, "org.undoMergePeople", &undo_p)
                    .await
                    .unwrap();
            assert_eq!(undo_res["restored"], json!(false));
            assert_eq!(state.store.list_person_profiles().unwrap().len(), 1);
        });
    }

    #[test]
    fn build_feed_items_upgrades_legacy_noise_and_respects_mac_has_notes_rule() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let state = rt.block_on(async {
            AppState::new(
                crate::paths::AppPaths::from_root(tmp.path()),
                tokio::runtime::Handle::current(),
            )
            .unwrap()
        });

        let make_meeting = |id: &str, title: &str| crate::db::MeetingRecord {
            id: id.to_string(),
            title: title.to_string(),
            started_at: "2026-12-01T10:00:00Z".to_string(),
            ended_at: Some("2026-12-01T10:23:00Z".to_string()),
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 1380.0,
            word_count: 420,
            app_name: None,
            conferencing_url: None,
            organizer: None,
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: None,
            enhanced_notes: None,
            user_notes: None,
            post_meeting_notes: None,
            action_items: Vec::new(),
            bookmarks: Vec::new(),
            people: Vec::new(),
            transcript_md: None,
            refined_transcript_md: None,
            speaker_aliases: std::collections::HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: Vec::new(),
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        };

        let mut upgraded = make_meeting("mtg-upgrade", "Creator Call");
        upgraded.summary = Some(
            "Creator Call with Jordan Lee, alex@example.com (23m) focused on work, company, get, out."
                .to_string(),
        );
        upgraded.enhanced_notes = Some(
            "## Affiliate terms\n- **Terms:** 20% recurring partner split [02:10]\n\n## Onboarding\n- **Launch:** Self-serve partner portal [08:40]\n\n## Next Steps\n- [ ] Send agreement"
                .to_string(),
        );
        state.store.insert_meeting(&upgraded).unwrap();

        let mut noisy_only = make_meeting("mtg-noisy", "Sam x Alex {UDR}");
        noisy_only.summary = Some(
            "Meeting · Nov 30 at 9:07 AM with Speaker 1, Them, Alex (34m) focused on get, need, build, hmm."
                .to_string(),
        );
        state.store.insert_meeting(&noisy_only).unwrap();

        let mut body_only = make_meeting("mtg-body", "Sync");
        body_only.user_notes = Some("## Overview".to_string());
        state.store.insert_meeting(&body_only).unwrap();

        let items = build_feed_items(&state).unwrap();
        let up_item = items.iter().find(|i| i.id == "mtg-upgrade").unwrap();
        assert_eq!(
            up_item.notes_preview.as_deref(),
            Some("Affiliate terms · Onboarding")
        );
        assert!(up_item.has_notes);

        let noisy_item = items.iter().find(|i| i.id == "mtg-noisy").unwrap();
        assert_eq!(noisy_item.notes_preview, None);
        assert!(!noisy_item.has_notes);

        let body_item = items.iter().find(|i| i.id == "mtg-body").unwrap();
        assert_eq!(body_item.notes_preview, None);
        assert!(body_item.has_notes);
    }
}
