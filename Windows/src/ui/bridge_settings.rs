use std::sync::Arc;

use chrono::Utc;
use serde_json::{json, Map, Value};

use crate::ai::convex::{run_oauth_loopback, EmailSignInOutcome, OAuthProvider};
use crate::analytics::build_props;
use crate::api::mcp_manager::expand_env_path;
use crate::api::WorkspaceTools;
use crate::app_state::{
    AppState, HostEvent, Surface, SECRET_CONVEX_TOKEN, SECRET_REMOTE_MCP_CF_TOKEN,
};
use crate::db::MAX_BACKUP_BYTES;
use crate::progression::{build_insights_from_store, InsightsTimeRange};
use crate::settings::{set_launch_at_login, PersistedSettings};
use crate::ui::bridge::{opt_bool, opt_str, req_str, BridgeError};
use crate::win32::context::list_running_apps;
use crate::win32::paste::{copy_to_clipboard, deliver_text, PasteDeliveryMode};
use crate::win32::shell::{open_url, pick_open_files, pick_save_file, reveal_in_explorer, FileDialogFilter};

pub async fn handle(
    state: Arc<AppState>,
    surface: Surface,
    method: &str,
    params: &Map<String, Value>,
    mic_test_epoch: Option<u64>,
) -> Result<Value, BridgeError> {
    match method {
        "settings.get" => Ok(serde_json::to_value(state.settings.quick_settings())?),
        "settings.set" => {
            let key = req_str(params, "key")?;
            let value = params
                .get("value")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            state.settings.update(|s| match key.as_str() {
                "showInDock" => s.show_in_dock = value,
                "launchAtLogin" => s.launch_at_login = value,
                "betaUpdates" => s.beta_updates = value,
                "dictationAtBottom" => {
                    s.dictation_at_bottom = value;
                    s.dictation_indicator_style = if value {
                        "bottomPill".to_string()
                    } else {
                        "notch".to_string()
                    };
                }
                _ => {}
            })?;
            if key == "launchAtLogin" {
                let exe = std::env::current_exe().ok();
                let _ = set_launch_at_login(value, exe.as_deref());
            } else if key == "showInDock" {
                state.emit_host(HostEvent::SetSkipTaskbar(!value));
            } else if key == "dictationAtBottom" {
                state.emit_host(HostEvent::RefreshIndicator);
                state.emit_host(HostEvent::RefreshTrayMenu);
            } else if key == "betaUpdates" {
                state.analytics.set_beta_tester(value);
            }
            Ok(serde_json::to_value(state.settings.quick_settings())?)
        }
        "settings.full" => Ok(serde_json::to_value(state.full_settings_dto())?),
        "settings.update" => {
            let patch = params
                .get("patch")
                .filter(|v| v.is_object())
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let (prev, next) = apply_settings_patch_sync(&state, patch)?;
            if prev.hipaa_mode != next.hipaa_mode {
                state.sync_remote_mcp();
                let val = state.remote_mcp_status_value_async().await;
                state.push("mcp.remoteChanged", val);
            }
            if prev.meeting_screen_context_enabled != next.meeting_screen_context_enabled {
                state.sync_meeting_screen_worker();
            }
            Ok(serde_json::to_value(state.full_settings_dto())?)
        }

        // --- MCP ---
        "mcp.status" => Ok(mcp_status_json(&state)),
        "mcp.setEnabled" => {
            let enabled = params
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            state.settings.update(|s| {
                s.mcp_server_enabled = enabled;
            })?;
            let val = mcp_status_json(&state);
            state.push("mcp.changed", val.clone());
            Ok(val)
        }
        "mcp.refresh" => {
            let val = mcp_status_json(&state);
            state.push("mcp.changed", val.clone());
            Ok(val)
        }
        "mcp.check" => {
            let val = mcp_check_json(&state);
            Ok(val)
        }
        "mcp.register" => {
            let id = req_str(params, "id")?;
            state
                .mcp_manager
                .connect_client(&id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let status_val = mcp_status_json(&state);
            state.push("mcp.changed", status_val);
            Ok(mcp_check_json(&state))
        }
        "mcp.openClient" => {
            let id = req_str(params, "id")?;
            let prompt = opt_str(params, "prompt");
            let mut copied = false;
            if let Some(ref p) = prompt {
                if !p.trim().is_empty() && copy_to_clipboard(p).is_ok() {
                    copied = true;
                }
            }
            let snap = state.mcp_manager.clients_snapshot(state.settings.snapshot().mcp_server_enabled);
            let client = snap
                .clients
                .iter()
                .find(|c| c.id == id)
                .ok_or_else(|| BridgeError::new(format!("Unknown client {id}")))?;
            if let Some(ref cfg) = client.config_path {
                let p = expand_env_path(cfg);
                if p.exists() {
                    let _ = reveal_in_explorer(&p);
                }
            }
            Ok(json!({
                "opened": client.detected,
                "clientId": client.id,
                "clientName": client.name,
                "method": if copied { "clipboard" } else { "config" },
                "copiedToClipboard": copied,
                "message": client.manual_note,
            }))
        }
        "mcp.remoteStatus" => Ok(state.remote_mcp_status_value_async().await),
        "mcp.remoteConfigure" => {
            let enabled = params
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("mcp.remoteConfigure needs enabled"))?;
            let mode = req_str(params, "mode")?;
            if !matches!(
                mode.as_str(),
                "local"
                    | "lan"
                    | "cloudflare_quick"
                    | "cloudflare_named"
                    | "tailscale_funnel"
                    | "tailscale_serve"
            ) {
                return Err(BridgeError::new("Invalid remote MCP mode."));
            }
            let custom_public_url = opt_str(params, "customPublicUrl")
                .unwrap_or_default()
                .trim()
                .to_string();
            let secret_path_enabled = params
                .get("secretPathEnabled")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let clear_cf_token = params
                .get("clearCloudflareTunnelToken")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let cf_token = opt_str(params, "cloudflareTunnelToken");

            if clear_cf_token {
                state
                    .settings
                    .delete_secret(SECRET_REMOTE_MCP_CF_TOKEN)
                    .map_err(|e| BridgeError::new(e.to_string()))?;
            } else if let Some(ref raw_token) = cf_token {
                let trimmed = raw_token.trim();
                if !trimmed.is_empty() {
                    state
                        .settings
                        .set_secret(SECRET_REMOTE_MCP_CF_TOKEN, trimmed)
                        .map_err(|e| BridgeError::new(e.to_string()))?;
                }
            }

            state.settings.update(|s| {
                s.remote_mcp_enabled = enabled;
                s.remote_mcp_mode = mode;
                s.remote_mcp_custom_url = custom_public_url;
                s.remote_mcp_secret_path_enabled = secret_path_enabled;
            })?;
            state.sync_remote_mcp();
            let val = state.remote_mcp_status_value_async().await;
            state.push("mcp.remoteChanged", val.clone());
            Ok(val)
        }
        "mcp.remoteRotateToken" => {
            state
                .remote_mcp
                .auth
                .rotate_bearer_token()
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let val = state.remote_mcp_status_value_async().await;
            state.push("mcp.remoteChanged", val.clone());
            Ok(val)
        }
        "mcp.remoteRotatePairingCode" => {
            state.remote_mcp.auth.rotate_pairing_code();
            let val = state.remote_mcp_status_value_async().await;
            state.push("mcp.remoteChanged", val.clone());
            Ok(val)
        }
        "mcp.remoteRevokeClient" => {
            let all = params.get("all").and_then(Value::as_bool).unwrap_or(false);
            let id = opt_str(params, "id");
            state
                .remote_mcp
                .auth
                .revoke_client(id.as_deref(), all)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let val = state.remote_mcp_status_value_async().await;
            state.push("mcp.remoteChanged", val.clone());
            Ok(val)
        }

        // --- Apple Notes (always disabled on Windows) ---
        "appleNotes.status"
        | "appleNotes.configure"
        | "appleNotes.syncAll"
        | "appleNotes.openNote"
        | "appleNotes.openFolder"
        | "appleNotes.openPrivacy" => {
            if matches!(method, "appleNotes.openNote" | "appleNotes.openFolder" | "appleNotes.openPrivacy") {
                return Ok(json!({ "ok": false }));
            }
            Ok(json!({
                "enabled": false,
                "folderName": "Resonant",
                "accountName": "",
                "includeTranscript": false,
                "availableAccounts": [],
                "permissionStatus": "notDetermined",
                "isSyncing": false,
                "progressCompleted": 0,
                "progressTotal": 0,
                "syncedCount": 0,
                "totalCount": 0,
                "lastSyncedAt": null,
                "lastSummary": null,
                "lastError": null,
            }))
        }
        "appleNotes.syncMeeting" => Ok(json!({
            "ok": false,
            "synced": false,
            "skipped": true,
            "action": null,
            "error": "Apple Notes sync is only available on macOS.",
        })),

        // --- Local iOS Sync (macOS Bonjour/AWDL feature; disabled on Windows) ---
        "localSync.status"
        | "localSync.setEnabled"
        | "localSync.startPairing"
        | "localSync.cancelPairing"
        | "localSync.unpairDevice" => Ok(json!({
            "enabled": false,
            "isRunning": false,
            "serviceName": null,
            "listeningPort": null,
            "pairedDevices": [],
            "activePairing": null,
            "lastSyncedAt": null,
            "lastSummary": null,
            "lastError": null,
            "pendingTranscriptions": 0,
            "isTranscribingMobileAudio": false,
        })),

        // --- Auth ---
        "auth.providers" => Ok(json!([
            { "id": "google", "title": "Google" },
            { "id": "github", "title": "GitHub" },
            { "id": "apple", "title": "Apple" }
        ])),
        "auth.state" => Ok(json!({ "signedIn": state.is_logged_in() })),
        "auth.oauth" => {
            let start_gen = state.current_generation();
            let prov_str = req_str(params, "provider")?;
            let provider = OAuthProvider::from_wire(&prov_str)
                .ok_or_else(|| BridgeError::new("Unknown OAuth provider"))?;
            let (tx, rx) = tokio::sync::oneshot::channel();
            let attempt_epoch = state.begin_auth_attempt(Some(tx));
            let auth_base = state.convex.config().auth_base_url.clone();
            if auth_base.trim().is_empty() {
                state.end_auth_attempt_if_current(attempt_epoch);
                return Err(BridgeError::new(
                    "Hosted authentication service is not configured.",
                ));
            }
            let token_res = run_oauth_loopback(
                &auth_base,
                provider,
                |url| open_url(url),
                rx,
            )
            .await;
            match token_res {
                Ok(tok) => {
                    let res = finish_sign_in(&state, &tok, None, attempt_epoch, start_gen).await;
                    state.end_auth_attempt_if_current(attempt_epoch);
                    res?;
                    Ok(json!({ "status": "signedIn" }))
                }
                Err(_) => {
                    state.end_auth_attempt_if_current(attempt_epoch);
                    Ok(json!({ "status": "cancelled" }))
                }
            }
        }
        "auth.password" => {
            let start_gen = state.current_generation();
            let email = req_str(params, "email")?;
            let password = req_str(params, "password")?;
            let attempt_epoch = state.begin_auth_attempt(None);
            if let Ok(mut pe) = state.auth_pending_email.lock() {
                *pe = Some(email.clone());
            }
            match state
                .convex
                .sign_in_with_password(&email, &password)
                .await
            {
                Ok(EmailSignInOutcome::SignedIn { token }) => {
                    let res =
                        finish_sign_in(&state, &token, Some(&email), attempt_epoch, start_gen)
                            .await;
                    state.end_auth_attempt_if_current(attempt_epoch);
                    res?;
                    Ok(json!({ "status": "signedIn" }))
                }
                Ok(EmailSignInOutcome::NeedsEmailVerification) => {
                    state.end_auth_attempt_if_current(attempt_epoch);
                    Ok(json!({ "status": "verifyEmail" }))
                }
                Err(e) => {
                    state.end_auth_attempt_if_current(attempt_epoch);
                    Err(BridgeError::new(e.to_string()))
                }
            }
        }
        "auth.sendCode" => {
            let email = req_str(params, "email")?;
            if let Ok(mut pe) = state.auth_pending_email.lock() {
                *pe = Some(email.clone());
            }
            state
                .convex
                .send_sign_in_code(&email)
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(json!({ "status": "codeSent" }))
        }
        "auth.verifyCode" | "auth.verifyEmail" => {
            let start_gen = state.current_generation();
            let email = req_str(params, "email")?;
            let code = req_str(params, "code")?;
            let attempt_epoch = state.begin_auth_attempt(None);
            let token = match state.convex.verify_code(&email, &code).await {
                Ok(t) => t,
                Err(e) => {
                    state.end_auth_attempt_if_current(attempt_epoch);
                    return Err(BridgeError::new(e.to_string()));
                }
            };
            let res =
                finish_sign_in(&state, &token, Some(&email), attempt_epoch, start_gen).await;
            state.end_auth_attempt_if_current(attempt_epoch);
            res?;
            Ok(json!({ "status": "signedIn" }))
        }
        "auth.resendVerification" => {
            let email = req_str(params, "email")?;
            state
                .convex
                .send_sign_in_code(&email)
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(json!({ "status": "sent" }))
        }
        "auth.cancel" => {
            state.cancel_pending_auth();
            Ok(json!({ "ok": true }))
        }
        "auth.openAccount" => {
            let url = state.convex.config().account_url();
            if url.is_empty() {
                return Err(BridgeError::new(
                    "Hosted authentication service is not configured.",
                ));
            }
            let _ = open_url(&url);
            Ok(json!({ "ok": true }))
        }
        "auth.close" => {
            state.emit_host(HostEvent::CloseWindow(surface));
            Ok(json!({ "ok": true }))
        }

        // --- Backup ---
        "backup.exportLocal" => {
            let default_name = format!(
                "Resonant-{}.resonantbackup",
                Utc::now().format("%Y-%m-%d")
            );
            let Some(path) = pick_save_file(
                0,
                "Export Resonant Backup",
                &default_name,
                Some("resonantbackup"),
                &[FileDialogFilter {
                    name: "Resonant Backup (*.resonantbackup)".to_string(),
                    spec: "*.resonantbackup".to_string(),
                }],
            )
            .unwrap_or(None) else {
                return Ok(json!({
                    "ok": false,
                    "cancelled": true,
                    "path": null,
                    "entryCount": 0,
                    "byteSize": 0,
                    "message": null,
                }));
            };
            let _bundle = state.store.export_backup_bundle(&state.settings)?;
            let stats = state.store.export_backup_to_file(&state.settings, &path)?;
            Ok(json!({
                "ok": true,
                "cancelled": false,
                "path": path.to_string_lossy(),
                "entryCount": stats.entry_count + stats.smart_link_count,
                "byteSize": stats.byte_size,
                "message": format!("Exported {} items.", stats.entry_count + stats.smart_link_count),
            }))
        }
        "backup.importLocal" => {
            let files = pick_open_files(
                0,
                "Import Resonant Backup",
                &[FileDialogFilter {
                    name: "Resonant Backup (*.resonantbackup, *.json)".to_string(),
                    spec: "*.resonantbackup;*.json".to_string(),
                }],
                false,
            )
            .unwrap_or_default();
            let Some(path) = files.into_iter().next() else {
                return Ok(json!({
                    "ok": false,
                    "cancelled": true,
                    "path": null,
                    "entryCount": 0,
                    "message": null,
                }));
            };
            if let Ok(meta) = std::fs::metadata(&path) {
                if meta.len() as usize > MAX_BACKUP_BYTES {
                    return Err(BridgeError::new("Backup file exceeds the 2 MB limit."));
                }
            }
            let stats = state.store.import_backup_from_file(&state.settings, &path)?;
            state.sync_local_api_server();
            if let Ok(hh) = state.hotkey_handle.lock() {
                if let Some(ref h) = *hh {
                    h.update_config(state.capture_trigger_config());
                }
            }
            let exe = std::env::current_exe().ok();
            if let Err(err) = set_launch_at_login(state.settings.snapshot().launch_at_login, exe.as_deref()) {
                tracing::warn!(error = %err, "Failed to reconcile launch-at-login after backup import");
            }
            state.push("feed.changed", Value::Null);
            let count = stats.dictionary_imported + stats.smart_links_imported;
            Ok(json!({
                "ok": true,
                "cancelled": false,
                "path": path.to_string_lossy(),
                "entryCount": count,
                "message": format!("Restored {} dictionary & smart link entries.", count),
            }))
        }

        // --- Support ---
        "support.submit" => {
            let kind = opt_str(params, "kind")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "support".to_string());
            let severity = opt_str(params, "severity")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let message = opt_str(params, "message")
                .map(|s| s.trim().to_string())
                .unwrap_or_default();
            if message.chars().count() < 3 {
                return Err(BridgeError::new("Please describe your issue or request."));
            }
            let email = opt_str(params, "email")
                .map(|s| s.trim().to_string())
                .unwrap_or_default();
            if email.is_empty() {
                return Err(BridgeError::new(
                    "Enter an email address so we can reply to your request.",
                ));
            }
            let support_base = state.convex.config().auth_base_url.trim().to_string();
            if support_base.is_empty() {
                return Err(BridgeError::new(
                    "Hosted support is not configured in this Community build. Export diagnostics locally below or open an issue on GitHub.",
                ));
            }
            let include_diagnostics = opt_bool(params, "includeDiagnostics").unwrap_or(true);
            let dto = crate::diagnostics::submit_support_with_fallback(
                &state,
                &support_base,
                kind,
                severity,
                message,
                email,
                include_diagnostics,
            )
            .await
            .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(serde_json::to_value(dto)?)
        }

        // --- Microphone routing & test ---
        "mic.refresh" => {
            // Onboarding's "Check again": a mic plugged in or allowed in Windows
            // privacy settings unblocks the flow without a restart.
            let dto = state.full_settings_dto();
            state.push_onboarding_changed();
            Ok(serde_json::to_value(dto)?)
        }
        "mic.reorder" => {
            let uids: Vec<String> = params
                .get("uids")
                .and_then(Value::as_array)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?
                .iter()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect();
            state.settings.update(|s| {
                s.microphone_priority_uids = uids;
            })?;
            Ok(serde_json::to_value(state.full_settings_dto())?)
        }
        "mic.forget" => {
            let uid = req_str(params, "uid")?;
            state.settings.update(|s| {
                s.microphone_priority_uids.retain(|x| x != &uid);
                s.microphone_device_names.remove(&uid);
                if s.input_device_uid.as_deref() == Some(uid.as_str()) {
                    s.input_device_uid = None;
                }
            })?;
            Ok(serde_json::to_value(state.full_settings_dto())?)
        }
        "mic.testStart" => {
            if let Some(ep) = mic_test_epoch {
                state.start_mic_test_with_epoch(ep)
            } else {
                state.start_mic_test()
            }
            .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(json!({ "ok": true }))
        }
        "mic.testStop" => {
            if let Some(ep) = mic_test_epoch {
                state.stop_mic_test_with_epoch(ep);
            } else {
                state.stop_mic_test();
            }
            Ok(json!({ "ok": true }))
        }

        // --- Diagnostics ---
        "diagnostics.pasteTest" => {
            let text = opt_str(params, "text").unwrap_or_else(|| "Resonant paste test".to_string());
            let s = state.settings.snapshot();
            let ctx = crate::win32::context::capture_active_window_context(
                &s.ambient_excluded_bundle_ids,
                false,
            );
            let outcome = deliver_text(
                &text,
                true,
                s.copy_to_clipboard_enabled,
                false,
                PasteDeliveryMode::from_wire(&s.paste_delivery_mode),
            )?;
            Ok(json!({
                "deliveryMode": s.paste_delivery_mode,
                "targetApplicationName": ctx.app_name,
                "targetBundleId": ctx.bundle_id,
                "accessibilityTrusted": true,
                "secureInputActive": false,
                "blockingModifierFlags": 0,
                "deliverySucceeded": outcome.pasted || outcome.copied_to_clipboard,
                "failureType": null,
            }))
        }

        // --- Account ---
        "account.signIn" => {
            state.emit_host(HostEvent::ShowAuth);
            Ok(json!({ "ok": true }))
        }
        "account.signOut" => {
            let next_gen = {
                let mut lc = state
                    .auth_lifecycle
                    .lock()
                    .map_err(|_| BridgeError::new("Authentication state lock poisoned"))?;
                if let Some(tx) = lc.cancel_tx.take() {
                    let _ = tx.send(());
                }
                lc.epoch = lc.epoch.wrapping_add(1).max(1);
                lc.active_attempt = None;
                let next_gen = state.bump_generation();
                state.settings.delete_secret(SECRET_CONVEX_TOKEN)?;
                state.settings.update(|s| {
                    s.user_id = None;
                    s.user_email = None;
                    s.user_display_name = None;
                    s.user_avatar_url = None;
                })?;
                next_gen
            };
            state.analytics.capture(
                "auth_signed_out",
                build_props([("source", json!("settings"))]),
            );
            state.analytics.reset_identity();
            state.emit_host(HostEvent::SyncGeneration(next_gen));
            Ok(serde_json::to_value(state.full_settings_dto())?)
        }

        // --- Insights & Privacy ---
        "insights.snapshot" => {
            let range = InsightsTimeRange::parse(opt_str(params, "range").as_deref());
            let snap = build_insights_from_store(&state.store, range)?;
            Ok(serde_json::to_value(snap)?)
        }
        "privacy.excludedApps" => Ok(privacy_excluded_apps_json(&state)),
        "privacy.addExcludedApp" => {
            let bid = req_str(params, "bundleId")?;
            state.add_excluded_app_serialized(bid)?;
            Ok(privacy_excluded_apps_json(&state))
        }
        "privacy.removeExcludedApp" => {
            let bid = req_str(params, "bundleId")?;
            state.settings.update(|s| {
                s.ambient_excluded_bundle_ids
                    .retain(|x| !x.eq_ignore_ascii_case(&bid));
            })?;
            Ok(privacy_excluded_apps_json(&state))
        }
        "memory.status" | "memory.rebuild" | "memory.clearAndPause" | "memory.resume" => {
            run_memory_rpc(state, method).await
        }

        // --- Onboarding ---
        "onboarding.reopen" => {
            let step = opt_str(params, "step").unwrap_or_else(|| "welcome".to_string());
            state.reset_onboarding_runtime();
            state.settings.update(|s| {
                s.onboarding_completed = false;
                s.onboarding_has_started = true;
                s.onboarding_resume_step = step.clone();
            })?;
            state.onboarding_enter_step(&step);
            state.analytics.capture(
                "onboarding_started",
                build_props([
                    ("schema_version", json!(2)),
                    ("session_type", json!("reopened")),
                    ("initial_step", json!(step)),
                ]),
            );
            state.emit_host(HostEvent::ShowOnboarding);
            Ok(json!({ "ok": true }))
        }
        "onboarding.state" => Ok(serde_json::to_value(state.onboarding_snapshot_dto())?),
        "onboarding.setStep" => {
            let step = req_str(params, "step")?;
            if !matches!(step.as_str(), "welcome" | "permissions" | "practice" | "done") {
                return Err(BridgeError::new(format!("Unknown onboarding step {step}")));
            }
            let prev_s = state.settings.snapshot();
            state.settings.update(|s| {
                s.onboarding_has_started = true;
                s.onboarding_resume_step = step.clone();
            })?;
            state.onboarding_enter_step(&step);
            let session_type = if prev_s.onboarding_completed {
                "reopened"
            } else {
                "first_run"
            };
            if !prev_s.onboarding_has_started && !prev_s.onboarding_completed {
                state.analytics.capture(
                    "onboarding_started",
                    build_props([
                        ("schema_version", json!(2)),
                        ("session_type", json!("first_run")),
                        ("initial_step", json!(step)),
                    ]),
                );
            }
            state.analytics.capture(
                "onboarding_step_viewed",
                build_props([
                    ("schema_version", json!(2)),
                    ("step", json!(step)),
                    ("step_id", json!(step)),
                    ("session_type", json!(session_type)),
                ]),
            );
            let snap = state.onboarding_snapshot_dto();
            state.push_onboarding_changed();
            Ok(serde_json::to_value(snap)?)
        }
        "onboarding.requestPermission" => {
            let kind = req_str(params, "kind")?;
            if let Ok(mut onb) = state.onboarding.lock() {
                match kind.as_str() {
                    "accessibility" => onb.accessibility_prompt_fired = true,
                    "inputMonitoring" => onb.input_monitoring_prompt_fired = true,
                    "microphone" => {
                        let _ = crate::win32::shell::open_windows_microphone_privacy();
                    }
                    _ => {}
                }
            }
            Ok(serde_json::to_value(state.onboarding_snapshot_dto())?)
        }
        "onboarding.selectTrigger" => {
            let trigger = req_str(params, "trigger")?;
            state.settings.update(|s| {
                s.hotkey_trigger = trigger;
            })?;
            state.sync_hotkey_config();
            Ok(serde_json::to_value(state.onboarding_snapshot_dto())?)
        }
        "onboarding.selectMic" => {
            let selection = req_str(params, "selection")?;
            state.settings.update(|s| {
                s.microphone_selection = selection.clone();
                if selection == "automatic" || selection == "systemDefault" {
                    s.input_device_uid = None;
                    s.follow_system_microphone = selection == "systemDefault";
                } else {
                    s.input_device_uid = Some(selection);
                    s.follow_system_microphone = false;
                }
            })?;
            Ok(serde_json::to_value(state.onboarding_snapshot_dto())?)
        }
        "onboarding.downloadModel" => {
            let id = {
                let s = state.settings.snapshot();
                if s.selected_model_id.is_empty() {
                    crate::models::DEFAULT_DICTATION_MODEL_ID.to_string()
                } else {
                    s.selected_model_id
                }
            };
            state.spawn_download_dictation_model_with_source(
                &id,
                crate::app_state::indicator_policy::ModelPreparationSource::OnboardingDownload,
            );
            Ok(serde_json::to_value(state.onboarding_snapshot_dto())?)
        }
        "onboarding.skipPractice" => {
            let current_reason = state.onboarding_snapshot_dto().skip_reason;
            if let Ok(mut onb) = state.onboarding.lock() {
                if onb.practice_outcome.is_none() {
                    onb.practice_outcome = Some("skipped".to_string());
                    onb.skip_reason = Some(current_reason.unwrap_or_else(|| "timeout".to_string()));
                }
            }
            state.cancel_onboarding_practice_timer();
            state.settings.update(|s| {
                s.onboarding_resume_step = "done".to_string();
            })?;
            let snap = state.onboarding_snapshot_dto();
            state.analytics.capture(
                "onboarding_practice_resolved",
                build_props([
                    ("schema_version", json!(2)),
                    (
                        "outcome",
                        json!(snap
                            .practice_outcome
                            .clone()
                            .unwrap_or_else(|| "skipped".to_string())),
                    ),
                    (
                        "skip_reason",
                        snap.skip_reason
                            .clone()
                            .map(|r| json!(r))
                            .unwrap_or(Value::Null),
                    ),
                    ("failed_attempts", json!(snap.failed_attempts)),
                ]),
            );
            Ok(serde_json::to_value(snap)?)
        }
        "onboarding.finish" => {
            let current = state.settings.snapshot();
            let snap = state.onboarding_snapshot_dto();
            let enable_agent = opt_bool(params, "enableAgentAccess")
                .unwrap_or(snap.agent_access_enabled);
            let detected_agent_clients_count = state
                .mcp_manager
                .clients_snapshot(current.mcp_server_enabled)
                .clients
                .iter()
                .filter(|c| c.detected)
                .count();
            let has_agent_clients = detected_agent_clients_count > 0;
            state.settings.update(|s| {
                s.onboarding_completed = true;
                s.onboarding_resume_step = "done".to_string();
                // The switch only shows when AI tools are detected; like macOS it is
                // authoritative then (on or off) and leaves settings alone otherwise.
                if has_agent_clients {
                    s.agent_access_enabled = enable_agent;
                    s.mcp_server_enabled = enable_agent;
                    s.local_api_enabled = enable_agent;
                }
            })?;
            if has_agent_clients {
                state.sync_local_api_server();
            }
            state.cancel_onboarding_practice_timer();
            if enable_agent && has_agent_clients {
                let _ = state.mcp_manager.connect_all_detected();
            }
            let total_dictations = state.store.count_dictations().unwrap_or(0);
            state.analytics.capture(
                "onboarding_completed",
                build_props([
                    ("schema_version", json!(2)),
                    (
                        "session_type",
                        json!(if current.onboarding_completed {
                            "reopened"
                        } else {
                            "first_run"
                        }),
                    ),
                    ("last_step_id", json!("done")),
                    (
                        "outcome",
                        json!(snap
                            .practice_outcome
                            .unwrap_or_else(|| "unknown".to_string())),
                    ),
                    (
                        "skip_reason",
                        snap.skip_reason.map(|r| json!(r)).unwrap_or(Value::Null),
                    ),
                    ("failed_attempts", json!(snap.failed_attempts)),
                    ("total_dictations", json!(total_dictations)),
                    ("trigger_key", json!(current.hotkey_trigger)),
                    ("mcp_auto_enabled", json!(has_agent_clients && enable_agent)),
                    ("mcp_opted_out", json!(has_agent_clients && !enable_agent)),
                    ("mcp_detected_clients", json!(detected_agent_clients_count)),
                ]),
            );
            state.emit_host(HostEvent::ShowMain { route: None });
            state.emit_host(HostEvent::CloseWindow(Surface::Onboarding));
            state.emit_host(HostEvent::RefreshIndicator);
            Ok(json!({ "ok": true }))
        }

        _ => Err(BridgeError::new("Unhandled settings bridge method")),
    }
}

