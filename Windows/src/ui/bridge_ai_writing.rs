use std::collections::HashMap;
use std::sync::Arc;

use chrono::Utc;
use serde_json::{json, Map, Value};
use uuid::Uuid;

use crate::ai::{AIEngineService, AITaskKind};
use crate::app_state::{AppState, SECRET_BYOK_API_KEY, SECRET_LOCAL_AI_API_KEY};
use crate::commands::pairing::build_agent_setup_instructions;
use crate::commands::{
    command_webhook_headers_secret_name, command_webhook_secret_name, is_valid_webhook_id,
    make_destination_from_save, make_webhook_id, merged_extra_headers, validate_webhook_url,
    webhook_endpoint_origin, CommandWebhookAuthMode, CommandWebhookDTO, CommandWebhookPreset,
    CommandWebhookSender, CommandWebhookTestResult, SaveCommandWebhookParams,
};
use crate::db::{DictionaryEntryDTO, DictionaryWordRecord, SmartLinkDTO};
use crate::ui::bridge::{opt_bool, opt_str, req_str, BridgeError};
use crate::win32::paste::copy_to_clipboard;
use crate::win32::shell::{open_agent_deep_link, pick_folder};

pub async fn handle(
    state: Arc<AppState>,
    method: &str,
    params: &Map<String, Value>,
) -> Result<Value, BridgeError> {
    match method {
        // --- Dictionary ---
        "dictionary.list" => Ok(dictionary_list_json(&state)?),
        "dictionary.add" => {
            let written = req_str(params, "written")?.trim().to_string();
            if written.is_empty() {
                return Err(BridgeError::new("Enter a written replacement."));
            }
            let spoken = opt_str(params, "spoken")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| written.to_lowercase());
            state.store.insert_dictionary_word(&DictionaryWordRecord {
                id: Uuid::new_v4().to_string(),
                spoken,
                written,
                auto_learned: false,
                suppressed: false,
                created_at: Utc::now().to_rfc3339(),
            })?;
            dictionary_list_json(&state)
        }
        "dictionary.delete" => {
            let id = req_str(params, "id")?;
            let _ = state.store.delete_dictionary_word(&id)?;
            dictionary_list_json(&state)
        }

        // --- Smart Links ---
        "smartLinks.list" => Ok(serde_json::to_value(state.store.list_smart_links()?)?),
        "smartLinks.add" => {
            let trigger = req_str(params, "trigger")?.trim().to_string();
            let url = req_str(params, "url")?.trim().to_string();
            if trigger.is_empty() || url.is_empty() {
                return Err(BridgeError::new("Trigger and URL are required."));
            }
            let label = opt_str(params, "label")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| trigger.clone());
            let is_enabled = opt_bool(params, "isEnabled").unwrap_or(true);
            state.store.insert_smart_link(&SmartLinkDTO {
                id: Uuid::new_v4().to_string(),
                trigger,
                url,
                label,
                is_enabled,
            })?;
            Ok(serde_json::to_value(state.store.list_smart_links()?)?)
        }
        "smartLinks.update" => {
            let id = req_str(params, "id")?;
            let existing = state
                .store
                .list_smart_links()?
                .into_iter()
                .find(|l| l.id == id)
                .ok_or_else(|| BridgeError::new("Smart link not found"))?;
            let updated = SmartLinkDTO {
                id,
                trigger: opt_str(params, "trigger").unwrap_or(existing.trigger),
                url: opt_str(params, "url").unwrap_or(existing.url),
                label: opt_str(params, "label").unwrap_or(existing.label),
                is_enabled: opt_bool(params, "isEnabled").unwrap_or(existing.is_enabled),
            };
            state.store.update_smart_link(&updated)?;
            Ok(serde_json::to_value(state.store.list_smart_links()?)?)
        }
        "smartLinks.delete" => {
            let id = req_str(params, "id")?;
            let _ = state.store.delete_smart_link(&id)?;
            Ok(serde_json::to_value(state.store.list_smart_links()?)?)
        }

        // --- AI Status & Configuration ---
        "ai.status" => ai_status_json(&state).await,
        "ai.update" => {
            if let Some(key) = opt_str(params, "byokApiKey") {
                if !key.trim().is_empty() {
                    state.settings.set_secret(SECRET_BYOK_API_KEY, key.trim())?;
                }
            }
            if let Some(key) = opt_str(params, "localAIApiKey") {
                if !key.trim().is_empty() {
                    state
                        .settings
                        .set_secret(SECRET_LOCAL_AI_API_KEY, key.trim())?;
                }
            }
            state.settings.update(|s| {
                if let Some(v) = opt_str(params, "mode") {
                    s.ai_processing_mode = v;
                }
                if let Some(v) = opt_bool(params, "dictationCleanupEnabled") {
                    s.ai_dictation_cleanup_enabled = v;
                }
                if let Some(v) = opt_bool(params, "useCLIInAuto") {
                    s.ai_use_cli_in_auto = v;
                }
                if let Some(v) = opt_str(params, "byokProvider") {
                    s.ai_byok_provider = v;
                }
                if let Some(v) = opt_str(params, "byokModel") {
                    s.ai_byok_model = v;
                }
                if let Some(v) = opt_str(params, "byokBaseUrl") {
                    s.ai_byok_base_url = v;
                }
                if let Some(v) = opt_str(params, "localAIPreset") {
                    s.local_ai_provider_preset = v;
                }
                if let Some(v) = opt_str(params, "localAIEndpointUrl") {
                    s.local_ai_endpoint_url = v;
                }
                if let Some(v) = opt_str(params, "localAIModel") {
                    s.local_ai_model_name = v;
                }
                if let Some(v) = opt_str(params, "preferredCLI") {
                    s.ai_preferred_cli = v;
                }
            })?;
            AIEngineService::invalidate_probe_cache();
            state.push("meeting.changed", Value::Null);
            ai_status_json(&state).await
        }
        "ai.clearKey" => {
            let target = req_str(params, "target")?;
            match target.as_str() {
                "byok" => {
                    state.settings.delete_secret(SECRET_BYOK_API_KEY)?;
                }
                "local_ai" => {
                    state.settings.delete_secret(SECRET_LOCAL_AI_API_KEY)?;
                }
                _ => return Err(BridgeError::new("Malformed parameters")),
            }
            AIEngineService::invalidate_probe_cache();
            state.push("meeting.changed", Value::Null);
            ai_status_json(&state).await
        }
        "ai.test" => {
            let cfg = state.ai_config();
            let target = match cfg.mode {
                crate::ai::AIProcessingMode::LocalAi => "local_ai".to_string(),
                crate::ai::AIProcessingMode::Byok => "byok".to_string(),
                crate::ai::AIProcessingMode::Cli => "cli".to_string(),
                _ => {
                    let caps = AIEngineService::probe_capabilities(&cfg).await;
                    AIEngineService::resolve(&cfg, &caps, crate::ai::AITaskKind::MeetingAsk).engine_id
                }
            };
            let res = AIEngineService::test_connection(&target, &cfg).await;
            Ok(serde_json::to_value(res)?)
        }

        // --- Personalization ---
        "personalization.status" => personalization_status_json(&state),
        "personalization.setCloudExamples" => {
            let enabled = params
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            state.settings.update(|s| {
                s.cloud_personalization_examples_enabled = enabled;
            })?;
            personalization_status_json(&state)
        }
        "personalization.toggleEntity" => {
            let id = req_str(params, "id")?;
            let action = req_str(params, "action")?;
            if action == "pin" {
                let current = state
                    .store
                    .list_personalization_entities()?
                    .into_iter()
                    .find(|e| e.id == id)
                    .map(|e| e.is_user_pinned)
                    .unwrap_or(false);
                let _ = state.store.set_personalization_entity_pinned(&id, !current)?;
            } else {
                let next_suppressed = opt_bool(params, "isSuppressed").unwrap_or(true);
                let _ = state
                    .store
                    .set_personalization_entity_suppressed(&id, next_suppressed)?;
            }
            personalization_status_json(&state)
        }
        "personalization.togglePreference" => {
            let id = req_str(params, "id")?;
            let is_suppressed = params
                .get("isSuppressed")
                .and_then(Value::as_bool)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let _ = state.store.set_format_pref_suppressed(&id, is_suppressed)?;
            personalization_status_json(&state)
        }
        "personalization.reset" => {
            state.reset_personalization_serialized()?;
            personalization_status_json(&state)
        }

        // --- AI Commands / CLI Targets & Webhooks ---
        "commands.run" => {
            let prompt = req_str(params, "prompt")?;
            let bot_id = opt_str(params, "botId");
            let folder_path = opt_str(params, "folderPath");
            let outcome = state
                .run_ai_command(
                    &prompt,
                    bot_id.as_deref(),
                    folder_path.as_deref(),
                    0.0,
                    None,
                    false,
                )
                .await;
            Ok(serde_json::to_value(outcome)?)
        }
        "commands.pickFolder" => {
            let picked = pick_folder(0, "Select Workspace Folder").unwrap_or(None);
            Ok(json!({
                "path": picked.map(|p| p.to_string_lossy().to_string()),
            }))
        }
        "commands.targets" => {
            let s = state.settings.snapshot();
            let mut targets: Vec<Value> = s
                .ai_command_webhooks
                .iter()
                .filter(|w| is_valid_webhook_id(&w.id))
                .map(|w| {
                    let has_secret = state
                        .settings
                        .get_secret(&command_webhook_secret_name(&w.id))
                        .ok()
                        .flatten()
                        .is_some_and(|sec| !sec.trim().is_empty());
                    json!({
                        "id": w.id,
                        "name": w.name,
                        "installed": w.enabled,
                        "supportsDeepLink": true,
                        "kind": "webhook",
                        "preset": w.preset.wire(),
                        "host": w.host(),
                        "hasSecret": has_secret,
                        "enabled": w.enabled,
                        "triggerPrefix": w.trigger_prefix,
                    })
                })
                .collect();

            let clis = AIEngineService::detect_subscription_clis();
            let has = |id: &str| clis.iter().any(|c| c.id == id);
            targets.extend([
                json!({ "id": "claude-code", "name": "Claude Code", "installed": has("claude"), "supportsDeepLink": false, "kind": "local" }),
                json!({ "id": "codex", "name": "OpenAI Codex CLI", "installed": has("codex"), "supportsDeepLink": false, "kind": "local" }),
                json!({ "id": "gemini", "name": "Gemini CLI", "installed": has("gemini"), "supportsDeepLink": false, "kind": "local" }),
            ]);
            Ok(Value::Array(targets))
        }
        "commands.webhooks.list" => Ok(command_webhooks_list_json(&state)?),
        "commands.webhooks.save" => {
            let parsed: SaveCommandWebhookParams = serde_json::from_value(Value::Object(params.clone()))
                .map_err(|_| BridgeError::new("Malformed parameters"))?;
            let name = parsed.name.trim().to_string();
            if name.is_empty() {
                return Err(BridgeError::new("Enter a connection name."));
            }
            validate_webhook_url(&parsed.url).map_err(BridgeError::new)?;

            let snapshot = state.settings.snapshot();
            let (resolved_id, existing) = match parsed.id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                Some(raw) => {
                    if !is_valid_webhook_id(raw) {
                        return Err(BridgeError::new("Invalid webhook identifier."));
                    }
                    let found = snapshot
                        .ai_command_webhooks
                        .iter()
                        .find(|w| w.id == raw)
                        .cloned()
                        .ok_or_else(|| BridgeError::new("Webhook destination not found."))?;
                    (raw.to_string(), Some(found))
                }
                None => (make_webhook_id(), None),
            };

            let auth_mode = parsed
                .auth_mode
                .as_deref()
                .map(CommandWebhookAuthMode::from_wire)
                .unwrap_or(CommandWebhookAuthMode::Bearer);
            let origin_changed = existing
                .as_ref()
                .is_some_and(|ex| webhook_endpoint_origin(&parsed.url) != webhook_endpoint_origin(&ex.url));
            let supplied_secret_trimmed = parsed
                .secret
                .as_deref()
                .map(|v| v.trim_matches([' ', '\t']))
                .unwrap_or("");
            let pairing_secret = if parsed.clear_secret != Some(true)
                && supplied_secret_trimmed.is_empty()
            {
                parsed
                    .pairing_session_id
                    .as_deref()
                    .and_then(|sid| state.command_pairing.consume_pairing_secret(sid, &parsed.url))
            } else {
                None
            };
            let effective_secret_trimmed = if !supplied_secret_trimmed.is_empty() {
                supplied_secret_trimmed
            } else {
                pairing_secret.as_deref().unwrap_or("")
            };
            if origin_changed
                && auth_mode != CommandWebhookAuthMode::None
                && (parsed.clear_secret == Some(true) || effective_secret_trimmed.is_empty())
            {
                return Err(BridgeError::new(
                    "Endpoint changed. Enter a new webhook key before saving.",
                ));
            }

            let previous_headers = if existing.is_some() && !origin_changed {
                read_command_webhook_headers(&state, &resolved_id).unwrap_or_default()
            } else {
                HashMap::new()
            };
            let merged_headers = merged_extra_headers(
                &previous_headers,
                if origin_changed {
                    None
                } else {
                    parsed.keep_extra_header_names.as_deref()
                },
                parsed.extra_headers.as_ref(),
            );
            let mut header_names: Vec<String> = merged_headers.keys().cloned().collect();
            header_names.sort();

            let destination = make_destination_from_save(
                resolved_id.clone(),
                &parsed,
                name,
                header_names,
            );
            let candidate_secret = parsed
                .secret
                .as_deref()
                .filter(|v| !v.trim_matches([' ', '\t']).is_empty())
                .or(pairing_secret.as_deref());
            CommandWebhookSender::validate_headers_and_auth(
                &destination,
                candidate_secret,
                &merged_headers,
                false,
            )
            .map_err(BridgeError::new)?;

            let secret_name = command_webhook_secret_name(&resolved_id);
            if parsed.clear_secret == Some(true)
                || (origin_changed && auth_mode == CommandWebhookAuthMode::None)
            {
                state.settings.delete_secret(&secret_name)?;
            } else if !effective_secret_trimmed.is_empty() {
                state
                    .settings
                    .set_secret(&secret_name, candidate_secret.unwrap_or(effective_secret_trimmed))?;
            }

            let headers_secret_name = command_webhook_headers_secret_name(&resolved_id);
            if merged_headers.is_empty() {
                state.settings.delete_secret(&headers_secret_name)?;
            } else {
                let encoded = serde_json::to_string(&merged_headers)?;
                state.settings.set_secret(&headers_secret_name, &encoded)?;
            }

            state.settings.update(|s| {
                if let Some(slot) = s.ai_command_webhooks.iter_mut().find(|w| w.id == resolved_id) {
                    *slot = destination;
                } else {
                    s.ai_command_webhooks.push(destination);
                }
                if parsed.set_as_default == Some(true) {
                    s.ai_command_default_bot_id = resolved_id.clone();
                }
            })?;
            if let Some(ref sid) = parsed.pairing_session_id {
                state.command_pairing.clear_pending_session_if_matching(sid);
            }
            command_webhooks_list_json(&state)
        }
        "commands.webhooks.delete" => {
            let id = req_str(params, "id")?.trim().to_string();
            if !is_valid_webhook_id(&id) {
                return Err(BridgeError::new("Invalid webhook identifier."));
            }
            state
                .settings
                .delete_secret(&command_webhook_secret_name(&id))?;
            state
                .settings
                .delete_secret(&command_webhook_headers_secret_name(&id))?;
            state.settings.update(|s| {
                s.ai_command_webhooks.retain(|w| w.id != id);
                if s.ai_command_default_bot_id == id {
                    s.ai_command_default_bot_id = "claude-code".to_string();
                }
                s.ai_command_folder_bindings.retain(|b| b.bot_id != id);
            })?;
            command_webhooks_list_json(&state)
        }
        "commands.webhooks.test" => {
            #[derive(serde::Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct TestParams {
                id: Option<String>,
                draft: Option<SaveCommandWebhookParams>,
                prompt: Option<String>,
            }
            let p: TestParams = serde_json::from_value(Value::Object(params.clone()))
                .map_err(|_| BridgeError::new("Malformed parameters"))?;
            let sample_prompt = p
                .prompt
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Test command from Resonant")
                .to_string();

            let s = state.settings.snapshot();
            let (destination, secret, extra_headers) = if let Some(draft) = p.draft {
                let dname = draft.name.trim();
                let resolved_name = if dname.is_empty() {
                    "Webhook Test".to_string()
                } else {
                    dname.to_string()
                };
                let existing = draft
                    .id
                    .as_deref()
                    .map(str::trim)
                    .filter(|raw| is_valid_webhook_id(raw))
                    .and_then(|raw| s.ai_command_webhooks.iter().find(|w| w.id == raw).cloned());
                let origin_changed = existing
                    .as_ref()
                    .is_some_and(|ex| webhook_endpoint_origin(&draft.url) != webhook_endpoint_origin(&ex.url));
                let auth_mode = draft
                    .auth_mode
                    .as_deref()
                    .map(CommandWebhookAuthMode::from_wire)
                    .unwrap_or(CommandWebhookAuthMode::Bearer);
                let draft_secret_trimmed = draft
                    .secret
                    .as_deref()
                    .map(|v| v.trim_matches([' ', '\t']))
                    .unwrap_or("");
                if origin_changed
                    && auth_mode != CommandWebhookAuthMode::None
                    && (draft.clear_secret == Some(true) || draft_secret_trimmed.is_empty())
                {
                    let res = CommandWebhookTestResult {
                        ok: false,
                        status_code: None,
                        latency_ms: 0,
                        message: "Endpoint changed. Enter a new webhook key before testing.".to_string(),
                        response_preview: None,
                    };
                    return Ok(serde_json::to_value(res)?);
                }

                let previous_headers = if let Some(ref ex) = existing {
                    if !origin_changed {
                        read_command_webhook_headers(&state, &ex.id).unwrap_or_default()
                    } else {
                        HashMap::new()
                    }
                } else {
                    HashMap::new()
                };
                let extra_headers = merged_extra_headers(
                    &previous_headers,
                    if origin_changed {
                        None
                    } else {
                        draft.keep_extra_header_names.as_deref()
                    },
                    draft.extra_headers.as_ref(),
                );
                let mut header_names: Vec<String> = extra_headers.keys().cloned().collect();
                header_names.sort();

                let dest_id = existing
                    .as_ref()
                    .map(|e| e.id.clone())
                    .unwrap_or_else(make_webhook_id);
                let dest = make_destination_from_save(dest_id, &draft, resolved_name, header_names);
                let sec = if draft.clear_secret == Some(true) {
                    None
                } else if !draft_secret_trimmed.is_empty() {
                    draft.secret
                } else if let Some(paired_secret) = draft
                    .pairing_session_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|sid| !sid.is_empty())
                    .and_then(|sid| state.command_pairing.peek_pairing_secret(sid, &draft.url))
                {
                    Some(paired_secret)
                } else if !origin_changed {
                    existing.as_ref().and_then(|ex| {
                        state
                            .settings
                            .get_secret(&command_webhook_secret_name(&ex.id))
                            .ok()
                            .flatten()
                    })
                } else {
                    None
                };
                (dest, sec, extra_headers)
            } else if let Some(id) = p.id.as_deref().map(str::trim).filter(|raw| is_valid_webhook_id(raw)) {
                let existing = s
                    .ai_command_webhooks
                    .iter()
                    .find(|w| w.id == id)
                    .cloned()
                    .ok_or_else(|| BridgeError::new("Webhook destination not found."))?;
                let sec = state
                    .settings
                    .get_secret(&command_webhook_secret_name(&existing.id))
                    .ok()
                    .flatten();
                let headers = match read_command_webhook_headers(&state, &existing.id) {
                    Ok(h) => h,
                    Err(e) if !existing.extra_header_names.is_empty() => return Err(e),
                    Err(_) => HashMap::new(),
                };
                if !existing.extra_header_names.is_empty() && headers.is_empty() {
                    return Err(BridgeError::new(format!(
                        "Saved headers for {} are missing from Windows Credential Store.",
                        existing.name
                    )));
                }
                (existing, sec, headers)
            } else {
                return Err(BridgeError::new("Webhook destination not found."));
            };

            let res = state
                .command_webhooks
                .send(
                    &destination,
                    &sample_prompt,
                    secret.as_deref(),
                    &extra_headers,
                    s.hipaa_mode,
                    None,
                )
                .await;
            Ok(serde_json::to_value(res)?)
        }
        "commands.pairing.start" => {
            let preset_raw = req_str(params, "preset")?;
            let launch_app = opt_bool(params, "launchApp").unwrap_or(false);
            let preset = CommandWebhookPreset::from_wire(&preset_raw);
            let start = state
                .command_pairing
                .start_pairing(preset, &state.tokio_rt)
                .await
                .map_err(|e| BridgeError::new(format!("Could not start pairing server: {e}")))?;
            let compact = build_agent_setup_instructions(
                preset,
                &start.callback_url,
                &start.deep_link_url,
                true,
            );
            let full = build_agent_setup_instructions(
                preset,
                &start.callback_url,
                &start.deep_link_url,
                false,
            );
            let mut launched_app = false;
            let mut launch_method: Option<String> = None;
            let mut launch_message: Option<String> = None;
            let copied_to_clipboard = copy_to_clipboard(&full).is_ok();
            if launch_app {
                let encoded: String =
                    url::form_urlencoded::byte_serialize(compact.as_bytes()).collect();
                let target = match preset {
                    CommandWebhookPreset::Grokbot => {
                        Some(("GrokBot", format!("grokbot://app/v1/prompt?text={encoded}")))
                    }
                    CommandWebhookPreset::Openclaw => {
                        Some(("OpenClaw", format!("openclaw://agent?message={encoded}")))
                    }
                    _ => None,
                };
                if let Some((label, uri)) = target {
                    if open_agent_deep_link(&uri).is_ok() {
                        launched_app = true;
                        launch_method = Some("deeplink".to_string());
                        launch_message = Some(if copied_to_clipboard {
                            format!("Opened {label} — setup instructions copied too.")
                        } else {
                            format!("Opened {label}.")
                        });
                    } else if copied_to_clipboard {
                        launch_method = Some("clipboard".to_string());
                        launch_message = Some(format!(
                            "{label} app link unavailable. Full setup instructions copied to clipboard."
                        ));
                    }
                }
            }
            if launch_message.is_none() {
                launch_method = if copied_to_clipboard {
                    Some("clipboard".to_string())
                } else {
                    None
                };
                launch_message = Some(if copied_to_clipboard {
                    "Setup instructions copied to clipboard.".to_string()
                } else {
                    "Setup instructions ready.".to_string()
                });
            }
            Ok(json!({
                "sessionId": start.session_id,
                "nonce": start.nonce,
                "preset": start.preset,
                "callbackUrl": start.callback_url,
                "deepLinkUrl": start.deep_link_url,
                "instructions": full,
                "expiresAt": start.expires_at,
                "launchedApp": launched_app,
                "launchMethod": launch_method,
                "copiedToClipboard": copied_to_clipboard,
                "launchMessage": launch_message,
            }))
        }
        "commands.pairing.pending" => {
            let (pending, error) = state.command_pairing.pending_pairing_state();
            Ok(json!({
                "pending": pending,
                "error": error,
            }))
        }
        "commands.pairing.cancel" => {
            let sid = opt_str(params, "sessionId");
            state.command_pairing.cancel_pairing(sid.as_deref());
            Ok(json!({ "ok": true }))
        }
        _ => Err(BridgeError::new("Unhandled AI/writing bridge method")),
    }
}

