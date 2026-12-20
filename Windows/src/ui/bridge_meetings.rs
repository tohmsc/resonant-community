use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use chrono::Utc;
use serde_json::{json, Map, Value};
use uuid::Uuid;

use crate::app_state::{play_wav_file_background, AppState, HostEvent, Surface};
use crate::db::{ActionItem, DataStore, MeetingRecord, WebhookDeliveryDTO};
use crate::meetings::synthesizer::SynthesizedNotes;
use crate::meetings::{
    detect_running_meeting, parse_transcript_markdown, CalendarState, CompanionMode, MeetingPhase,
    MeetingSummaryStyle, SectionKind, SectionSpec,
};
use crate::organization::{add_to_folder, create_folder, ensure_built_in_folders};
use crate::settings::SECRET_MEETING_WEBHOOK;
use crate::ui::bridge::{opt_bool, opt_str, req_str, BridgeError};
use crate::win32::shell::{
    open_url, open_windows_calendar_settings, pick_open_files, reveal_in_explorer, FileDialogFilter,
};

pub(crate) fn commit_regenerated_meeting_notes(
    store: &DataStore,
    id: &str,
    template_id: String,
    synth: SynthesizedNotes,
) -> Result<MeetingRecord, BridgeError> {
    let outcome = store
        .update_meeting_atomic(id, None, None, |latest| {
            let (merged_items, synced_notes) =
                crate::app_state::merge_action_items_preserving_completion(
                    &latest.action_items,
                    synth.action_items,
                    &synth.enhanced_notes,
                );
            latest.template_id = Some(template_id);
            latest.summary = crate::meetings::summary_gist::merged_regenerated_summary(
                latest.summary.as_deref(),
                latest.enhanced_notes.as_deref(),
                &synth.summary,
                Some(&latest.title),
            );
            latest.enhanced_notes = Some(synced_notes);
            latest.enhanced_notes_engine = synth.engine_name;
            latest.action_items = merged_items
                .into_iter()
                .map(|a| ActionItem {
                    id: Some(a.id),
                    text: a.text,
                    owner: a.owner,
                    due: a.due,
                    done: a.done,
                    seconds: a.seconds,
                })
                .collect();
            Ok(())
        })?
        .ok_or_else(|| BridgeError::new("Meeting not found"))?;
    match outcome {
        crate::db::MeetingUpdateOutcome::Updated(updated)
        | crate::db::MeetingUpdateOutcome::Conflict(updated) => Ok(updated),
    }
}

#[allow(clippy::too_many_arguments)]
fn should_close_companion_on_dismiss(
    current_mode: CompanionMode,
    current_rev: u64,
    initial_rev: Option<u64>,
    close_companion: bool,
    requested_event_id: Option<&str>,
    preserve_active_error: bool,
    displayed_matches_req: bool,
    displayed_is_none: bool,
    surface: Surface,
) -> bool {
    if !initial_rev.is_some_and(|r| current_rev == r) {
        return false;
    }
    let should_close_detect = current_mode == CompanionMode::Detect
        && (requested_event_id.is_none()
            || (!preserve_active_error
                && (displayed_matches_req
                    || (surface == Surface::Companion && displayed_is_none))));
    close_companion || should_close_detect
}