async fn finish_sign_in(
    state: &Arc<AppState>,
    token: &str,
    fallback_email: Option<&str>,
    attempt_epoch: u64,
    expected_generation: u64,
) -> Result<(), BridgeError> {
    let profile = state
        .convex
        .fetch_current_user(token)
        .await
        .map_err(|e| BridgeError::new(format!("Could not verify sign-in session: {e}")))?;
    // Require authoritative server profile fields; caller email cannot verify a token.
    if profile.user_id.is_none() && profile.email.is_none() {
        return Err(BridgeError::new(
            "Sign-in verification returned an empty user profile.",
        ));
    }
    {
        let mut lc = state
            .auth_lifecycle
            .lock()
            .map_err(|_| BridgeError::new("Authentication state lock poisoned"))?;
        if lc.active_attempt != Some(attempt_epoch)
            || lc.epoch != attempt_epoch
            || state.current_generation() != expected_generation
        {
            return Err(BridgeError::new(
                "Sign-in session was invalidated before completion.",
            ));
        }
        state.settings.set_secret(SECRET_CONVEX_TOKEN, token)?;
        state.settings.update(|s| {
            s.user_id = profile
                .user_id
                .clone()
                .or_else(|| Some("signed-in".to_string()));
            s.user_email = profile
                .email
                .clone()
                .or_else(|| fallback_email.map(String::from));
            s.user_display_name = profile.name.clone();
            s.user_avatar_url = profile.avatar_url.clone();
        })?;
        lc.active_attempt = None;
        lc.cancel_tx = None;
    }
    if let Some(ref uid) = profile.user_id {
        let email = profile.email.as_deref().or(fallback_email);
        state.analytics.identify(uid, email);
    }
    state.analytics.capture(
        "auth_signed_in",
        build_props([("source", json!("auth"))]),
    );
    state.emit_host(HostEvent::CloseWindowIfGeneration {
        surface: Surface::Auth,
        generation: expected_generation,
    });
    state.push("feed.changed", Value::Null);
    Ok(())
}