fn dictionary_list_json(state: &AppState) -> Result<Value, BridgeError> {
    let entries: Vec<DictionaryEntryDTO> = state
        .store
        .list_dictionary_words(false)?
        .iter()
        .map(DictionaryEntryDTO::from)
        .collect();
    Ok(serde_json::to_value(entries)?)
}

async fn ai_status_json(state: &AppState) -> Result<Value, BridgeError> {
    let cfg = state.ai_config();
    let caps = AIEngineService::probe_capabilities(&cfg).await;
    let res_dict = AIEngineService::resolve(&cfg, &caps, AITaskKind::DictationCleanup);
    let res_meet = AIEngineService::resolve(&cfg, &caps, AITaskKind::MeetingEnhancement);
    let byok_hint = state.settings.secret_key_hint(SECRET_BYOK_API_KEY);
    let local_hint = state.settings.secret_key_hint(SECRET_LOCAL_AI_API_KEY);
    let has_local_key = local_hint.is_some();

    let detected_clis: Vec<Value> = caps
        .detected_clis
        .iter()
        .map(|c| {
            json!({
                "id": c.id,
                "name": c.name,
                "path": c.path,
            })
        })
        .collect();

    Ok(json!({
        "mode": cfg.mode.wire(),
        "dictationCleanupEnabled": cfg.dictation_cleanup_enabled,
        "useCLIInAuto": cfg.use_cli_in_auto,
        "resolvedDictation": {
            "engineId": res_dict.engine_id,
            "label": res_dict.label,
            "detail": res_dict.detail,
            "isAvailable": res_dict.is_available,
        },
        "resolvedMeetings": {
            "engineId": res_meet.engine_id,
            "label": res_meet.label,
            "detail": res_meet.detail,
            "isAvailable": res_meet.is_available,
        },
        "appleIntelligence": {
            "available": false,
            "reason": "Apple Intelligence is only available on macOS.",
        },
        "byok": {
            "provider": cfg.byok_provider.wire(),
            "model": cfg.byok_model,
            "defaultModel": cfg.byok_provider.default_model(),
            "baseUrl": cfg.byok_base_url,
            "hasKey": !cfg.byok_api_key.trim().is_empty(),
            "keyHint": byok_hint,
        },
        "localAI": {
            "preset": match cfg.local_preset {
                crate::ai::LocalAIProviderPreset::LmStudio => "lm_studio",
                crate::ai::LocalAIProviderPreset::Custom => "custom",
                crate::ai::LocalAIProviderPreset::Ollama => "ollama",
            },
            "endpointUrl": cfg.local_endpoint_url,
            "model": cfg.local_model_name,
            "hasKey": has_local_key,
            "keyHint": local_hint,
            "reachable": caps.local_reachable,
            "detectedModels": caps.detected_local_models,
        },
        "cli": {
            "preferred": cfg.preferred_cli,
            "detected": detected_clis,
        }
    }))
}

