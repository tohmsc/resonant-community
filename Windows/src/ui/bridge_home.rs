use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;

use chrono::{Local, Utc};
use serde_json::{json, Map, Value};
use zip::write::SimpleFileOptions;

use crate::app_state::{AppState, HostEvent, Surface};
use crate::importers::{import_transcript_files, ImportProgress};
use crate::memory::MemorySourceType;
use crate::organization::{
    add_rule, add_to_folder, auto_file_meetings, auto_tags, create_folder, delete_folder,
    delete_tag, ensure_built_in_folders, load_sidebar_order, organize_feed_items,
    remove_from_folder, remove_rule, rename_folder, set_entity_rule, set_hidden, set_item_tags,
    set_sidebar_order, undo_entity_rule, EntityRuleUndo, Item, SidebarSection, SidebarSortMode,
};
use crate::paths::sanitize_filename_component;
use crate::ui::bridge::{opt_str, req_str, BridgeError};
use crate::win32::icons::icon_data_url_for_app;
use crate::win32::paste::{copy_to_clipboard, read_clipboard_text};
use crate::win32::shell::{open_url, pick_open_files, reveal_in_explorer, FileDialogFilter};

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
                deleted = true;
            } else if state.store.delete_memo(&id)? {
                let _ = state.archive.delete_memo(&id);
                state.memory.remove_source(MemorySourceType::Memo, &id);
                deleted = true;
            } else if state.store.delete_meeting(&id)? {
                let _ = state.archive.delete_meeting(&id);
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
            let folder = create_folder(&state.store, &name, item_id.as_deref())
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "folderId": folder.id }))
        }
        "org.renameFolder" => {
            let folder_id = req_str(params, "folderId")?;
            let name = req_str(params, "name")?;
            rename_folder(&state.store, &folder_id, &name)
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
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true }))
        }
        "org.renameTag"
        | "org.mergeCompanies"
        | "org.setSelf"
        | "org.dismissFilingSuggestion"
        | "org.dismissRuleOffer"
        | "org.dismissPersonLink" => {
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
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "folderId": rule.folder_id, "ruleId": rule.id }))
        }
        "org.removeRule" => {
            let rule_id = req_str(params, "ruleId")?;
            let _ = remove_rule(&state.store, &rule_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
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
            let company_id = opt_str(params, "companyId");
            state.push("feed.changed", Value::Null);
            Ok(json!({ "ok": true, "companyId": company_id, "changed": false, "undo": Value::Null }))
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
            let next_gen = state.bump_generation();
            state.emit_host(HostEvent::SyncGeneration(next_gen));
            state.store.clear_all()?;
            state.archive.clear_all()?;
            state.memory.clear_for_workspace_wipe()?;
            let _ = state.voice_enrollment.clear_voiceprints();
            let _ = state.voice_enrollment.delete_self_profile();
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

fn clean_notes_preview(raw: &str) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    for raw_line in raw.lines() {
        let mut line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        line = line.trim_start_matches('#').trim_start();
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "• "] {
            if let Some(rest) = line.strip_prefix(prefix) {
                line = rest.trim_start();
                break;
            }
        }
        let cleaned: String = line.chars().filter(|&c| c != '*' && c != '`').collect();
        let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
        if !collapsed.is_empty() {
            parts.push(collapsed);
        }
    }
    let joined = parts.join(" · ");
    if joined.is_empty() {
        return None;
    }
    let mut out = String::new();
    for (idx, ch) in joined.chars().enumerate() {
        if idx >= 199 {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    Some(out)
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
            reply_text: None,
            command_steps: None,
        });
    }
    for mtg in state.store.list_completed_meetings(None)? {
        let raw_notes = [
            mtg.summary.as_deref(),
            mtg.enhanced_notes.as_deref(),
            mtg.user_notes.as_deref(),
            mtg.post_meeting_notes.as_deref(),
        ]
        .into_iter()
        .flatten()
        .find(|s| !s.trim().is_empty());
        let notes_preview = raw_notes.and_then(clean_notes_preview);
        let has_notes = notes_preview.is_some() || !mtg.action_items.is_empty();
        let has_transcript = mtg.word_count > 0
            || mtg
                .refined_transcript_md
                .as_deref()
                .is_some_and(|t| !t.trim().is_empty())
            || mtg
                .transcript_md
                .as_deref()
                .is_some_and(|t| !t.trim().is_empty());
        let preview = mtg
            .summary
            .clone()
            .or(mtg.enhanced_notes.clone())
            .or(mtg.transcript_md.clone())
            .unwrap_or_default();
        let mut folder_ids = Vec::new();
        if let Some(fid) = mtg.folder_id {
            folder_ids.push(fid);
        }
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

    let mut items = build_feed_items(state)?;
    let org = organize_feed_items(
        &mut items,
        &folders,
        &rules,
        &autofile_meta,
        s.user_email.as_deref(),
        sidebar_order,
        24,
        None,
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

    let _unused: HashMap<String, String> = HashMap::new();
    let _unused_set: HashSet<String> = HashSet::new();
    let self_emails: Vec<String> = s
        .user_email
        .as_deref()
        .map(str::trim)
        .filter(|e| !e.is_empty())
        .map(|e| vec![e.to_lowercase()])
        .unwrap_or_default();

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

fn sanitize_url_for_diagnostics(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Ok(parsed) = url::Url::parse(trimmed) else {
        return "[INVALID_URL]".to_string();
    };
    let scheme = parsed.scheme();
    let host = parsed.host_str().unwrap_or("");
    if host.is_empty() {
        return format!("{scheme}://[REDACTED]");
    }
    match parsed.port() {
        Some(p) => format!("{scheme}://{host}:{p}/[REDACTED]"),
        None => format!("{scheme}://{host}/[REDACTED]"),
    }
}

const BUILTIN_SCRUB_KEYS: &[&str] = &[
    "commandwebhooksecret",
    "command_webhook_secret",
    "x-resonant-signature",
    "webhook_secret",
    "webhooksecret",
    "refresh_token",
    "refreshtoken",
    "access_token",
    "accesstoken",
    "authorization",
    "set-cookie",
    "x-api-key",
    "id_token",
    "idtoken",
    "password",
    "api_key",
    "apikey",
    "secret",
    "cookie",
    "token",
];

#[cfg(test)]
fn sanitize_log_text(raw: &str) -> String {
    sanitize_log_text_with_extra_keys(raw, &[])
}

fn sanitize_log_text_with_extra_keys(raw: &str, extra_keys: &[String]) -> String {
    const REDACTED: &str = "[REDACTED]";
    let mut keys: Vec<String> = BUILTIN_SCRUB_KEYS.iter().map(|s| (*s).to_string()).collect();
    for raw_k in extra_keys {
        let lower = raw_k.trim().to_ascii_lowercase();
        if !lower.is_empty() && !keys.iter().any(|existing| existing == &lower) {
            keys.push(lower);
        }
    }
    keys.sort_by(|a, b| b.len().cmp(&a.len()));

    let mut out = String::with_capacity(raw.len());
    for line in raw.lines() {
        let mut s = line.to_string();

        // 1. Scrub all HTTP(S) URLs to scheme://host(:port)/[REDACTED].
        let mut cursor = 0;
        while cursor < s.len() {
            let lower = s[cursor..].to_ascii_lowercase();
            let next_http = lower.find("http://");
            let next_https = lower.find("https://");
            let rel = match (next_http, next_https) {
                (Some(a), Some(b)) => a.min(b),
                (Some(a), None) => a,
                (None, Some(b)) => b,
                (None, None) => break,
            };
            let start = cursor + rel;
            let end = s[start..]
                .find(|c: char| {
                    c.is_whitespace()
                        || matches!(c, '"' | '\'' | ')' | ']' | '}' | '<' | '>' | ',' | ';')
                })
                .map(|r| start + r)
                .unwrap_or(s.len());
            let clean_url = sanitize_url_for_diagnostics(&s[start..end]);
            s.replace_range(start..end, &clean_url);
            cursor = start + clean_url.len();
        }

        // 2. Scrub query parameters, headers, key=value pairs, and quoted JSON secret fields.
        for key in &keys {
            let key = key.as_str();
            let mut cursor = 0;
            while cursor < s.len() {
                let lower = s[cursor..].to_ascii_lowercase();
                let Some(rel) = lower.find(key) else {
                    break;
                };
                let key_start = cursor + rel;
                let key_end = key_start + key.len();
                let prev_ok = key_start == 0
                    || !s.as_bytes()[key_start - 1].is_ascii_alphanumeric()
                        && s.as_bytes()[key_start - 1] != b'_';
                if !prev_ok {
                    cursor = key_end;
                    continue;
                }
                let mut pos = key_end;
                let bytes = s.as_bytes();
                if matches!(bytes.get(pos), Some(b'"' | b'\'')) {
                    pos += 1;
                }
                while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                    pos += 1;
                }
                if !matches!(bytes.get(pos), Some(b'=' | b':')) {
                    cursor = key_end;
                    continue;
                }
                pos += 1;
                while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
                    pos += 1;
                }
                let quote = match bytes.get(pos).copied() {
                    Some(b'"') => Some(b'"'),
                    Some(b'\'') => Some(b'\''),
                    _ => None,
                };
                if let Some(q) = quote {
                    let val_start = pos + 1;
                    let mut idx = val_start;
                    let b = s.as_bytes();
                    while idx < b.len() {
                        if b[idx] == b'\\' && idx + 1 < b.len() {
                            idx += 2;
                            continue;
                        }
                        if b[idx] == q {
                            break;
                        }
                        idx += 1;
                    }
                    let val_end = idx;
                    if val_end > val_start {
                        s.replace_range(val_start..val_end, REDACTED);
                        cursor = val_start + REDACTED.len();
                    } else {
                        cursor = val_start;
                    }
                } else {
                    let val_start = pos;
                    let is_cookie_header = key == "cookie" || key == "set-cookie";
                    let val_end = if is_cookie_header {
                        s.len()
                    } else {
                        s[val_start..]
                            .find(|c: char| {
                                c.is_whitespace()
                                    || matches!(c, '&' | ',' | '}' | ']' | ';' | '"' | '\'')
                            })
                            .map(|r| val_start + r)
                            .unwrap_or(s.len())
                    };
                    if val_end > val_start {
                        // Preserve auth scheme label while redacting credential payload.
                        let slice_lower = s[val_start..val_end].to_ascii_lowercase();
                        if !is_cookie_header
                            && (slice_lower == "bearer" || slice_lower == "basic")
                            && val_end < s.len()
                        {
                            let mut cred_start = val_end;
                            while cred_start < s.len()
                                && s.as_bytes()[cred_start].is_ascii_whitespace()
                            {
                                cred_start += 1;
                            }
                            let cred_end = s[cred_start..]
                                .find(|c: char| {
                                    c.is_whitespace()
                                        || matches!(c, '&' | ',' | '}' | ']' | ';' | '"' | '\'')
                                })
                                .map(|r| cred_start + r)
                                .unwrap_or(s.len());
                            if cred_end > cred_start {
                                s.replace_range(cred_start..cred_end, REDACTED);
                                cursor = cred_start + REDACTED.len();
                                continue;
                            }
                        }
                        s.replace_range(val_start..val_end, REDACTED);
                        cursor = val_start + REDACTED.len();
                    } else {
                        cursor = key_end;
                    }
                }
            }
        }

        // 3. Scrub standalone secret prefixes and JWTs anywhere in free text.
        for prefix in ["sk-ant-", "sk-or-", "sk-", "bearer ", "ghp_", "gho_", "eyj"] {
            let mut cursor = 0;
            while cursor < s.len() {
                let lower = s[cursor..].to_ascii_lowercase();
                let Some(rel) = lower.find(prefix) else {
                    break;
                };
                let match_start = cursor + rel;
                let start = if prefix == "bearer " || prefix == "eyj" {
                    if prefix == "eyj" {
                        match_start
                    } else {
                        match_start + prefix.len()
                    }
                } else {
                    match_start + prefix.len()
                };
                if s[start..].starts_with(REDACTED) {
                    cursor = start + REDACTED.len();
                    continue;
                }
                let end = s[start..]
                    .find(|c: char| {
                        c.is_whitespace() || matches!(c, '"' | '\'' | ',' | '&' | '}' | ']' | ';')
                    })
                    .map(|r| start + r)
                    .unwrap_or(s.len());
                if end > start {
                    s.replace_range(start..end, REDACTED);
                    cursor = start + REDACTED.len();
                } else {
                    cursor = start.max(cursor + 1);
                }
            }
        }

        out.push_str(&s);
        out.push('\n');
    }
    out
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
    let posthog_id = state
        .analytics
        .distinct_id()
        .unwrap_or_else(|| "off".to_string());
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

    let mut extra_scrub_keys: Vec<String> = Vec::new();
    for wh in &ps.ai_command_webhooks {
        if let Some(ref auth_hdr) = wh.auth_header_name {
            extra_scrub_keys.push(auth_hdr.clone());
        }
        extra_scrub_keys.extend(wh.extra_header_names.iter().cloned());
    }

    if let Ok(entries) = std::fs::read_dir(&state.paths.logs_dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.extension().is_some_and(|e| e.eq_ignore_ascii_case("log")) {
                if let (Some(fname), Ok(raw)) = (
                    p.file_name().and_then(|n| n.to_str()),
                    std::fs::read_to_string(&p),
                ) {
                    let clean = sanitize_log_text_with_extra_keys(&raw, &extra_scrub_keys);
                    let _ = zip.start_file(format!("logs/{fname}"), opts);
                    let _ = zip.write_all(clean.as_bytes());
                }
            }
        }
    }

    zip.finish().map_err(|e| BridgeError::new(e.to_string()))?;
    Ok(out_path)
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