fn privacy_excluded_apps_json(state: &AppState) -> Value {
    let s = state.settings.snapshot();
    let running = list_running_apps();
    let excluded: Vec<Value> = s
        .ambient_excluded_bundle_ids
        .iter()
        .map(|bid| {
            let name = running
                .iter()
                .find(|r| r.bundle_id.eq_ignore_ascii_case(bid))
                .map(|r| r.name.clone())
                .unwrap_or_else(|| bid.clone());
            json!({ "bundleId": bid, "name": name })
        })
        .collect();
    let running_dtos: Vec<Value> = running
        .into_iter()
        .map(|r| json!({ "bundleId": r.bundle_id, "name": r.name }))
        .collect();
    json!({
        "excluded": excluded,
        "runningApps": running_dtos,
    })
}

fn mcp_status_json(state: &AppState) -> Value {
    let enabled = state.settings.snapshot().mcp_server_enabled;
    let snap = state.mcp_manager.clients_snapshot(enabled);
    let exe_path = state.mcp_manager.mcp_exe_path();
    let registered: Vec<String> = snap
        .clients
        .iter()
        .filter(|c| c.connected)
        .map(|c| c.name.clone())
        .collect();
    let known: Vec<String> = snap.clients.iter().map(|c| c.name.clone()).collect();
    let installed: Vec<String> = snap
        .clients
        .iter()
        .filter(|c| c.detected)
        .map(|c| c.name.clone())
        .collect();
    let clients: Vec<Value> = snap
        .clients
        .iter()
        .map(|c| {
            json!({
                "id": c.id,
                "name": c.name,
                "bundleIds": [],
                "installed": c.detected,
                "auto": c.supports_auto_connect,
                "configPath": c.config_path,
                "manualHint": c.manual_note,
                "supportsDeepLink": false,
            })
        })
        .collect();

    let health = if !enabled {
        "off"
    } else if snap.connected_count > 0 {
        "ok"
    } else {
        "warn"
    };

    let config_json = serde_json::to_string_pretty(&json!({
        "mcpServers": {
            "resonant": {
                "command": exe_path,
                "args": ["--mcp"]
            }
        }
    }))
    .unwrap_or_default();
    let codex_toml = format!(
        "[mcp_servers.resonant]\ncommand = \"{}\"\nargs = [\"--mcp\"]\n",
        exe_path.replace('\\', "\\\\")
    );
    // Quoted because npm's PowerShell shims swallow a bare `--`.
    let claude_cli_command = format!("claude mcp add resonant \"--\" \"{exe_path}\" --mcp");

    json!({
        "enabled": enabled,
        "active": snap.active,
        "scriptPath": exe_path,
        "registeredClients": registered,
        "knownClients": known,
        "installedClients": installed,
        "clients": clients,
        "health": health,
        "lastCheck": null,
        "configJson": config_json,
        "codexToml": codex_toml,
        "claudeCliCommand": claude_cli_command,
    })
}