pub async fn handle(
    state: Arc<AppState>,
    surface: Surface,
    method: &str,
    params: &Map<String, Value>,
) -> Result<Value, BridgeError> {
    match method {
        "companion.mode" => {
            let mode = req_str(params, "mode")?;
            if mode == "open-main" {
                let (is_active, meeting_id) = state
                    .meeting
                    .lock()
                    .map(|m| {
                        (
                            m.is_capturing_or_starting(),
                            m.session_id.clone().or_else(|| m.saved_meeting_id.clone()),
                        )
                    })
                    .unwrap_or((false, None));
                let collapsed = if is_active { "dock" } else { "closed" };
                let rev = state
                    .companion
                    .lock()
                    .ok()
                    .map(|mut c| {
                        c.set_mode(collapsed);
                        c.revision
                    })
                    .unwrap_or(0);
                state.clear_displayed_prompt_identity();
                state.emit_companion_mode(collapsed, rev);
                if collapsed != "closed" {
                    state.push_to(
                        Surface::Companion,
                        "companion.mode",
                        json!({ "mode": collapsed }),
                    );
                }
                let route = match meeting_id {
                    Some(id) => json!({ "screen": "meetings", "itemId": id }),
                    None => json!({ "screen": "meetings" }),
                };
                state.emit_host(HostEvent::ShowMain { route: Some(route) });
                return Ok(json!({ "ok": true }));
            }
            let _ = state.apply_bridge_companion_mode(&mode);
            Ok(json!({ "ok": true }))
        }
        "meetings.today" => {
            let mut today = state.meetings_today_dto();
            if today.get("live").is_some_and(|v| v.is_object()) {
                let (eid, elabel) = state.live_ai_engine_summary().await;
                if let Some(obj) = today.get_mut("live").and_then(Value::as_object_mut) {
                    obj.insert("aiEngineId".to_string(), json!(eid));
                    obj.insert("aiEngineLabel".to_string(), json!(elabel));
                }
            }
            Ok(today)
        }
        "meetings.record" => {
            let event_id = opt_str(params, "eventId");
            let force_new = opt_bool(params, "forceNew").unwrap_or(false);
            let st = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || {
                st.start_meeting(event_id.as_deref(), false, force_new)
            })
            .await
            .map_err(|e| BridgeError::new(e.to_string()))?
            .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.joinAndRecord" => {
            let event_id = opt_str(params, "eventId");
            let force_new = opt_bool(params, "forceNew").unwrap_or(false);
            if let Some(ref eid) = event_id {
                if let Some(url) = state
                    .calendar
                    .todays_events()
                    .into_iter()
                    .find(|e| e.id == *eid)
                    .and_then(|e| e.url)
                {
                    let _ = open_url(&url);
                }
            } else if let Some(det) =
                detect_running_meeting().and_then(|d| AppState::resolved_detected_url(&d))
            {
                let _ = open_url(&det);
            }
            let st = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || {
                st.start_meeting(event_id.as_deref(), false, force_new)
            })
            .await
            .map_err(|e| BridgeError::new(e.to_string()))?
            .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.continue" => {
            let meeting_id = req_str(params, "meetingId")?;
            let st = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || st.continue_meeting(&meeting_id, false))
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.stop" => {
            let st = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || st.stop_meeting())
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.dismiss" => {
            let requested_event_id = opt_str(params, "eventId")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let mut close_companion = false;
            let mut was_saved = false;
            let mut preserve_active_error = false;
            let mut failed_ctx = None;
            let initial_companion_rev = state.companion.lock().ok().map(|c| c.revision);
            let initial_displayed_identity = state
                .displayed_prompt_identity
                .lock()
                .ok()
                .and_then(|g| g.clone());
            let initial_displayed_sig = initial_displayed_identity
                .as_ref()
                .map(|p| p.signature.clone());
            let (displayed_is_none, displayed_matches_req) = match requested_event_id.as_deref() {
                Some(req) => {
                    let norm = format!("cal::{}", req.trim().to_ascii_lowercase());
                    (
                        initial_displayed_identity.is_none(),
                        initial_displayed_identity
                            .as_ref()
                            .is_some_and(|id| id.calendar_key.as_deref() == Some(norm.as_str())),
                    )
                }
                None => (false, false),
            };
            if let Ok(mut m) = state.meeting.lock() {
                if let Some(req_ev_id) = requested_event_id.as_deref() {
                    let matches_active_meeting = m
                        .event_id
                        .as_deref()
                        .is_some_and(|e| e.trim().eq_ignore_ascii_case(req_ev_id));
                    if m.phase == Some(crate::meetings::MeetingPhase::Error) {
                        if m.pending_retry.is_some() || !matches_active_meeting {
                            // Never discard retryable in-memory audio or an unrelated error on
                            // explicit calendar-card dismissal (even for the same event ID).
                            preserve_active_error = true;
                        } else {
                            failed_ctx = Some((
                                m.app_name.clone(),
                                m.title.clone(),
                                m.detect_url.clone(),
                                m.event_id.clone(),
                                m.captured_prompt_identity.clone(),
                            ));
                            m.clear_error();
                            close_companion = true;
                        }
                    } else if matches_active_meeting
                        && m.phase == Some(crate::meetings::MeetingPhase::Saved)
                    {
                        m.reset_to_idle();
                        close_companion = true;
                        was_saved = true;
                    }
                } else if m.phase == Some(crate::meetings::MeetingPhase::Error) {
                    failed_ctx = Some((
                        m.app_name.clone(),
                        m.title.clone(),
                        m.detect_url.clone(),
                        m.event_id.clone(),
                        m.captured_prompt_identity.clone(),
                    ));
                    m.clear_error();
                    close_companion = true;
                } else if m.phase == Some(crate::meetings::MeetingPhase::Saved) {
                    m.reset_to_idle();
                    close_companion = true;
                    was_saved = true;
                }
                if !was_saved {
                    state.cancel_matching_auto_start_and_record_dismissal_locked(
                        &mut m,
                        requested_event_id.as_deref(),
                        initial_displayed_identity.as_ref(),
                        Utc::now(),
                    );
                }
            }
            if !was_saved {
                let (app, title, url, err_ev, captured_id) = failed_ctx
                    .as_ref()
                    .map(|(a, t, u, e, c)| {
                        (a.as_deref(), t.as_deref(), u.as_deref(), e.as_deref(), c.as_ref())
                    })
                    .unwrap_or((None, None, None, None, None));
                let ev_hint_id = requested_event_id.as_deref().or(err_ev);
                let allow_live_fallback = failed_ctx.is_none() && requested_event_id.is_none();
                state.record_meeting_prompt_dismissal(
                    app,
                    title,
                    url,
                    ev_hint_id,
                    captured_id,
                    Some(initial_displayed_identity.as_ref()),
                    allow_live_fallback,
                    true,
                    Utc::now(),
                );
            }
            let close_rev = state
                .companion
                .lock()
                .ok()
                .and_then(|mut c| {
                    if should_close_companion_on_dismiss(
                        c.mode,
                        c.revision,
                        initial_companion_rev,
                        close_companion,
                        requested_event_id.as_deref(),
                        preserve_active_error,
                        displayed_matches_req,
                        displayed_is_none,
                        surface,
                    ) {
                        c.set_mode("closed");
                        Some(c.revision)
                    } else {
                        None
                    }
                });
            if let Some(rev) = close_rev {
                state.clear_displayed_prompt_identity_if_signature_matches(
                    initial_displayed_sig.as_deref(),
                );
                state.emit_companion_mode("closed", rev);
            }
            state.push("meeting.changed", Value::Null);
            Ok(state.meetings_today_dto())
        }
        "meetings.setEventHidden" => {
            let event_id = req_str(params, "eventId")?.trim().to_string();
            if event_id.is_empty() {
                return Err(BridgeError::new(
                    "meetings.setEventHidden needs an eventId",
                ));
            }
            let hidden = opt_bool(params, "hidden")
                .ok_or_else(|| BridgeError::new("meetings.setEventHidden needs hidden"))?;
            if hidden {
                if let Some(active_id) = active_live_calendar_event_id(&state) {
                    if is_matching_calendar_event(&event_id, &active_id) {
                        return Err(BridgeError::new(
                            "Cannot remove an actively recording or saving calendar meeting from Today",
                        ));
                    }
                }
            }
            state.settings.update(|s| {
                if hidden {
                    if !s
                        .meeting_timeline_hidden_event_ids
                        .iter()
                        .any(|id| id == &event_id)
                    {
                        s.meeting_timeline_hidden_event_ids.push(event_id.clone());
                    }
                } else {
                    s.meeting_timeline_hidden_event_ids
                        .retain(|id| id != &event_id);
                }
                s.meeting_timeline_hidden_event_ids.sort();
                s.meeting_timeline_hidden_event_ids.dedup();
            })?;
            state.push("meeting.changed", Value::Null);
            Ok(state.meetings_today_dto())
        }
        "meetings.join" => {
            let event_id = req_str(params, "eventId")?;
            let url = state
                .calendar
                .todays_events()
                .into_iter()
                .find(|e| e.id == event_id)
                .and_then(|e| e.url);
            let opened = match url {
                Some(u) => open_url(&u).is_ok(),
                None => false,
            };
            Ok(json!({ "ok": opened }))
        }
        "meetings.startRoom" => {
            let event_id = opt_str(params, "eventId");
            let st = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || {
                st.start_meeting(event_id.as_deref(), true, false)
            })
            .await
            .map_err(|e| BridgeError::new(e.to_string()))?
            .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.pause" => {
            state.toggle_meeting_pause();
            Ok(state.meetings_today_dto())
        }
        "meetings.keepRecording" => {
            let mut cleared_auto_stop_meta: Option<(String, String, i64)> = None;
            let has_retry = state
                .meeting
                .lock()
                .map(|mut m| {
                    if let Some(deadline) = m.auto_stop_at.take() {
                        let remaining = (deadline - Utc::now()).num_seconds().max(0);
                        let reason = m
                            .auto_stop_reason
                            .take()
                            .unwrap_or_else(|| "unknown".to_string());
                        let app_name = m
                            .app_name
                            .clone()
                            .unwrap_or_else(|| "unknown".to_string());
                        cleared_auto_stop_meta = Some((app_name, reason, remaining));
                        m.suppress_auto_stop = true;
                    } else {
                        m.auto_stop_reason = None;
                    }
                    m.phase == Some(crate::meetings::MeetingPhase::Error)
                        && m.pending_retry.is_some()
                })
                .unwrap_or(false);
            if let Some((app_name, reason, remaining)) = cleared_auto_stop_meta {
                let s = state.settings.snapshot();
                state.analytics.capture(
                    "meeting_auto_stop_kept",
                    crate::analytics::build_props([
                        ("app_name", json!(app_name)),
                        ("reason", json!(reason)),
                        ("smart_auto_stop_enabled", json!(s.labs_smart_auto_stop_enabled)),
                        ("seconds_remaining", json!(remaining)),
                    ]),
                );
            }
            if has_retry {
                let st = Arc::clone(&state);
                let res = tokio::task::spawn_blocking(move || st.stop_meeting())
                    .await
                    .map_err(|e| BridgeError::new(e.to_string()))?
                    .map_err(|e| BridgeError::new(e.to_string()))?;
                return Ok(res);
            }
            state.push("meeting.changed", Value::Null);
            Ok(state.meetings_today_dto())
        }
        "meetings.bookmark" => {
            let ok = if let Ok(mut m) = state.meeting.lock() {
                if m.is_recording() {
                    m.add_bookmark(opt_str(params, "label"));
                    true
                } else {
                    false
                }
            } else {
                false
            };
            if ok {
                state.autosave_active_meeting();
                state.push("meeting.changed", Value::Null);
            }
            Ok(json!({ "ok": ok }))
        }
        "meetings.selectMic" => {
            let uid = opt_str(params, "uid");
            state.settings.update(|s| {
                s.input_device_uid = uid.clone();
                s.follow_system_microphone = uid.is_none();
            })?;
            if let Ok(mut m) = state.meeting.lock() {
                m.mic_uid = uid;
            }
            state.push("meeting.changed", Value::Null);
            Ok(state.meetings_today_dto())
        }
        "meetings.audioSettings" => {
            state.emit_host(HostEvent::OpenSettingsAudio);
            Ok(json!({ "ok": true }))
        }
        "calendar.state" => Ok(serde_json::to_value(calendar_state_dto(&state))?),
        "calendar.connect" => {
            state.settings.update(|s| {
                s.meeting_use_calendar_hints = true;
            })?;
            Ok(serde_json::to_value(calendar_state_dto(&state))?)
        }
        "calendar.openAccounts" => {
            let _ = open_windows_calendar_settings();
            Ok(json!({ "ok": true }))
        }
        "meetings.detail" => {
            let id = req_str(params, "id")?;
            let rec = state
                .store
                .get_meeting(&id)?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            let mut detail = rec.to_detail();
            let autofile_meta = state.store.list_meeting_autofile_meta().unwrap_or_default();
            detail.filed_reason = autofile_meta
                .get(&id)
                .and_then(|meta| meta.filed_reason.clone());
            detail.is_enhancing_notes = state
                .enhancing_meeting_ids
                .lock()
                .map(|s| s.contains(&id))
                .unwrap_or(false);
            detail.can_continue = !state.should_defer_meeting_archive(&rec);
            state.enrich_meeting_detail(&mut detail);
            Ok(serde_json::to_value(detail)?)
        }
        "meetings.openInCalendar" => {
            let id = req_str(params, "id")?;
            let _target = opt_str(params, "target");
            let rec = state
                .store
                .get_meeting(&id)?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            if let Some(ref url) = rec.conferencing_url {
                let _ = open_url(url);
                return Ok(json!({ "ok": true }));
            }
            Ok(json!({ "ok": false }))
        }
        "meetings.revealFile" => {
            let id = req_str(params, "id")?;
            let md = state.paths.meeting_archive_file(&id).map_err(|e| BridgeError::new(e.to_string()))?;
            if md.exists() {
                let _ = reveal_in_explorer(&md);
                return Ok(json!({ "ok": true }));
            }
            Ok(json!({ "ok": false }))
        }
        "meetings.openAudio" => {
            let id = req_str(params, "id")?;
            let rec = state
                .store
                .get_meeting(&id)?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            if let Some(ref path_str) = rec.audio_path {
                let p = PathBuf::from(path_str);
                if p.exists() {
                    play_wav_file_background(&p);
                    return Ok(json!({ "ok": true }));
                }
            }
            Ok(json!({ "ok": false }))
        }
        "meetings.recipes" => {
            let list = state
                .ask_template_store
                .read()
                .map(|s| s.all_templates())
                .unwrap_or_default();
            Ok(serde_json::to_value(list)?)
        }
        "meetings.saveRecipe" => {
            let id = opt_str(params, "id");
            let title = req_str(params, "title")?;
            let prompt = req_str(params, "prompt")?;
            let mut store = state
                .ask_template_store
                .write()
                .map_err(|_| BridgeError::new("Ask template store unavailable"))?;
            store
                .save_custom_template(id, title, prompt)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let all = store.all_templates();
            drop(store);
            state.push("meeting.changed", Value::Null);
            Ok(serde_json::to_value(all)?)
        }
        "meetings.deleteRecipe" => {
            let id = req_str(params, "id")?;
            let mut store = state
                .ask_template_store
                .write()
                .map_err(|_| BridgeError::new("Ask template store unavailable"))?;
            store
                .delete_custom_template(&id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let all = store.all_templates();
            drop(store);
            state.push("meeting.changed", Value::Null);
            Ok(serde_json::to_value(all)?)
        }
        "meetings.ask" => {
            let question = opt_str(params, "question");
            let recipe = opt_str(params, "recipe");
            let meeting_id = opt_str(params, "meetingId");
            let ans = state
                .ask_meeting(question.as_deref(), recipe.as_deref(), meeting_id.as_deref())
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(serde_json::to_value(ans)?)
        }
        "meetings.notes" => {
            let text = req_str(params, "text")?;
            let session = opt_str(params, "session");
            let ok = state
                .meeting
                .lock()
                .map(|mut m| m.update_notes(session.as_deref(), text))
                .unwrap_or(false);
            if ok {
                state.autosave_active_meeting();
                state.push("meeting.changed", Value::Null);
            }
            Ok(json!({ "ok": ok }))
        }
        "meetings.fileSaved" => {
            if let Some(meeting_id) = opt_str(params, "meetingId") {
                let dismiss = opt_bool(params, "dismiss").unwrap_or(false);
                if dismiss {
                    if let Ok(mut m) = state.meeting.lock() {
                        if m.saved_meeting_id.as_deref() == Some(&meeting_id) {
                            m.saved_filing_dismissed = true;
                        }
                    }
                    state.push("meeting.changed", Value::Null);
                } else if let Some(new_name) = opt_str(params, "newFolderName")
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                {
                    if let Ok(folder) = create_folder(&state.store, &new_name, Some(&meeting_id)) {
                        if let Ok(mut m) = state.meeting.lock() {
                            if m.saved_meeting_id.as_deref() == Some(&meeting_id) {
                                m.saved_folder_id = Some(folder.id);
                                m.saved_folder_name = Some(folder.name);
                                m.saved_filed_reason = None;
                            }
                        }
                    }
                    state.push("feed.changed", Value::Null);
                    state.push("meeting.changed", Value::Null);
                } else if let Some(folder_id) = opt_str(params, "folderId").filter(|s| !s.is_empty()) {
                    let _ = add_to_folder(&state.store, &meeting_id, &folder_id);
                    let fname = ensure_built_in_folders(&state.store)
                        .ok()
                        .and_then(|fs| fs.into_iter().find(|f| f.id == folder_id).map(|f| f.name));
                    if let Ok(mut m) = state.meeting.lock() {
                        if m.saved_meeting_id.as_deref() == Some(&meeting_id) {
                            m.saved_folder_id = Some(folder_id);
                            m.saved_folder_name = fname;
                            m.saved_filed_reason = None;
                        }
                    }
                    state.push("feed.changed", Value::Null);
                    state.push("meeting.changed", Value::Null);
                }
            }
            Ok(serde_json::to_value(state.meetings_today_dto())?)
        }
        "meetings.update" => {
            let id = req_str(params, "id")?;
            let fid_param = match params.get("folderId") {
                Some(v) => {
                    let fid = v.as_str().filter(|s| !s.is_empty()).map(String::from);
                    if let Some(ref f) = fid {
                        let folders = ensure_built_in_folders(&state.store)
                            .map_err(|e| BridgeError::new(e.to_string()))?;
                        if !folders.iter().any(|x| x.id == *f) {
                            return Err(BridgeError::new("Folder not found"));
                        }
                    }
                    Some(fid)
                }
                None => None,
            };
            let expected_user = params
                .get("expectedUserNotes")
                .map(|v| v.as_str().unwrap_or(""));
            let expected_post = params
                .get("expectedPostMeetingNotes")
                .map(|v| v.as_str().unwrap_or(""));
            let mut previous_folder = None;
            let outcome = state
                .store
                .update_meeting_atomic(&id, expected_user, expected_post, |rec| {
                    previous_folder = rec.folder_id.clone();
                    if let Some(v) = params.get("customTitle") {
                        if let Some(s) = v.as_str() {
                            let t = s.trim();
                            if !t.is_empty() {
                                rec.title = t.to_string();
                            }
                        }
                    }
                    if let Some(v) = params.get("userNotes") {
                        rec.user_notes = v.as_str().map(String::from);
                    }
                    if let Some(v) = params.get("postMeetingNotes") {
                        rec.post_meeting_notes = v.as_str().map(String::from);
                    }
                    if let Some(pinned) = opt_bool(params, "pinned") {
                        rec.pinned = pinned;
                    }
                    if let Some(ref fid) = fid_param {
                        rec.folder_id = fid.clone();
                    }
                    Ok(())
                })?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            let rec = match outcome {
                crate::db::MeetingUpdateOutcome::Conflict(latest_rec) => {
                    let mut latest = latest_rec.to_detail();
                    state.enrich_meeting_detail(&mut latest);
                    return Ok(serde_json::json!({
                        "notesConflict": true,
                        "latest": latest,
                    }));
                }
                crate::db::MeetingUpdateOutcome::Updated(rec) => rec,
            };
            if let Ok(mut m) = state.meeting.lock() {
                if m.session_id.as_deref() == Some(id.as_str()) {
                    if params.contains_key("customTitle") {
                        m.title = Some(rec.title.clone());
                        if let Some(ref mut retry) = m.pending_retry {
                            if retry.session_id == id {
                                retry.title = rec.title.clone();
                            }
                        }
                    }
                    if params.contains_key("userNotes") {
                        let notes = rec.user_notes.clone().unwrap_or_default();
                        m.notes = notes.clone();
                        if let Some(ref mut retry) = m.pending_retry {
                            if retry.session_id == id {
                                retry.user_notes = notes;
                            }
                        }
                    }
                }
            }
            if rec.folder_id != previous_folder {
                // Chosen by hand, so no rule and no undo may move it again.
                state
                    .store
                    .set_manual_meeting_folder(&id, rec.folder_id.as_deref())?;
            }
            state.sync_meeting_archive_if_ready(&id);
            state.push("feed.changed", Value::Null);
            let mut detail = rec.to_detail();
            state.enrich_meeting_detail(&mut detail);
            Ok(serde_json::to_value(detail)?)
        }
        "meetings.toggleActionItem" => {
            let id = req_str(params, "id")?;
            let item_id = opt_str(params, "actionItemId");
            let text = req_str(params, "text")?;
            let owner_param = opt_str(params, "owner");
            let due_param = opt_str(params, "due");
            let seconds_param = params.get("seconds").and_then(Value::as_f64);
            let done_override = opt_bool(params, "done");

            let outcome = state
                .store
                .update_meeting_atomic(&id, None, None, |rec| {
                    let mut toggled_text = text.clone();
                    let mut toggled_owner = owner_param.clone();
                    let mut toggled_done = done_override.unwrap_or(true);
                    let target_idx = crate::meetings::action_items::find_matching_action_item_index(
                        &rec.action_items,
                        item_id.as_deref(),
                        &text,
                        owner_param.as_deref(),
                    );
                    if let Some(idx) = target_idx {
                        let ai = &mut rec.action_items[idx];
                        ai.done = done_override.unwrap_or(!ai.done);
                        toggled_text = ai.text.clone();
                        toggled_owner = ai.owner.clone();
                        toggled_done = ai.done;
                    } else {
                        rec.action_items.push(ActionItem {
                            id: item_id.or_else(|| Some(Uuid::new_v4().to_string())),
                            text,
                            owner: toggled_owner.clone(),
                            due: due_param,
                            done: toggled_done,
                            seconds: seconds_param,
                        });
                    }
                    if let Some(ref md) = rec.enhanced_notes {
                        if let Some(updated_md) = crate::app_state::set_markdown_checklist_state(
                            md,
                            &toggled_text,
                            toggled_owner.as_deref(),
                            toggled_done,
                        ) {
                            rec.enhanced_notes = Some(updated_md);
                        }
                    }
                    Ok(())
                })?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            let rec = match outcome {
                crate::db::MeetingUpdateOutcome::Updated(rec)
                | crate::db::MeetingUpdateOutcome::Conflict(rec) => rec,
            };
            state.sync_meeting_archive_if_ready(&id);
            let mut detail = rec.to_detail();
            state.enrich_meeting_detail(&mut detail);
            Ok(serde_json::to_value(detail)?)
        }
        "meetings.renameSpeaker" => {
            let id = req_str(params, "id")?;
            let key = req_str(params, "speakerKey")?;
            let label = req_str(params, "label")?;
            let trimmed = label.trim().to_string();
            let key_for_db = key.clone();
            let trimmed_for_db = trimmed.clone();
            let is_cleared = trimmed.is_empty();
            let outcome = state
                .store
                .update_meeting_atomic(&id, None, None, |rec| {
                    if is_cleared {
                        rec.speaker_aliases.remove(&key_for_db);
                    } else {
                        rec.speaker_aliases.insert(key_for_db.clone(), trimmed_for_db);
                    }
                    state.record_speaker_alias_edit(&rec.id, &key_for_db, is_cleared);
                    Ok(())
                })?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            let rec = match outcome {
                crate::db::MeetingUpdateOutcome::Updated(rec)
                | crate::db::MeetingUpdateOutcome::Conflict(rec) => rec,
            };
            if let Ok(mut m) = state.meeting.lock() {
                if m.session_id.as_deref() == Some(id.as_str()) {
                    if let Some(ref mut seed) = m.continuation_seed {
                        if trimmed.is_empty() {
                            seed.prior_speaker_aliases.remove(&key);
                        } else {
                            seed.prior_speaker_aliases.insert(key.clone(), trimmed.clone());
                        }
                    }
                    if let Some(ref mut retry) = m.pending_retry {
                        if retry.session_id == id {
                            if let Some(ref mut seed) = retry.continuation_seed {
                                if trimmed.is_empty() {
                                    seed.prior_speaker_aliases.remove(&key);
                                } else {
                                    seed.prior_speaker_aliases.insert(key.clone(), trimmed.clone());
                                }
                            }
                        }
                    }
                }
            }
            state.sync_meeting_archive_if_ready(&id);
            let mut detail = rec.to_detail();
            state.enrich_meeting_detail(&mut detail);
            Ok(serde_json::to_value(detail)?)
        }
        "meetings.regenerateNotes" => {
            let id = req_str(params, "id")?;
            let template_id = opt_str(params, "templateId");
            let rec = state
                .store
                .get_meeting(&id)?
                .ok_or_else(|| BridgeError::new("Meeting not found"))?;
            if rec.active_jsonl_path.is_some() {
                return Err(BridgeError::new(
                    "Wait until this meeting finishes recording or processing before regenerating notes.",
                ));
            }
            {
                let m = state
                    .meeting
                    .lock()
                    .map_err(|_| BridgeError::new("Internal state lock poisoned"))?;
                let session_busy = (m.is_active_or_starting()
                    || (m.phase == Some(crate::meetings::recorder::MeetingPhase::Error)
                        && m.pending_retry.is_some()))
                    && m.session_id.as_deref() == Some(id.as_str());
                if session_busy {
                    return Err(BridgeError::new(
                        "Wait until this meeting finishes recording or processing before regenerating notes.",
                    ));
                }
                let mut set = state
                    .enhancing_meeting_ids
                    .lock()
                    .map_err(|_| BridgeError::new("Internal state lock poisoned"))?;
                if !set.insert(id.clone()) {
                    return Err(BridgeError::new(
                        "Notes are already being generated for this meeting.",
                    ));
                }
            }
            struct EnhancingGuard {
                state: Arc<AppState>,
                id: String,
            }
            impl Drop for EnhancingGuard {
                fn drop(&mut self) {
                    if let Ok(mut set) = self.state.enhancing_meeting_ids.lock() {
                        set.remove(&self.id);
                    }
                    self.state.push("meeting.changed", Value::Null);
                }
            }
            state.push("meeting.changed", Value::Null);
            let _enhancing_guard = EnhancingGuard {
                state: Arc::clone(&state),
                id: id.clone(),
            };
            let s = state.settings.snapshot();
            let tpl = state
                .template_store
                .read()
                .map(|ts| {
                    ts.template_for(
                        template_id
                            .as_deref()
                            .or(rec.template_id.as_deref())
                            .or(Some(&s.meeting_default_template_id)),
                    )
                })
                .unwrap_or_else(|_| crate::meetings::MeetingTemplate::built_in_templates().remove(0));
            let lines = rec
                .refined_transcript_md
                .as_deref()
                .or(rec.transcript_md.as_deref())
                .map(|md| parse_transcript_markdown(md, &rec.speaker_aliases))
                .unwrap_or_default();
            let synth = state
                .synthesize_meeting_notes_async_with_screens(
                    &rec.title,
                    &lines,
                    rec.user_notes.as_deref().unwrap_or(""),
                    &tpl,
                    MeetingSummaryStyle::from_wire(&s.meeting_summary_style),
                    &rec.screen_scenes,
                )
                .await;
            let rec = commit_regenerated_meeting_notes(&state.store, &id, tpl.id, synth)?;
            drop(_enhancing_guard);
            state.sync_meeting_archive_if_ready(&id);
            let latest = state.store.get_meeting(&id)?.unwrap_or(rec);
            state.memory.index_meeting(&latest);
            let mut detail = latest.to_detail();
            state.enrich_meeting_detail(&mut detail);
            Ok(serde_json::to_value(detail)?)
        }
        "meetings.importAudio" => {
            let files = pick_open_files(
                0,
                "Import Meeting Audio",
                &[FileDialogFilter {
                    name: "WAV Audio (*.wav)".to_string(),
                    spec: "*.wav".to_string(),
                }],
                false,
            )
            .unwrap_or_default();
            let Some(path) = files.into_iter().next() else {
                return Ok(json!({ "ok": false }));
            };
            let st = Arc::clone(&state);
            tokio::task::spawn_blocking(move || st.import_audio_meeting_from_path(&path))
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(json!({ "ok": true }))
        }
        "templates.list" => {
            let all = state
                .template_store
                .read()
                .map(|ts| ts.all_templates())
                .unwrap_or_default();
            Ok(serde_json::to_value(all)?)
        }
        "templates.save" => {
            let id = opt_str(params, "id");
            let name = req_str(params, "name")?;
            let summary = opt_str(params, "summary").unwrap_or_default();
            let raw_sections = params
                .get("sections")
                .and_then(Value::as_array)
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            let sections: Vec<SectionSpec> = raw_sections
                .iter()
                .filter_map(|v| {
                    let obj = v.as_object()?;
                    let title = obj.get("title")?.as_str()?.to_string();
                    let guidance = obj
                        .get("guidance")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let sid = obj
                        .get("id")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("section")
                        .to_string();
                    let kind = match obj.get("kind").and_then(Value::as_str).unwrap_or("custom") {
                        "overview" => SectionKind::Overview,
                        "topics" => SectionKind::Topics,
                        "key_points" => SectionKind::KeyPoints,
                        "decisions" => SectionKind::Decisions,
                        "action_items" => SectionKind::ActionItems,
                        "questions" => SectionKind::Questions,
                        "blockers" => SectionKind::Blockers,
                        _ => SectionKind::Custom,
                    };
                    Some(SectionSpec {
                        id: sid,
                        title,
                        guidance,
                        kind,
                    })
                })
                .collect();
            let mut ts = state
                .template_store
                .write()
                .map_err(|_| BridgeError::new("Template store locked"))?;
            ts.save_custom_template(id, name, summary, sections)?;
            Ok(serde_json::to_value(ts.all_templates())?)
        }
        "templates.delete" => {
            let id = req_str(params, "id")?;
            let mut ts = state
                .template_store
                .write()
                .map_err(|_| BridgeError::new("Template store locked"))?;
            ts.delete_custom_template(&id)?;
            Ok(serde_json::to_value(ts.all_templates())?)
        }
        "webhooks.deliveries" => {
            let list = state.store.list_webhook_deliveries(Some(50))?;
            Ok(serde_json::to_value(list)?)
        }
        "webhooks.retry" => {
            let id = req_str(params, "id")?;
            let s = state.settings.snapshot();
            if s.hipaa_mode || !s.meeting_webhook_enabled || s.meeting_webhook_url.trim().is_empty() {
                return Err(BridgeError::new(
                    "Meeting webhooks are disabled or blocked in HIPAA Mode.",
                ));
            }
            if let Some(prev) = state.store.get_webhook_delivery(&id)? {
                if prev.webhook_url.trim() != s.meeting_webhook_url.trim() {
                    return Err(BridgeError::new(
                        "Webhook destination changed since the original attempt.",
                    ));
                }
                let Some(ref mid) = prev.meeting_id else {
                    return Err(BridgeError::new(
                        "Original meeting reference is unavailable for this delivery.",
                    ));
                };
                let Some(meeting) = state.store.get_meeting(mid)? else {
                    return Err(BridgeError::new(
                        "Original meeting record no longer exists to reconstruct webhook payload.",
                    ));
                };
                let secret = state
                    .settings
                    .get_secret(SECRET_MEETING_WEBHOOK)
                    .ok()
                    .flatten()
                    .unwrap_or_default();
                let mut detail = meeting.to_detail();
                state.enrich_meeting_detail(&mut detail);
                let payload = json!({
                    "event": prev.event,
                    "meeting": detail,
                    "retriedFromDeliveryId": prev.id,
                    "timestamp": Utc::now().to_rfc3339(),
                });
                let res = state
                    .webhooks
                    .deliver(&s.meeting_webhook_url, &secret, &prev.event, &payload)
                    .await;
                let updated = WebhookDeliveryDTO {
                    id: prev.id,
                    meeting_id: prev.meeting_id,
                    event: prev.event,
                    webhook_url: s.meeting_webhook_url,
                    state: res.state,
                    attempts: prev.attempts + 1,
                    last_error: res.last_error,
                    last_status_code: res.last_status_code.map(|c| c as i64),
                    created_at: prev.created_at,
                    last_attempt_at: res.last_attempt_at,
                    next_attempt_at: None,
                };
                state.store.upsert_webhook_delivery(&updated)?;
            }
            let _keep: HashMap<String, String> = HashMap::new();
            let list = state.store.list_webhook_deliveries(Some(50))?;
            Ok(serde_json::to_value(list)?)
        }
        "meetings.captureScreenNow" => {
            let label = opt_str(params, "label");
            let res = std::sync::Arc::clone(&state)
                .capture_meeting_screen_now(label)
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?;
            Ok(res)
        }
        "meetings.screenImage" => {
            use base64::Engine as _;
            let meeting_id = req_str(params, "meetingId")?;
            let scene_id = req_str(params, "sceneId")?;
            let path = state
                .paths
                .meeting_screen_scene_file(&meeting_id, &scene_id)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let data_url = if path.exists() {
                std::fs::read(&path).ok().map(|bytes| {
                    let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
                    format!("data:image/png;base64,{encoded}")
                })
            } else {
                None
            };
            Ok(json!({ "dataUrl": data_url }))
        }
        "meetings.requestScreenPermission" => Ok(json!({ "authorized": true })),
        "meetings.setScreenCapturePaused" => {
            let paused = opt_bool(params, "paused")
                .ok_or_else(|| BridgeError::new("Malformed parameters"))?;
            if let Ok(mut m) = state.meeting.lock() {
                m.screen_capture_paused = paused;
            }
            state.push("meeting.changed", Value::Null);
            Ok(json!({ "ok": true, "paused": paused }))
        }
        _ => Err(BridgeError::new("Unhandled meetings bridge method")),
    }
}