fn personalization_status_json(state: &AppState) -> Result<Value, BridgeError> {
    let s = state.settings.snapshot();
    let entities = state.store.list_personalization_entities()?;
    let format_prefs = state.store.list_format_prefs()?;
    let styles = state.store.list_personalization_styles()?;
    let corrections = state.store.list_correction_events(None)?;

    let eligible_terms = entities
        .iter()
        .filter(|e| !e.is_suppressed && e.eligibility == "eligible")
        .count();
    let eligible_habits = format_prefs
        .iter()
        .filter(|p| !p.is_suppressed && p.eligibility == "eligible")
        .count();

    Ok(json!({
        "disclosureLocalMemory": "Learned terms and formatting habits stay local to this PC in SQLite.",
        "disclosureCloudExamples": "Optional anonymized few-shot hints are sent only when Cloud Examples are enabled and HIPAA Mode is off.",
        "disclosureDeviceConsent": "Protected locally on this device.",
        "disclosureHipaaDisabled": "HIPAA Mode disables cloud personalization examples.",
        "debugDiagnosticsAvailable": true,
        "hipaaMode": s.hipaa_mode,
        "cloudExamplesEnabled": s.cloud_personalization_examples_enabled,
        "effectiveCloudExamplesEnabled": s.effective_cloud_personalization_examples_enabled(),
        "eligibleTermsCount": eligible_terms,
        "eligibleHabitsCount": eligible_habits,
        "eligibleFormattingCount": eligible_habits,
        "correctionEventsCount": corrections.len(),
        "outcomeStatusText": format!("{} correction event(s) captured.", corrections.len()),
        "outcomesCoverageText": format!("{} learned terms active.", eligible_terms),
        "outcomesNoEditText": "No recent manual edits needed.",
        "entities": entities,
        "formatPreferences": format_prefs,
        "styles": styles,
    }))
}

fn read_command_webhook_headers(
    state: &AppState,
    id: &str,
) -> Result<HashMap<String, String>, BridgeError> {
    let raw = state
        .settings
        .get_secret(&command_webhook_headers_secret_name(id))
        .map_err(|e| BridgeError::new(e.to_string()))?;
    match raw {
        Some(json_str) => serde_json::from_str::<HashMap<String, String>>(&json_str)
            .map_err(|_| BridgeError::new("Could not decode saved webhook headers.")),
        None => Ok(HashMap::new()),
    }
}

fn command_webhooks_list_json(state: &AppState) -> Result<Value, BridgeError> {
    let s = state.settings.snapshot();
    let list: Vec<CommandWebhookDTO> = s
        .ai_command_webhooks
        .iter()
        .filter(|w| is_valid_webhook_id(&w.id))
        .map(|w| {
            let sec = state
                .settings
                .get_secret(&command_webhook_secret_name(&w.id))
                .ok()
                .flatten();
            let stored_header_names = read_command_webhook_headers(state, &w.id)
                .ok()
                .map(|m| m.keys().cloned().collect::<Vec<_>>());
            w.to_dto(sec.as_deref(), stored_header_names)
        })
        .collect();
    Ok(serde_json::to_value(list)?)
}