fn mcp_check_json(state: &AppState) -> Value {
    let enabled = state.settings.snapshot().mcp_server_enabled;
    let snap = state.mcp_manager.clients_snapshot(enabled);
    let tool_count = WorkspaceTools::all_tools().len();
    let clients: Vec<Value> = snap
        .clients
        .iter()
        .map(|c| {
            let st = if !enabled {
                "disabled"
            } else if !c.detected {
                "notInstalled"
            } else if c.connected {
                "ok"
            } else if c.supports_auto_connect {
                "notRegistered"
            } else {
                "manual"
            };
            let detail = match st {
                "disabled" => "Enable MCP access first.",
                "notInstalled" => "App not detected on this PC.",
                "ok" => "Registered with resonant.exe --mcp.",
                "notRegistered" => "Click Connect to write config.",
                _ => "Manual setup required.",
            };
            json!({
                "id": c.id,
                "name": c.name,
                "state": st,
                "detail": detail,
            })
        })
        .collect();

    json!({
        "serverOK": true,
        "toolCount": tool_count,
        "serverDetail": format!("{tool_count} tools available over stdio JSON-RPC"),
        "clients": clients,
        "checkedAt": Utc::now().to_rfc3339(),
    })
}

async fn run_memory_rpc(state: Arc<AppState>, method: &str) -> Result<Value, BridgeError> {
    let method_owned = method.to_string();
    let st = Arc::clone(&state);
    let dto = tokio::task::spawn_blocking(move || match method_owned.as_str() {
        "memory.status" => Ok(st.memory_status_dto()),
        "memory.rebuild" => st.rebuild_memory_index(),
        "memory.clearAndPause" => st.clear_and_pause_memory_index(),
        "memory.resume" => st.resume_memory_index(),
        other => Err(anyhow::anyhow!("Unhandled memory method '{other}'")),
    })
    .await
    .map_err(|e| BridgeError::new(e.to_string()))?
    .map_err(|e| BridgeError::new(e.to_string()))?;
    Ok(serde_json::to_value(dto)?)
}