fn calendar_state_dto(state: &AppState) -> CalendarState {
    let s = state.settings.snapshot();
    state
        .calendar
        .load_state_excluding(s.meeting_use_calendar_hints, &s.meeting_timeline_hidden_event_ids)
}

fn active_live_calendar_event_id(state: &AppState) -> Option<String> {
    state.meeting.lock().ok().and_then(|m| {
        if matches!(
            m.phase,
            Some(MeetingPhase::Starting | MeetingPhase::Recording | MeetingPhase::Processing)
        ) {
            m.event_id.clone()
        } else {
            None
        }
    })
}

fn is_matching_calendar_event(event_id: &str, active_id: &str) -> bool {
    event_id == active_id
        || active_id.starts_with(&format!("{event_id}#"))
        || event_id.starts_with(&format!("{active_id}#"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::meetings::synthesizer::ExtractedActionItem;
    use crate::paths::AppPaths;
    use tempfile::TempDir;

    #[tokio::test]
    async fn regenerate_commit_preserves_concurrent_personal_edits_and_action_completion() {
        let tmp = TempDir::new().unwrap();
        let paths = AppPaths::from_root(tmp.path());
        let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

        let rec = MeetingRecord {
            id: "m-regen".to_string(),
            title: "Original Call".to_string(),
            started_at: "2026-12-01T10:00:00Z".to_string(),
            ended_at: Some("2026-12-01T10:30:00Z".to_string()),
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 1800.0,
            word_count: 10,
            app_name: None,
            conferencing_url: None,
            organizer: None,
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: Some("Old notes".to_string()),
            enhanced_notes: Some("Old notes".to_string()),
            user_notes: Some("Initial note".to_string()),
            post_meeting_notes: None,
            action_items: vec![ActionItem {
                id: Some("act-1".to_string()),
                text: "Send recap".to_string(),
                owner: None,
                due: None,
                done: false,
                seconds: None,
            }],
            bookmarks: Vec::new(),
            people: Vec::new(),
            transcript_md: None,
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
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
        state.store.insert_meeting(&rec).unwrap();

        // While synthesis runs concurrently, user updates personal notes and toggles an action item.
        crate::ui::dispatch_bridge_rpc(
            Arc::clone(&state),
            Surface::Main,
            "meetings.update",
            json!({
                "id": "m-regen",
                "customTitle": "Renamed During Regen",
                "userNotes": "Saved personal notes during regen.",
                "postMeetingNotes": "Post-meeting notes during regen.",
                "expectedUserNotes": "Initial note",
                "expectedPostMeetingNotes": ""
            })
            .as_object()
            .unwrap(),
            None,
        )
        .await
        .unwrap();

        crate::ui::dispatch_bridge_rpc(
            Arc::clone(&state),
            Surface::Main,
            "meetings.toggleActionItem",
            json!({
                "id": "m-regen",
                "actionItemId": "act-1",
                "text": "Send recap",
                "done": true
            })
            .as_object()
            .unwrap(),
            None,
        )
        .await
        .unwrap();

        let synth = SynthesizedNotes {
            summary: "Regenerated summary".to_string(),
            enhanced_notes: "## Actions\n- [ ] Send recap\n".to_string(),
            action_items: vec![ExtractedActionItem {
                id: "act-1".to_string(),
                text: "Send recap".to_string(),
                owner: None,
                due: None,
                done: false,
                seconds: None,
            }],
            engine_name: Some("local".to_string()),
        };

        let committed = commit_regenerated_meeting_notes(
            &state.store,
            "m-regen",
            "engineering".to_string(),
            synth,
        )
        .unwrap();
        assert_eq!(committed.title, "Renamed During Regen");
        assert_eq!(
            committed.user_notes.as_deref(),
            Some("Saved personal notes during regen.")
        );
        assert_eq!(
            committed.post_meeting_notes.as_deref(),
            Some("Post-meeting notes during regen.")
        );
        assert_eq!(committed.summary.as_deref(), Some("Regenerated summary"));
        assert!(committed.action_items.first().is_some_and(|a| a.done));
    }

    #[test]
    fn dismiss_does_not_close_companion_when_revision_changed() {
        assert!(!should_close_companion_on_dismiss(
            CompanionMode::Detect,
            5,
            Some(4),
            false,
            Some("ev-cal-a"),
            false,
            true,
            false,
            Surface::Companion,
        ));
        assert!(!should_close_companion_on_dismiss(
            CompanionMode::Detect,
            5,
            Some(4),
            false,
            None,
            false,
            false,
            false,
            Surface::Companion,
        ));
        assert!(should_close_companion_on_dismiss(
            CompanionMode::Detect,
            4,
            Some(4),
            false,
            Some("ev-cal-a"),
            false,
            true,
            false,
            Surface::Companion,
        ));
        assert!(!should_close_companion_on_dismiss(
            CompanionMode::Detect,
            4,
            Some(4),
            false,
            Some("ev-cal-a"),
            true,
            true,
            false,
            Surface::Companion,
        ));
    }
}