/// Applies a JSON settings patch and runs synchronous side-effects (telemetry,
/// Labs auto-enable analytics, audio cues, tray/indicator refresh, hotkey/API sync).
pub fn apply_settings_patch_sync(
    state: &Arc<AppState>,
    patch: &Value,
) -> Result<(PersistedSettings, PersistedSettings), BridgeError> {
    let (prev, next) = state.apply_settings_patch_serialized(patch)?;
    if prev.hipaa_mode != next.hipaa_mode {
        state.analytics.sync_hipaa_mode(next.hipaa_mode);
    }
    if prev.analytics_enabled != next.analytics_enabled {
        state.analytics.set_analytics_enabled(next.analytics_enabled);
    }
    let labs_flags = [
        ("all_indicators", prev.labs_all_indicators_enabled, next.labs_all_indicators_enabled),
        ("smart_auto_stop", prev.labs_smart_auto_stop_enabled, next.labs_smart_auto_stop_enabled),
        ("glass_circle", prev.glass_circle_enabled, next.glass_circle_enabled),
        ("meeting_tags", prev.labs_meeting_tags_enabled, next.labs_meeting_tags_enabled),
    ];
    let labs_enabled_telemetry = !prev.extended_telemetry_enabled
        && next.extended_telemetry_enabled
        && labs_flags.iter().any(|(_, was, is)| !was && *is)
        && !patch
            .get("extendedTelemetryEnabled")
            .is_some_and(Value::is_boolean);
    if prev.extended_telemetry_enabled != next.extended_telemetry_enabled {
        let source = if labs_enabled_telemetry {
            "labs_auto_enable"
        } else {
            "privacy_settings"
        };
        state
            .analytics
            .set_extended_telemetry_enabled(next.extended_telemetry_enabled, source);
    }
    for (flag, was, is) in labs_flags {
        if was == is {
            continue;
        }
        state.analytics.capture(
            "labs_feature_flag_changed",
            build_props([
                ("flag", json!(flag)),
                ("enabled", json!(is)),
                (
                    "extended_telemetry_enabled",
                    json!(next.effective_extended_telemetry_enabled()),
                ),
                (
                    "auto_enabled_extended_telemetry",
                    json!(labs_enabled_telemetry && is),
                ),
            ]),
        );
    }
    if prev.beta_updates != next.beta_updates {
        state.analytics.set_beta_tester(next.beta_updates);
    }
    if prev.sounds_enabled != next.sounds_enabled
        || (prev.sounds_volume - next.sounds_volume).abs() > 1e-6
    {
        state
            .audio_cues
            .set_enabled_and_volume(next.sounds_enabled, next.sounds_volume as f32);
        if next.sounds_enabled
            && next.sounds_volume > 0.001
            && (!prev.sounds_enabled || prev.sounds_volume <= 0.001)
        {
            state.audio_cues.prewarm();
        }
    }
    if prev.launch_at_login != next.launch_at_login {
        let exe = std::env::current_exe().ok();
        let _ = set_launch_at_login(next.launch_at_login, exe.as_deref());
    }
    if prev.show_in_dock != next.show_in_dock {
        state.emit_host(HostEvent::SetSkipTaskbar(!next.show_in_dock));
    }
    if prev.labs_all_indicators_enabled != next.labs_all_indicators_enabled
        || prev.dictation_indicator_style != next.dictation_indicator_style
        || prev.bottom_pill_layout != next.bottom_pill_layout
        || prev.bottom_pill_position_x != next.bottom_pill_position_x
        || prev.bottom_pill_position_y != next.bottom_pill_position_y
        || prev.glass_circle_enabled != next.glass_circle_enabled
        || prev.glass_circle_hide_when_idle != next.glass_circle_hide_when_idle
        || prev.glass_circle_position_pinned != next.glass_circle_position_pinned
        || prev.glass_circle_position_x != next.glass_circle_position_x
        || prev.glass_circle_position_y != next.glass_circle_position_y
        || prev.glass_orb_size != next.glass_orb_size
        || prev.glass_orb_tint != next.glass_orb_tint
        || (prev.glass_orb_opacity - next.glass_orb_opacity).abs() > 1e-6
        || (prev.glass_orb_position_x - next.glass_orb_position_x).abs() > 1e-6
        || (prev.glass_orb_position_y - next.glass_orb_position_y).abs() > 1e-6
        || prev.notch_hidden != next.notch_hidden
        || prev.notch_idle_visible != next.notch_idle_visible
        || (prev.dictation_orb_hue - next.dictation_orb_hue).abs() > 1e-6
        || prev.meeting_indicator_style != next.meeting_indicator_style
        || prev.pinned_display_id != next.pinned_display_id
        || prev.microphone_selection != next.microphone_selection
        || prev.input_device_uid != next.input_device_uid
        || prev.follow_system_microphone != next.follow_system_microphone
        || prev.transcription_language != next.transcription_language
        || prev.primed_languages != next.primed_languages
    {
        state.emit_host(HostEvent::RefreshIndicator);
        state.emit_host(HostEvent::RefreshTrayMenu);
    }
    if (prev.meeting_recording_enabled && !next.meeting_recording_enabled)
        || (prev.meeting_auto_start_enabled && !next.meeting_auto_start_enabled)
    {
        state.cancel_in_flight_auto_start_for_disabled_settings();
    }
    if (prev.meeting_recording_enabled && !next.meeting_recording_enabled)
        || (prev.meeting_join_prompt_enabled && !next.meeting_join_prompt_enabled)
    {
        state.teardown_detect_prompt_if_open();
    }
    state.sync_hotkey_config();
    state.sync_local_api_server();
    Ok((prev, next))
}

fn push_settings_changed_and_refresh_indicator(state: &Arc<AppState>) {
    if let Ok(dto) = serde_json::to_value(state.full_settings_dto()) {
        state.push("settings.changed", dto);
    }
    state.refresh_active_indicator();
}

/// Switches dictation indicator to Glass Circle from the tray menu, matching Mac `AppDelegate`:
/// sets `bottomPill` + `glass` layout + `glassCircleEnabled`, or opens Settings > Indicator at
/// `#sec-glass-form` without mutating settings when enabling it would auto-enable Extended telemetry.
pub fn select_glass_circle_from_tray(state: &Arc<AppState>) -> bool {
    let s = state.settings.snapshot();
    if s.is_glass_circle_active() {
        return false;
    }
    if s.glass_circle_activation_requires_telemetry_disclosure() {
        state.emit_host(HostEvent::ShowMain {
            route: Some(json!({
                "screen": "settings",
                "section": "indicators",
                "anchor": "sec-glass-form",
            })),
        });
        return false;
    }
    let patch = json!({
        "dictationIndicatorStyle": "bottomPill",
        "bottomPillLayout": "glass",
        "glassCircleEnabled": true,
    });
    if apply_settings_patch_sync(state, &patch).is_ok() {
        push_settings_changed_and_refresh_indicator(state);
        true
    } else {
        false
    }
}

/// Switches from Glass Circle back to Glass Pill from the tray menu.
pub fn select_glass_pill_from_tray(state: &Arc<AppState>) {
    if !state.settings.snapshot().glass_circle_enabled {
        return;
    }
    if apply_settings_patch_sync(state, &json!({ "glassCircleEnabled": false })).is_ok() {
        push_settings_changed_and_refresh_indicator(state);
    }
}

/// Selects a dictation indicator style from the tray menu, disabling Glass Circle when
/// `bottomPill` is picked so the pill form takes precedence cleanly.
pub fn select_indicator_style_from_tray(state: &Arc<AppState>, style: &str) {
    let s = state.settings.snapshot();
    let patch = if style == "bottomPill" && s.glass_circle_enabled {
        json!({
            "dictationIndicatorStyle": style,
            "glassCircleEnabled": false,
        })
    } else {
        json!({ "dictationIndicatorStyle": style })
    };
    if apply_settings_patch_sync(state, &patch).is_ok() {
        push_settings_changed_and_refresh_indicator(state);
    }
}

/// Toggles `glassCirclePositionPinned` from the tray menu.
pub fn toggle_glass_circle_position_pinned_from_tray(state: &Arc<AppState>) {
    let next_pinned = !state.settings.snapshot().glass_circle_position_pinned;
    if apply_settings_patch_sync(state, &json!({ "glassCirclePositionPinned": next_pinned })).is_ok() {
        push_settings_changed_and_refresh_indicator(state);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ai::convex::{AuthEnvironmentConfig, ConvexClient};
    use crate::paths::AppPaths;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    async fn spawn_mock_convex(value_json: &str) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let body = format!(r#"{{"status":"success","value":{value_json}}}"#);
        tokio::spawn(async move {
            if let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = [0u8; 2048];
                let _ = sock.read(&mut buf).await;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });
        format!("http://127.0.0.1:{port}")
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn finish_sign_in_rejects_empty_profile_and_stale_generation() {
        let tmp = tempfile::tempdir().unwrap();
        let url1 = spawn_mock_convex("{}").await;
        let state1 = AppState::new_with_convex(
            AppPaths::from_root(tmp.path().join("a")),
            tokio::runtime::Handle::current(),
            ConvexClient::new(AuthEnvironmentConfig {
                convex_url: url1,
                auth_base_url: "https://www.onresonant.com".into(),
            }),
        )
        .unwrap();
        let g1 = state1.current_generation();
        let e1 = state1.begin_auth_attempt(None);
        let res1 =
            finish_sign_in(&state1, "unverified_tok", Some("attacker@example.com"), e1, g1).await;
        assert!(res1.is_err());
        assert!(state1
            .settings
            .get_secret(SECRET_CONVEX_TOKEN)
            .unwrap()
            .is_none());

        let url2 = spawn_mock_convex(r#"{"_id":"u1","email":"user@example.com"}"#).await;
        let state2 = AppState::new_with_convex(
            AppPaths::from_root(tmp.path().join("b")),
            tokio::runtime::Handle::current(),
            ConvexClient::new(AuthEnvironmentConfig {
                convex_url: url2,
                auth_base_url: "https://www.onresonant.com".into(),
            }),
        )
        .unwrap();
        let stale_gen = state2.current_generation();
        let e2 = state2.begin_auth_attempt(None);
        state2.bump_generation();
        let res2 = finish_sign_in(&state2, "valid_tok", None, e2, stale_gen).await;
        assert!(res2.is_err());
        assert!(state2
            .settings
            .get_secret(SECRET_CONVEX_TOKEN)
            .unwrap()
            .is_none());

        // Cancelling or starting a new attempt invalidates the prior attempt's token write.
        let url3 = spawn_mock_convex(r#"{"_id":"u1","email":"user@example.com"}"#).await;
        let state3 = AppState::new_with_convex(
            AppPaths::from_root(tmp.path().join("c")),
            tokio::runtime::Handle::current(),
            ConvexClient::new(AuthEnvironmentConfig {
                convex_url: url3,
                auth_base_url: "https://www.onresonant.com".into(),
            }),
        )
        .unwrap();
        let g3 = state3.current_generation();
        let e3 = state3.begin_auth_attempt(None);
        state3.cancel_pending_auth();
        let res3 = finish_sign_in(&state3, "cancelled_tok", None, e3, g3).await;
        assert!(res3.is_err());
        assert!(state3
            .settings
            .get_secret(SECRET_CONVEX_TOKEN)
            .unwrap()
            .is_none());

        let url4 = spawn_mock_convex(r#"{"_id":"u1","email":"user@example.com"}"#).await;
        let state4 = AppState::new_with_convex(
            AppPaths::from_root(tmp.path().join("d")),
            tokio::runtime::Handle::current(),
            ConvexClient::new(AuthEnvironmentConfig {
                convex_url: url4,
                auth_base_url: "https://www.onresonant.com".into(),
            }),
        )
        .unwrap();
        let g4 = state4.current_generation();
        let e4_old = state4.begin_auth_attempt(None);
        let _e4_new = state4.begin_auth_attempt(None);
        let res4 = finish_sign_in(&state4, "superseded_tok", None, e4_old, g4).await;
        assert!(res4.is_err());
        assert!(state4
            .settings
            .get_secret(SECRET_CONVEX_TOKEN)
            .unwrap()
            .is_none());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn malformed_auth_requests_preserve_active_attempt() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        let (tx, mut rx) = tokio::sync::oneshot::channel::<()>();
        let epoch = state.begin_auth_attempt(Some(tx));

        let pw_res = handle(Arc::clone(&state), Surface::Auth, "auth.password", &Map::new(), None).await;
        assert!(pw_res.is_err());
        let vc_res = handle(Arc::clone(&state), Surface::Auth, "auth.verifyCode", &Map::new(), None).await;
        assert!(vc_res.is_err());

        let lc = state.auth_lifecycle.lock().unwrap();
        assert_eq!(lc.active_attempt, Some(epoch));
        assert_eq!(lc.epoch, epoch);
        assert!(rx.try_recv().is_err());
    }

    // ── Onboarding first activation ───────────────────────────────────────

    async fn onboarding_state() -> (tempfile::TempDir, Arc<AppState>) {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::new(AppPaths::from_root(tmp.path()), tokio::runtime::Handle::current())
            .unwrap();
        (tmp, state)
    }

    fn params(v: Value) -> Map<String, Value> {
        v.as_object().cloned().unwrap_or_default()
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_selected_mic_round_trips_through_select_mic() {
        let (_tmp, state) = onboarding_state().await;
        for selection in ["automatic", "systemDefault", "usb-mic-uid-1"] {
            let snap = handle(
                Arc::clone(&state),
                Surface::Onboarding,
                "onboarding.selectMic",
                &params(json!({ "selection": selection })), None,
)
            .await
            .unwrap();
            assert_eq!(snap["selectedMic"], selection, "selection {selection} must round-trip");
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_practice_gate_starts_locked_and_resolves_on_skip() {
        let (_tmp, state) = onboarding_state().await;
        let snap = handle(
            Arc::clone(&state),
            Surface::Onboarding,
            "onboarding.setStep",
            &params(json!({ "step": "practice" })), None,
)
        .await
        .unwrap();
        assert_eq!(snap["step"], "practice");
        assert_eq!(snap["stepIndex"], 2);
        assert_eq!(snap["canContinuePractice"], false);
        assert_eq!(snap["showsMicrophonePicker"], true);
        assert!(snap["skipReason"].is_null(), "skip stays hidden before any failure or timeout");

        // Two failed attempts unlock the escape hatch.
        state.record_onboarding_practice_failure(true);
        let snap = state.onboarding_snapshot_dto();
        assert_eq!(snap.failed_attempts, 1);
        assert!(snap.last_failure_was_microphone_start);
        assert!(snap.skip_reason.is_none());
        state.record_onboarding_practice_failure(false);
        let snap = state.onboarding_snapshot_dto();
        assert_eq!(snap.skip_reason.as_deref(), Some("attempt_failed"));
        assert!(!snap.last_failure_was_microphone_start);

        let snap = handle(Arc::clone(&state), Surface::Onboarding, "onboarding.skipPractice", &Map::new(), None)
            .await
            .unwrap();
        assert_eq!(snap["practiceOutcome"], "skipped");
        assert_eq!(snap["canContinuePractice"], true);
        assert_eq!(snap["showsMicrophonePicker"], false);
        assert!(snap["skipReason"].is_null());
        assert_eq!(state.onboarding.lock().unwrap().skip_reason.as_deref(), Some("attempt_failed"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_rejects_unknown_steps() {
        let (_tmp, state) = onboarding_state().await;
        let res = handle(
            Arc::clone(&state),
            Surface::Onboarding,
            "onboarding.setStep",
            &params(json!({ "step": "bogus" })), None,
)
        .await;
        assert!(res.is_err());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_reopen_resets_runtime_state() {
        let (_tmp, state) = onboarding_state().await;
        {
            let mut onb = state.onboarding.lock().unwrap();
            onb.practice_outcome = Some("transcribed".into());
            onb.practice_preview = Some("old words".into());
            onb.delivered_app_name = Some("Notepad".into());
            onb.failed_attempts = 3;
            onb.last_failure_was_mic_start = true;
            onb.is_finishing_capture = true;
            onb.skip_delay_elapsed = true;
        }
        let gen_before = state.onboarding.lock().unwrap().practice_timer_generation;
        handle(Arc::clone(&state), Surface::Main, "onboarding.reopen", &params(json!({ "step": "welcome" })), None)
            .await
            .unwrap();
        let onb = state.onboarding.lock().unwrap().clone();
        assert!(onb.practice_outcome.is_none());
        assert!(onb.practice_preview.is_none());
        assert!(onb.delivered_app_name.is_none());
        assert_eq!(onb.failed_attempts, 0);
        assert!(!onb.last_failure_was_mic_start);
        assert!(!onb.is_finishing_capture);
        assert!(!onb.skip_delay_elapsed);
        assert_ne!(onb.practice_timer_generation, gen_before, "any armed timer must be invalidated");
        let s = state.settings.snapshot();
        assert!(!s.onboarding_completed);
        assert_eq!(s.onboarding_resume_step, "welcome");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_snapshot_model_is_not_ready_while_downloading() {
        let (_tmp, state) = onboarding_state().await;
        let model_id = state.onboarding_snapshot_dto().model.id;
        {
            let mut dl = state.downloads.lock().unwrap();
            dl.dictation_active.insert(model_id.clone(), crate::models::DownloadCancelToken::new());
            dl.dictation_status.insert(
                model_id.clone(),
                crate::app_state::DownloadStatus {
                    progress: 0.42,
                    status_text: Some("Downloading Parakeet v3…".into()),
                    error: None,
                    phase: crate::models::DownloadPhase::Downloading,
                },
            );
        }
        let snap = state.onboarding_snapshot_dto();
        assert!(!snap.model.ready);
        assert!(snap.model.is_downloading);
        assert!((snap.model.progress - 0.42).abs() < 1e-9);
        assert_eq!(snap.model.status_text.as_deref(), Some("Downloading Parakeet v3…"));

        {
            let mut dl = state.downloads.lock().unwrap();
            dl.dictation_active.remove(&model_id);
            dl.dictation_status.insert(
                model_id.clone(),
                crate::app_state::DownloadStatus {
                    progress: 0.0,
                    status_text: None,
                    error: Some("network down".into()),
                    phase: crate::models::DownloadPhase::Preparing,
                },
            );
        }
        let snap = state.onboarding_snapshot_dto();
        assert!(!snap.model.ready);
        assert_eq!(snap.model.error.as_deref(), Some("network down"));
        state.arm_onboarding_practice();
        assert_eq!(state.onboarding_snapshot_dto().skip_reason.as_deref(), Some("model_error"));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_practice_reports_already_activated_after_earlier_dictation() {
        let (_tmp, state) = onboarding_state().await;
        state
            .store
            .insert_dictation(&crate::db::DictationRecord {
                id: "d1".into(),
                title: "Hello".into(),
                text: "Hello there".into(),
                raw_text: None,
                created_at: Utc::now().to_rfc3339(),
                app_name: None,
                bundle_id: None,
                url: None,
                duration_seconds: 1.0,
                word_count: 2,
                folder_path: None,
                audio_path: None,
                tags: Vec::new(),
                context_json: None,
                mode: "dictation".into(),
                external_id: None,
            })
            .unwrap();
        let snap = handle(
            Arc::clone(&state),
            Surface::Onboarding,
            "onboarding.setStep",
            &params(json!({ "step": "practice" })), None,
)
        .await
        .unwrap();
        assert_eq!(snap["practiceOutcome"], "already_activated");
        assert_eq!(snap["canContinuePractice"], true);
        assert!(snap["practicePreview"].is_null());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn onboarding_finish_defaults_agent_access_and_completes() {
        let (_tmp, state) = onboarding_state().await;
        assert!(state.onboarding_snapshot_dto().agent_access_enabled, "first run starts with the switch on");
        let res = handle(Arc::clone(&state), Surface::Onboarding, "onboarding.finish", &params(json!({ "enableAgentAccess": false })), None)
            .await
            .unwrap();
        assert_eq!(res["ok"], true);
        let s = state.settings.snapshot();
        assert!(s.onboarding_completed);
        assert_eq!(s.onboarding_resume_step, "done");
        // Reopening starts the switch from what the user chose.
        handle(Arc::clone(&state), Surface::Main, "onboarding.reopen", &Map::new(), None).await.unwrap();
        let s = state.settings.snapshot();
        let expected = s.agent_access_enabled || s.mcp_server_enabled || s.local_api_enabled;
        assert_eq!(state.onboarding_snapshot_dto().agent_access_enabled, expected);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn tray_circle_selection_discloses_telemetry_or_enables_and_resets_via_shared_pipeline() {
        let (_tmp, state) = onboarding_state().await;
        let host_events = Arc::new(std::sync::Mutex::new(Vec::<HostEvent>::new()));
        let host_log = Arc::clone(&host_events);
        state.set_host_sink(Some(Arc::new(move |ev| {
            host_log.lock().unwrap().push(ev);
        })));

        // Analytics enabled, extended telemetry off -> disclosure required: no mutation, opens #sec-glass-form.
        state
            .settings
            .update(|s| {
                s.analytics_enabled = true;
                s.hipaa_mode = false;
                s.extended_telemetry_enabled = false;
                s.glass_circle_enabled = false;
            })
            .unwrap();
        assert!(!select_glass_circle_from_tray(&state));
        assert!(!state.settings.snapshot().glass_circle_enabled);
        let opened_anchor = host_events.lock().unwrap().iter().any(|ev| match ev {
            HostEvent::ShowMain { route: Some(r) } => {
                r["section"] == "indicators" && r["anchor"] == "sec-glass-form"
            }
            _ => false,
        });
        assert!(opened_anchor, "expected ShowMain to sec-glass-form");

        // When extended telemetry is already on, tray activates Circle -> bottomPill + glass + circle.
        state
            .settings
            .update(|s| {
                s.extended_telemetry_enabled = true;
                s.labs_all_indicators_enabled = true;
                s.dictation_indicator_style = "glassOrb".to_string();
            })
            .unwrap();
        assert!(select_glass_circle_from_tray(&state));
        let s = state.settings.snapshot();
        assert!(s.is_glass_circle_active());
        assert_eq!(s.dictation_indicator_style, "bottomPill");
        assert_eq!(s.bottom_pill_layout, "glass");

        // Pin position toggle & Selecting Bottom Pill disables Glass Circle.
        toggle_glass_circle_position_pinned_from_tray(&state);
        assert!(state.settings.snapshot().glass_circle_position_pinned);
        select_indicator_style_from_tray(&state, "bottomPill");
        let after_pill = state.settings.snapshot();
        assert!(!after_pill.glass_circle_enabled);
        assert_eq!(after_pill.dictation_indicator_style, "bottomPill");

        // Glass pill toggle turns off circle when enabled via glass-only mode.
        state
            .settings
            .update(|s| {
                s.labs_all_indicators_enabled = false;
                s.glass_circle_enabled = true;
            })
            .unwrap();
        select_glass_pill_from_tray(&state);
        assert!(!state.settings.snapshot().glass_circle_enabled);
    }
}
