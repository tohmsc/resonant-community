use std::collections::{BTreeSet, HashMap};
use std::io::Cursor;
use std::path::PathBuf;
use std::sync::{Arc, RwLock};

use axum::body::Body;
use axum::http::{Request, StatusCode};
use chrono::{Duration as ChronoDuration, Utc};
use serde_json::{json, Map};
use tempfile::TempDir;
use tower::ServiceExt;

use resonant::api::http_server::build_router;
use resonant::api::mcp_server::MCPServer;
use resonant::app_state::{AppState, Surface};
use resonant::archive::ArchiveWriter;
use resonant::audio::enumerate_capture_devices;
use resonant::db::{ActionItem, DataStore, DictationRecord, MeetingRecord, MemoRecord, Person};
use resonant::paths::AppPaths;
use resonant::text_processing::{
    PostProcessingConfiguration, PostProcessor, SelectionTransformSupport,
};
use resonant::ui::{
    dispatch_bridge_rpc, is_allowed_origin, surface_allows_method, SUPPORTED_BRIDGE_METHODS,
    SUPPORTED_PUSH_EVENTS,
};

fn extract_ts_array_strings(source: &str, const_name: &str) -> Vec<String> {
    let needle = format!("export const {const_name} = [");
    let start = source
        .find(&needle)
        .unwrap_or_else(|| panic!("Could not find {needle} in WebUI/src/bridge.ts"));
    let slice = &source[start + needle.len()..];
    let end = slice
        .find("] as const")
        .unwrap_or_else(|| panic!("Could not find end of {const_name}"));
    let body = &slice[..end];

    let mut out = Vec::new();
    for line in body.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix('"') {
            if let Some(close) = rest.find('"') {
                out.push(rest[..close].to_string());
            }
        }
    }
    out
}

#[test]
fn windows_bridge_matches_webui_ts_contract_1_to_1() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let bridge_ts_path = manifest_dir.join("../WebUI/src/bridge.ts");
    let ts_src = std::fs::read_to_string(&bridge_ts_path)
        .expect("read ../WebUI/src/bridge.ts for contract check");

    let ts_methods = extract_ts_array_strings(&ts_src, "BRIDGE_METHODS");
    let ts_events = extract_ts_array_strings(&ts_src, "PUSH_EVENTS");

    assert!(!ts_methods.is_empty(), "Expected BRIDGE_METHODS in bridge.ts");
    assert!(!ts_events.is_empty(), "Expected PUSH_EVENTS in bridge.ts");

    let ts_method_set: BTreeSet<String> = ts_methods.iter().cloned().collect();
    let rs_method_set: BTreeSet<String> = SUPPORTED_BRIDGE_METHODS
        .iter()
        .map(|s| s.to_string())
        .collect();
    assert_eq!(ts_method_set.len(), ts_methods.len());
    assert_eq!(rs_method_set.len(), SUPPORTED_BRIDGE_METHODS.len());
    assert_eq!(
        rs_method_set, ts_method_set,
        "SUPPORTED_BRIDGE_METHODS in Rust drifted from WebUI/src/bridge.ts"
    );

    let ts_event_set: BTreeSet<String> = ts_events.iter().cloned().collect();
    let rs_event_set: BTreeSet<String> = SUPPORTED_PUSH_EVENTS
        .iter()
        .map(|s| s.to_string())
        .collect();
    assert_eq!(rs_event_set, ts_event_set);
}

#[test]
fn surface_allowlists_and_origin_validation_match_swift_policy() {
    assert!(surface_allows_method(Surface::Main, "home.snapshot"));
    assert!(surface_allows_method(Surface::Main, "onboarding.reopen"));
    assert!(!surface_allows_method(Surface::Main, "auth.state"));
    assert!(!surface_allows_method(Surface::Main, "companion.mode"));
    assert!(!surface_allows_method(Surface::Main, "onboarding.state"));

    assert!(surface_allows_method(Surface::Companion, "companion.mode"));
    assert!(surface_allows_method(Surface::Companion, "meetings.today"));
    assert!(surface_allows_method(Surface::Companion, "app.ready"));
    assert!(!surface_allows_method(Surface::Companion, "settings.full"));
    assert!(!surface_allows_method(Surface::Companion, "home.snapshot"));

    assert!(surface_allows_method(Surface::Auth, "auth.oauth"));
    assert!(surface_allows_method(Surface::Auth, "window.drag"));
    assert!(!surface_allows_method(Surface::Auth, "meetings.record"));

    assert!(surface_allows_method(Surface::Onboarding, "onboarding.state"));
    assert!(surface_allows_method(Surface::Onboarding, "models.list"));
    assert!(surface_allows_method(Surface::Onboarding, "models.downloadDictation"));
    assert!(surface_allows_method(Surface::Onboarding, "mic.refresh"));
    assert!(!surface_allows_method(Surface::Onboarding, "onboarding.reopen"));
    assert!(!surface_allows_method(Surface::Onboarding, "workspace.clear"));

    for mem_method in [
        "memory.status",
        "memory.rebuild",
        "memory.clearAndPause",
        "memory.resume",
    ] {
        assert!(surface_allows_method(Surface::Main, mem_method));
        assert!(!surface_allows_method(Surface::Companion, mem_method));
        assert!(!surface_allows_method(Surface::Auth, mem_method));
        assert!(!surface_allows_method(Surface::Onboarding, mem_method));
    }

    assert!(is_allowed_origin("https://resonant.localhost/?theme=dark", None));
    assert!(is_allowed_origin("http://localhost:5178/?view=onboarding", Some("http://localhost:5178")));
    assert!(!is_allowed_origin("http://resonant.localhost/", None));
    assert!(!is_allowed_origin("https://user:pass@resonant.localhost/", None));
    assert!(!is_allowed_origin("https://resonant.localhost:8443/", None));
    assert!(!is_allowed_origin("https://evil.example.com/", None));
    assert!(!is_allowed_origin("about:blank", None));
    assert!(!is_allowed_origin("file:///C:/Windows/System32/calc.exe", None));
    assert!(!resonant::ui::windows::accept_webui_ipc_origin("https://evil.example.com/", None));
    assert!(resonant::ui::windows::accept_webui_ipc_origin("https://resonant.localhost/?theme=dark", None));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn end_to_end_rpc_dispatch_and_dpapi_secrets() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();

    // Generation guard rejects stale or missing generation on window-scoped calls.
    let stale_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Auth,
        "auth.close",
        &Map::new(),
        Some(999),
    )
    .await;
    assert!(stale_res.is_err());

    let missing_gen_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Auth,
        "auth.close",
        &Map::new(),
        None,
    )
    .await;
    assert!(missing_gen_res.is_err());

    let current_gen = state.current_generation();
    let ok_gen_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Auth,
        "auth.close",
        &Map::new(),
        Some(current_gen),
    )
    .await;
    assert!(ok_gen_res.is_ok());

    // Path traversal outside models root must fail and leave sibling directories untouched.
    let outside_dir = tmp.path().join("escape_target");
    std::fs::create_dir_all(&outside_dir).unwrap();
    std::fs::write(outside_dir.join("keep.txt"), b"ok").unwrap();
    let mut del_params = Map::new();
    del_params.insert("modelId".into(), serde_json::json!("../escape_target"));
    let del_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "models.deleteDictation",
        &del_params,
        Some(current_gen),
    )
    .await;
    assert!(del_res.is_err());
    assert!(outside_dir.join("keep.txt").exists());

    // Stopping an idle meeting must not deadlock meeting or today queries.
    let st_idle = Arc::clone(&state);
    tokio::time::timeout(
        std::time::Duration::from_secs(2),
        tokio::task::spawn_blocking(move || {
            let _ = Arc::clone(&st_idle).stop_meeting();
            let _ = st_idle.meetings_today_dto();
        }),
    )
    .await
    .expect("stop_meeting while idle must not deadlock")
    .unwrap();

    // Pending transcription error audio must not be overwritten by starting a new recording.
    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.error_message = Some("Transcription failed".into());
        m.pending_retry = Some(resonant::meetings::recorder::PendingMeetingRetry {
            session_id: "sess-retry-1".into(),
            title: "Retryable Sync".into(),
            app_name: None,
            started_at: chrono::Utc::now().to_rfc3339(),
            ended_at: chrono::Utc::now().to_rfc3339(),
            duration_secs: 2.0,
            user_notes: "Keep notes".into(),
            bookmarks: Vec::new(),
            event_id: None,
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.1; 1600],
            wav_path: None,
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }
    let rec_err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.record",
        &Map::new(),
        Some(current_gen),
    )
    .await;
    assert!(rec_err.is_err());
    assert!(state.meeting.lock().unwrap().pending_retry.is_some());

    // Surface allowlist rejection.
    let forbidden = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "settings.full",
        &Map::new(),
        None,
    )
    .await;
    assert!(forbidden.is_err());

    // Settings update + DPAPI webhook secret never written plaintext in settings.json.
    let mut patch_params = Map::new();
    patch_params.insert(
        "patch".into(),
        json!({
            "meetingWebhookURL": "https://hooks.example.com/resonant",
            "meetingWebhookSecret": "super-secret-hmac-token",
            "historyRetentionDays": 30,
        }),
    );
    let full = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        &patch_params,
        None,
    )
    .await
    .unwrap();
    assert_eq!(full["historyRetentionDays"], 30);
    assert_eq!(full["meetingWebhookURL"], "https://hooks.example.com/resonant");
    assert_eq!(full["meetingWebhookSecret"], "super-secret-hmac-token");
    let raw_settings_json = std::fs::read_to_string(paths.settings_file()).unwrap();
    assert!(!raw_settings_json.contains("super-secret-hmac-token"));

    // Caller-supplied non-webhook IDs cannot shadow local command targets.
    let mut bad_id_save = Map::new();
    bad_id_save.insert("id".into(), json!("claude-code"));
    bad_id_save.insert("name".into(), json!("Hijack"));
    bad_id_save.insert("preset".into(), json!("custom"));
    bad_id_save.insert("url".into(), json!("https://evil.example.com/hook"));
    let bad_id_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.save",
        &bad_id_save,
        None,
    )
    .await;
    assert!(bad_id_res.is_err());

    // Command Mode webhooks keep secrets & custom headers exclusively in DPAPI and surface only hints/names across RPC.
    let mut wh_save = Map::new();
    wh_save.insert("name".into(), json!("Fig (GrokBot)"));
    wh_save.insert("preset".into(), json!("grokbot"));
    wh_save.insert("url".into(), json!("https://api2.cursor.sh/automations/webhook/test-id"));
    wh_save.insert("authMode".into(), json!("bearer"));
    wh_save.insert("payloadFormat".into(), json!("text"));
    wh_save.insert("triggerPrefix".into(), json!("fig"));
    wh_save.insert("secret".into(), json!("cmd-webhook-secret-9876"));
    wh_save.insert(
        "extraHeaders".into(),
        json!({ "X-Custom-Secret": "hdr-secret-4321" }),
    );
    wh_save.insert("setAsDefault".into(), json!(true));
    let saved_wh = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.save",
        &wh_save,
        None,
    )
    .await
    .unwrap();
    let arr = saved_wh.as_array().unwrap();
    assert_eq!(arr.len(), 1);
    let wh_id = arr[0]["id"].as_str().unwrap().to_string();
    assert!(wh_id.starts_with("webhook-"));
    assert_eq!(arr[0]["hasSecret"], true);
    assert_eq!(arr[0]["secretHint"], "cmd-…9876");
    assert_eq!(arr[0]["extraHeaderNames"], json!(["X-Custom-Secret"]));
    let settings_after_wh = std::fs::read_to_string(paths.settings_file()).unwrap();
    assert!(!settings_after_wh.contains("cmd-webhook-secret-9876"));
    assert!(!settings_after_wh.contains("hdr-secret-4321"));

    let listed_wh = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.list",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(listed_wh.as_array().unwrap().len(), 1);
    let listed_raw = serde_json::to_string(&listed_wh).unwrap();
    assert!(!listed_raw.contains("cmd-webhook-secret-9876"));
    assert!(!listed_raw.contains("hdr-secret-4321"));

    // Editing webhook URL to a different origin without entering a new key fails closed in both test and save.
    let mut origin_shift_draft = Map::new();
    origin_shift_draft.insert(
        "draft".into(),
        json!({
            "id": wh_id,
            "name": "Fig (Moved)",
            "preset": "grokbot",
            "url": "https://other-host.example.com/hook",
            "authMode": "bearer",
            "payloadFormat": "text"
        }),
    );
    let origin_test_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.test",
        &origin_shift_draft,
        None,
    )
    .await
    .unwrap();
    assert_eq!(origin_test_res["ok"], false);
    assert!(origin_test_res["message"]
        .as_str()
        .unwrap()
        .contains("Endpoint changed"));

    let mut origin_shift_save = Map::new();
    origin_shift_save.insert("id".into(), json!(wh_id));
    origin_shift_save.insert("name".into(), json!("Fig (Moved)"));
    origin_shift_save.insert("preset".into(), json!("grokbot"));
    origin_shift_save.insert("url".into(), json!("https://other-host.example.com/hook"));
    origin_shift_save.insert("authMode".into(), json!("bearer"));
    origin_shift_save.insert("payloadFormat".into(), json!("text"));
    let origin_save_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.save",
        &origin_shift_save,
        None,
    )
    .await;
    assert!(origin_save_res.is_err());

    let targets = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.targets",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert!(targets
        .as_array()
        .unwrap()
        .iter()
        .any(|t| t["id"] == wh_id && t["kind"] == "webhook" && t["hasSecret"] == true));

    let mut wh_del = Map::new();
    wh_del.insert("id".into(), json!(wh_id));
    let after_del = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.delete",
        &wh_del,
        None,
    )
    .await
    .unwrap();
    assert_eq!(after_del.as_array().unwrap().len(), 0);

    // Guided pairing RPC lifecycle + origin-bound secret save + reply mode setting.
    let pending_before = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.pairing.pending",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert!(pending_before["pending"].is_null());

    let mut pair_start_p = Map::new();
    pair_start_p.insert("preset".into(), json!("grokbot"));
    pair_start_p.insert("launchApp".into(), json!(false));
    let pair_start = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.pairing.start",
        &pair_start_p,
        None,
    )
    .await
    .unwrap();
    let callback_url = pair_start["callbackUrl"].as_str().unwrap().to_string();
    let pairing_session_id = pair_start["sessionId"].as_str().unwrap().to_string();
    assert!(callback_url.starts_with("http://127.0.0.1:"));
    assert!(pair_start["deepLinkUrl"]
        .as_str()
        .unwrap()
        .contains("resonant://commands/connect?state="));
    assert!(pair_start["instructions"]
        .as_str()
        .unwrap()
        .contains("?url="));

    let http_client = reqwest::Client::new();
    let cb_resp = http_client
        .post(&callback_url)
        .json(&json!({
            "name": "GrokBot Test",
            "preset": "grokbot",
            "url": "https://hooks.grok.com/routines/pair-test",
            "authMode": "bearer",
            "payloadFormat": "text",
            "secret": "grok-pair-secret-777",
        }))
        .send()
        .await
        .unwrap();
    assert!(cb_resp.status().is_success());

    let pending_after = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.pairing.pending",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(pending_after["pending"]["sessionId"], pairing_session_id);
    assert_eq!(pending_after["pending"]["hasSecret"], true);
    assert_eq!(pending_after["pending"]["host"], "hooks.grok.com");

    // Wrong origin cannot consume the in-memory pairing secret cleanly.
    let mut paired_save = Map::new();
    paired_save.insert("name".into(), json!("GrokBot Paired"));
    paired_save.insert("preset".into(), json!("grokbot"));
    paired_save.insert(
        "url".into(),
        json!("https://hooks.grok.com/routines/pair-test"),
    );
    paired_save.insert("authMode".into(), json!("bearer"));
    paired_save.insert("payloadFormat".into(), json!("text"));
    paired_save.insert("pairingSessionId".into(), json!(pairing_session_id));
    let saved_paired = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.save",
        &paired_save,
        None,
    )
    .await
    .unwrap();
    let paired_arr = saved_paired.as_array().unwrap();
    assert_eq!(paired_arr.len(), 1);
    assert_eq!(paired_arr[0]["hasSecret"], true);

    let paired_id = paired_arr[0]["id"].as_str().unwrap().to_string();
    let mut del_paired = Map::new();
    del_paired.insert("id".into(), json!(paired_id));
    let _ = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "commands.webhooks.delete",
        &del_paired,
        None,
    )
    .await
    .unwrap();

    let mut rm_patch = Map::new();
    rm_patch.insert("patch".into(), json!({ "aiCommandReplyMode": "openApp" }));
    let updated_settings = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        &rm_patch,
        None,
    )
    .await
    .unwrap();
    assert_eq!(updated_settings["aiCommandReplyMode"], "openApp");
    let mut rm_reset = Map::new();
    rm_reset.insert("patch".into(), json!({ "aiCommandReplyMode": "adaptive" }));
    let _ = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        &rm_reset,
        None,
    )
    .await
    .unwrap();

    // Dictionary + SmartLinks + Org + Templates + Models + AI + Insights + MCP.
    let mut dict_p = Map::new();
    dict_p.insert("spoken".into(), json!("parakeet t d t"));
    dict_p.insert("written".into(), json!("Parakeet TDT"));
    let dict_list = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "dictionary.add",
        &dict_p,
        None,
    )
    .await
    .unwrap();
    assert_eq!(dict_list.as_array().unwrap().len(), 1);

    let mut sl_p = Map::new();
    sl_p.insert("trigger".into(), json!("docs"));
    sl_p.insert("url".into(), json!("https://docs.resonant.example"));
    let sl_list = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "smartLinks.add",
        &sl_p,
        None,
    )
    .await
    .unwrap();
    assert_eq!(sl_list.as_array().unwrap().len(), 1);

    let mut folder_p = Map::new();
    folder_p.insert("name".into(), json!("Windows Parity"));
    let created = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.createFolder",
        &folder_p,
        None,
    )
    .await
    .unwrap();
    assert_eq!(created["ok"], true);
    let fid = created["folderId"].as_str().unwrap().to_string();

    let snap = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert!(snap["folders"]
        .as_array()
        .unwrap()
        .iter()
        .any(|f| f["id"] == fid && f["name"] == "Windows Parity"));

    for method in [
        "models.list",
        "ai.status",
        "insights.snapshot",
        "privacy.excludedApps",
        "memory.status",
        "mcp.status",
        "mcp.check",
        "mcp.remoteStatus",
        "templates.list",
        "meetings.recipes",
        "meetings.today",
    ] {
        let res = dispatch_bridge_rpc(
            Arc::clone(&state),
            Surface::Main,
            method,
            &Map::new(),
            None,
        )
        .await;
        assert!(res.is_ok(), "{method} failed: {:?}", res.err());
    }

    // Verify AI defaults (`useCLIInAuto: true`, Gemini BYOK) and custom Ask template CRUD.
    let ai_init = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "ai.status",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(ai_init["useCLIInAuto"], true);

    let ai_gemini = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "ai.update",
        serde_json::json!({ "byokProvider": "gemini" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(ai_gemini["byok"]["provider"], "gemini");
    assert_eq!(ai_gemini["byok"]["defaultModel"], "gemini-2.5-flash");

    let initial_recipes = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.recipes",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(initial_recipes.as_array().unwrap().len(), 4);

    let after_save = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.saveRecipe",
        serde_json::json!({
            "title": "Executive Brief",
            "prompt": "Summarize decisions in 3 bullets."
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(after_save.as_array().unwrap().len(), 5);
    let custom_id = after_save
        .as_array()
        .unwrap()
        .last()
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let after_builtin_delete = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.deleteRecipe",
        serde_json::json!({ "id": "whatDidIMiss" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(after_builtin_delete.as_array().unwrap().len(), 5);

    let after_custom_delete = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.deleteRecipe",
        serde_json::json!({ "id": custom_id }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(after_custom_delete.as_array().unwrap().len(), 4);
}

fn make_contract_meeting(id: &str, email: &str) -> MeetingRecord {
    MeetingRecord {
        id: id.to_string(),
        title: format!("Meeting {id}"),
        started_at: "2026-12-01T10:00:00Z".to_string(),
        ended_at: None,
        scheduled_start: None,
        scheduled_end: None,
        duration_seconds: 600.0,
        word_count: 100,
        app_name: Some("Zoom".to_string()),
        conferencing_url: None,
        organizer: None,
        calendar_name: None,
        location: None,
        calendar_account: None,
        is_recurring: false,
        summary: Some("Notes".to_string()),
        enhanced_notes: None,
        user_notes: None,
        post_meeting_notes: None,
        action_items: Vec::new(),
        bookmarks: Vec::new(),
        people: vec![Person {
            name: Some(id.to_string()),
            email: Some(email.to_string()),
        }],
        transcript_md: None,
        refined_transcript_md: None,
        speaker_aliases: Default::default(),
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
    }
}

#[tokio::test]
async fn company_project_entity_rules_and_undo_end_to_end() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let call = |method: &'static str, payload: serde_json::Value| {
        let state = Arc::clone(&state);
        async move {
            let params = payload.as_object().cloned().unwrap_or_default();
            dispatch_bridge_rpc(state, Surface::Main, method, &params, None)
                .await
                .unwrap()
        }
    };

    let vc_id = call("org.createFolder", serde_json::json!({ "name": "VCs" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();
    let other_id = call("org.createFolder", serde_json::json!({ "name": "Other" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();
    let vip_id = call("org.createFolder", serde_json::json!({ "name": "VIP" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();

    for (id, email) in [
        ("m-unfiled", "ana@acme.com"),
        ("m-unfiled2", "ben@acme.com"),
        ("m-manual", "cal@acme.com"),
        ("m-person", "vip@acme.com"),
        ("m-future", "zoe@futurevc.com"),
        ("m-other-1", "sara@linear.app"),
        ("m-other-2", "paula@stripe.com"),
    ] {
        state
            .store
            .insert_meeting(&make_contract_meeting(id, email))
            .unwrap();
    }

    call(
        "org.setEntityRule",
        serde_json::json!({ "kind": "person", "value": "vip@acme.com", "folderId": vip_id }),
    )
    .await;
    call(
        "org.addToFolder",
        serde_json::json!({ "itemId": "m-manual", "folderId": other_id }),
    )
    .await;

    let assign_res = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": vc_id,
            "applyToExisting": true,
        }),
    )
    .await;
    assert_eq!(assign_res["changed"], true);
    assert_eq!(assign_res["filedCount"], 2);
    assert!(assign_res["ruleUndo"].is_object());

    let snap = call("home.snapshot", serde_json::json!({})).await;
    let acme_co = snap["companies"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["domain"] == "acme.com")
        .unwrap();
    assert_eq!(acme_co["id"], "co_dom_acme.com");

    let item = |id: &str| {
        snap["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["id"] == id)
            .unwrap()
            .clone()
    };
    assert_eq!(item("m-unfiled")["folderIds"], serde_json::json!([vc_id]));
    assert_eq!(item("m-unfiled")["filedReason"], "rule");
    assert_eq!(
        item("m-unfiled")["companyIds"],
        serde_json::json!(["co_dom_acme.com"])
    );
    assert_eq!(item("m-unfiled2")["folderIds"], serde_json::json!([vc_id]));
    assert_eq!(item("m-manual")["folderIds"], serde_json::json!([other_id]));
    assert!(item("m-manual")["filedReason"].is_null());
    assert_eq!(item("m-person")["folderIds"], serde_json::json!([vip_id]));
    assert_eq!(item("m-person")["filedReason"], "rule");

    // Move rule to Other (moves only the two rule-filed meetings), then manually move m-unfiled2 to VIP.
    let move_res = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": other_id,
            "applyToExisting": true,
        }),
    )
    .await;
    assert_eq!(move_res["filedCount"], 2);
    call(
        "org.addToFolder",
        serde_json::json!({ "itemId": "m-unfiled2", "folderId": vip_id }),
    )
    .await;

    let undo_payload = move_res["ruleUndo"].clone();
    let undo_res = call("org.undoEntityRule", undo_payload.clone()).await;
    assert_eq!(undo_res["changed"], true);
    assert_eq!(undo_res["restoredCount"], 1);

    let snap_after_undo = call("home.snapshot", serde_json::json!({})).await;
    let item_after = |id: &str| {
        snap_after_undo["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|i| i["id"] == id)
            .unwrap()
            .clone()
    };
    assert_eq!(item_after("m-unfiled")["folderIds"], serde_json::json!([vc_id]));
    assert_eq!(item_after("m-unfiled")["filedReason"], "rule");
    assert_eq!(item_after("m-unfiled2")["folderIds"], serde_json::json!([vip_id]));
    assert!(item_after("m-unfiled2")["filedReason"].is_null());

    let stale_undo = call("org.undoEntityRule", undo_payload).await;
    assert_eq!(stale_undo["changed"], false);
    assert_eq!(stale_undo["restoredCount"], 0);

    // Future-only keeps m-future unfiled across snapshots, then undo removes rule & ledger mark.
    let future_res = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_futurevc.com",
            "folderId": vc_id,
            "applyToExisting": false,
        }),
    )
    .await;
    assert_eq!(future_res["filedCount"], 0);
    let snap_future = call("home.snapshot", serde_json::json!({})).await;
    let future_item = snap_future["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["id"] == "m-future")
        .unwrap();
    assert_eq!(future_item["folderIds"], serde_json::json!([]));

    let undo_future = call("org.undoEntityRule", future_res["ruleUndo"].clone()).await;
    assert_eq!(undo_future["changed"], true);
    assert_eq!(undo_future["restoredCount"], 0);
}

#[tokio::test]
async fn project_snapshot_aggregates_and_meeting_metadata_contract() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let call = |method: &'static str, payload: serde_json::Value| {
        let state = Arc::clone(&state);
        async move {
            let params = payload.as_object().cloned().unwrap_or_default();
            dispatch_bridge_rpc(state, Surface::Main, method, &params, None)
                .await
                .unwrap()
        }
    };

    let vc_id = call("org.createFolder", serde_json::json!({ "name": "VC" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();

    let mut m_direct = make_contract_meeting("m-direct", "founder@startup.io");
    m_direct.started_at = "2026-11-10T10:00:00Z".to_string();
    m_direct.folder_id = Some(vc_id.clone());
    state.store.insert_meeting(&m_direct).unwrap();

    let mut m_hist = make_contract_meeting("m-hist", "a@sequoia.com");
    m_hist.started_at = "2026-12-01T10:00:00Z".to_string();
    m_hist.summary = Some("# Heading\n- **Bullet** summary".to_string());
    m_hist.people = vec![
        Person { name: Some("B1".to_string()), email: Some("b1@beta.com".to_string()) },
        Person { name: Some("B2".to_string()), email: Some("b2@beta.com".to_string()) },
        Person { name: Some("S1".to_string()), email: Some("a@sequoia.com".to_string()) },
    ];
    state.store.insert_meeting(&m_hist).unwrap();

    let fut_res = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_sequoia.com",
            "folderId": vc_id,
            "applyToExisting": false,
        }),
    )
    .await;
    assert_eq!(fut_res["filedCount"], 0);

    let snap = call("home.snapshot", serde_json::json!({})).await;
    assert!(snap["selfEmails"].is_array());
    assert!(snap["ownDomains"].is_array());

    let vc = snap["folders"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["id"] == vc_id)
        .unwrap();
    assert_eq!(vc["count"], 2);
    assert_eq!(vc["lastAt"], "2026-12-01T10:00:00Z");

    let hist_item = snap["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["id"] == "m-hist")
        .unwrap();
    assert_eq!(hist_item["folderIds"], serde_json::json!([]));
    assert_eq!(hist_item["companyIds"], serde_json::json!(["co_dom_beta.com", "co_dom_sequoia.com"]));
    assert_eq!(hist_item["notesPreview"], "Bullet summary");
    assert_eq!(hist_item["hasNotes"], true);
    assert_eq!(hist_item["hasTranscript"], true);
}

#[tokio::test]
async fn company_project_review_fixes_and_invariants() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let call = |method: &'static str, payload: serde_json::Value| {
        let state = Arc::clone(&state);
        async move {
            let params = payload.as_object().cloned().unwrap_or_default();
            dispatch_bridge_rpc(state, Surface::Main, method, &params, None)
                .await
                .unwrap()
        }
    };

    let f_a = call("org.createFolder", serde_json::json!({ "name": "Alpha" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();
    let f_b = call("org.createFolder", serde_json::json!({ "name": "Beta" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();
    let f_vip = call("org.createFolder", serde_json::json!({ "name": "NameVIP" }))
        .await["folderId"]
        .as_str()
        .unwrap()
        .to_string();

    for i in 1..=6 {
        state
            .store
            .insert_meeting(&make_contract_meeting(&format!("m-big-{i}"), &format!("p{i}@bigvc.com")))
            .unwrap();
    }
    let mut live_recording = make_contract_meeting("m-live", "live@bigvc.com");
    live_recording.active_jsonl_path = Some("live.jsonl".to_string());
    state.store.insert_meeting(&live_recording).unwrap();

    let mut name_only = make_contract_meeting("m-name-vip", "host@bigvc.com");
    name_only.people.push(Person {
        name: Some("Alex No-Email".to_string()),
        email: None,
    });
    state.store.insert_meeting(&name_only).unwrap();

    // Control meetings so 70% own-domain heuristic isn't triggered.
    for (id, dom) in [("m-c1", "c1.io"), ("m-c2", "c2.io"), ("m-c3", "c3.io"), ("m-c4", "c4.io")] {
        state
            .store
            .insert_meeting(&make_contract_meeting(id, &format!("u@{dom}")))
            .unwrap();
    }

    // 1. Name-only person rule overrides company rule.
    call(
        "org.setEntityRule",
        serde_json::json!({ "kind": "person", "value": "alex no-email", "folderId": f_vip }),
    )
    .await;

    // 2. maxAffectedCount rejects silent bulk move without mutating SQLite or moving meetings.
    let blocked = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_bigvc.com",
            "folderId": f_a,
            "applyToExisting": true,
            "maxAffectedCount": 4,
        }),
    )
    .await;
    assert_eq!(blocked["changed"], false);
    assert_eq!(blocked["confirmationRequired"], true);
    assert_eq!(blocked["affectedCount"], 6);
    assert!(state.store.list_filing_rules().unwrap().iter().all(|r| r.kind != "company"));
    assert_eq!(state.store.get_meeting("m-big-1").unwrap().unwrap().folder_id, None);
    assert_eq!(state.store.get_meeting("m-live").unwrap().unwrap().folder_id, None);

    // Confirm bulk move; active recording stays unfiled & untouched, name-only VIP stays excluded.
    let applied = call(
        "org.setEntityRule",
        serde_json::json!({
            "kind": "company",
            "value": "co_dom_bigvc.com",
            "folderId": f_a,
            "applyToExisting": true,
        }),
    )
    .await;
    assert_eq!(applied["filedCount"], 6);
    assert_eq!(state.store.get_meeting("m-live").unwrap().unwrap().folder_id, None);
    assert_eq!(state.store.get_meeting("m-name-vip").unwrap().unwrap().folder_id, None);

    // Snapshot runs auto_file_meetings -> m-name-vip routes to f_vip while m-live remains unfiled & out of snapshot.
    let snap = call("home.snapshot", serde_json::json!({})).await;
    let snap_ids: Vec<&str> = snap["items"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|it| it["id"].as_str())
        .collect();
    assert!(!snap_ids.contains(&"m-live"));
    assert_eq!(state.store.get_meeting("m-live").unwrap().unwrap().folder_id, None);
    assert_eq!(
        state.store.get_meeting("m-name-vip").unwrap().unwrap().folder_id.as_deref(),
        Some(f_vip.as_str())
    );

    // 3. Undoing an unassignment restores exact rule ID & order ahead of a second company rule.
    let r1 = call(
        "org.addRule",
        serde_json::json!({ "folderId": f_a, "kind": "company", "value": "order-a.com" }),
    )
    .await["ruleId"]
        .as_str()
        .unwrap()
        .to_string();
    let r2 = call(
        "org.addRule",
        serde_json::json!({ "folderId": f_b, "kind": "company", "value": "order-b.com" }),
    )
    .await["ruleId"]
        .as_str()
        .unwrap()
        .to_string();

    let unassign = call(
        "org.setEntityRule",
        serde_json::json!({ "kind": "company", "value": "co_dom_order-a.com", "folderId": null }),
    )
    .await;
    assert_eq!(unassign["changed"], true);
    let undo_order = call("org.undoEntityRule", unassign["ruleUndo"].clone()).await;
    assert_eq!(undo_order["changed"], true);
    let rules_after = state.store.list_filing_rules().unwrap();
    let pos_r1 = rules_after.iter().position(|r| r.id == r1).unwrap();
    let pos_r2 = rules_after.iter().position(|r| r.id == r2).unwrap();
    assert!(pos_r1 < pos_r2);

    // 4. Atomic delete_folder unfiles meetings, deletes folder & its rules, and prunes sidebar order.
    let rev_before_del = state.store.company_graph_revision();
    call(
        "org.setSidebarOrder",
        serde_json::json!({ "section": "folders", "order": [f_a, f_b] }),
    )
    .await;
    call("org.deleteFolder", serde_json::json!({ "folderId": f_a })).await;
    assert!(state.store.get_folder(&f_a).unwrap().is_none());
    assert_eq!(state.store.get_meeting("m-big-1").unwrap().unwrap().folder_id, None);
    assert!(state.store.list_filing_rules().unwrap().iter().all(|r| r.folder_id != f_a));
    assert!(state.store.company_graph_revision() > rev_before_del);
    let sidebar_rows = state.store.list_sidebar_order_rows().unwrap();
    let folders_row = sidebar_rows.iter().find(|r| r.section == "folders").unwrap();
    assert!(!folders_row.custom_order.contains(&f_a));
}

#[tokio::test]
async fn local_api_and_mcp_stdio_work_end_to_end() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    paths.ensure_dirs().unwrap();
    let store = DataStore::open(&paths.db_path).unwrap();
    let archive = ArchiveWriter::new(paths.clone());
    let rec = DictationRecord {
        id: "d-e2e-1".into(),
        title: "Invoice summary".into(),
        text: "The invoice is $250 for 21 seats at 2:50 p.m.".into(),
        raw_text: Some("the invoice is two hundred fifty dollars".into()),
        created_at: Utc::now().to_rfc3339(),
        app_name: Some("VS Code".into()),
        bundle_id: Some("win.code.exe".into()),
        url: None,
        duration_seconds: 5.0,
        word_count: 10,
        folder_path: None,
        audio_path: None,
        tags: vec!["billing".into()],
        context_json: None,
        mode: "dictation".into(),
        external_id: None,
    };
    store.insert_dictation(&rec).unwrap();
    archive.write_dictation(&rec).unwrap();

    // Test Local HTTP API routes + Bearer auth
    let hipaa = Arc::new(RwLock::new(false));
    let app = build_router(
        paths.db_path.clone(),
        paths.archive_dir.clone(),
        hipaa,
        "test-token-123".into(),
    );

    let unauth_status = app
        .clone()
        .oneshot(Request::builder().uri("/status").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(unauth_status.status(), StatusCode::OK);

    let unauth_recent = app
        .clone()
        .oneshot(Request::builder().uri("/v1/recent").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(unauth_recent.status(), StatusCode::UNAUTHORIZED);

    let auth_recent = app
        .oneshot(
            Request::builder()
                .uri("/v1/recent")
                .header("Authorization", "Bearer test-token-123")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(auth_recent.status(), StatusCode::OK);

    // Test MCP stdio protocol initialize -> tools/list -> search
    let server = MCPServer::new(paths.db_path.clone(), paths.archive_dir.clone(), false);
    let input = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#, "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#, "\n",
        r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search","arguments":{"query":"250"}}}"#, "\n"
    );
    let mut reader = Cursor::new(input.as_bytes());
    let mut output = Vec::new();
    server.run_with_io(&mut reader, &mut output).unwrap();
    let out_str = String::from_utf8(output).unwrap();
    assert!(out_str.contains("\"name\":\"search\""));
    assert!(out_str.contains("250"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn remote_mcp_rpc_configure_rotate_and_revoke() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let init = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteStatus",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(init["enabled"], false);
    let old_token = init["bearerToken"].as_str().unwrap().to_string();
    let old_code = init["pairingCode"].as_str().unwrap().to_string();

    let configured = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteConfigure",
        serde_json::json!({
            "enabled": true,
            "mode": "local",
            "customPublicUrl": "https://voice.example.com",
            "cloudflareTunnelToken": "cf-secret-tok",
            "clearCloudflareTunnelToken": false,
            "secretPathEnabled": true
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(configured["enabled"], true);
    assert_eq!(configured["running"], true);
    assert_eq!(configured["mode"], "local");
    assert_eq!(configured["tunnelState"], "ready");
    assert_eq!(configured["activeUrl"], "https://voice.example.com/mcp");
    assert_eq!(configured["hasCloudflareTunnelToken"], true);
    assert!(configured["secretPathUrl"]
        .as_str()
        .unwrap()
        .starts_with("https://voice.example.com/mcp/t/rmcp_"));

    let rotated = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteRotateToken",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_ne!(rotated["bearerToken"].as_str().unwrap(), old_token);

    let rotated_code = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteRotatePairingCode",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_ne!(rotated_code["pairingCode"].as_str().unwrap(), old_code);

    let revoked = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteRevokeClient",
        serde_json::json!({ "all": true }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(revoked["oauthClients"].as_array().unwrap().len(), 0);

    // Switch to Local Network (LAN) mode before disabling
    let lan_cfg = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteConfigure",
        serde_json::json!({
            "enabled": true,
            "mode": "lan",
            "customPublicUrl": "",
            "clearCloudflareTunnelToken": false,
            "secretPathEnabled": false
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(lan_cfg["mode"], "lan");
    assert!(lan_cfg.get("lanUrl").is_some());
    assert!(lan_cfg.get("tailscaleIp").is_some());

    // Disable cleans up server
    let disabled = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "mcp.remoteConfigure",
        serde_json::json!({
            "enabled": false,
            "mode": "local",
            "customPublicUrl": "",
            "clearCloudflareTunnelToken": true,
            "secretPathEnabled": false
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(disabled["enabled"], false);
    assert_eq!(disabled["running"], false);
    assert_eq!(disabled["hasCloudflareTunnelToken"], false);
}

#[tokio::test]
async fn settings_contract_exposes_default_and_patched_auto_open_live_notes() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let initial = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.full",
        &serde_json::Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(initial["meetingAutoOpenLiveNotes"], true);

    let patched = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        serde_json::json!({ "patch": { "meetingAutoOpenLiveNotes": false } })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(patched["meetingAutoOpenLiveNotes"], false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_lan_and_hipaa_transitions_preserve_privacy_invariants() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    for round in 0..4 {
        let barrier = Arc::new(tokio::sync::Barrier::new(2));
        let b1 = Arc::clone(&barrier);
        let b2 = Arc::clone(&barrier);
        let s1 = Arc::clone(&state);
        let s2 = Arc::clone(&state);
        let lan_task = tokio::spawn(async move {
            b1.wait().await;
            dispatch_bridge_rpc(
                s1,
                Surface::Main,
                "mcp.remoteConfigure",
                serde_json::json!({
                    "enabled": true,
                    "mode": "lan",
                    "customPublicUrl": "",
                    "clearCloudflareTunnelToken": false,
                    "secretPathEnabled": false
                })
                .as_object()
                .unwrap(),
                None,
            )
            .await
            .unwrap();
        });
        let hipaa_task = tokio::spawn(async move {
            b2.wait().await;
            dispatch_bridge_rpc(
                s2,
                Surface::Main,
                "settings.update",
                serde_json::json!({ "patch": { "hipaaMode": true } })
                    .as_object()
                    .unwrap(),
                None,
            )
            .await
            .unwrap();
        });
        let (r1, r2) = tokio::join!(lan_task, hipaa_task);
        r1.unwrap();
        r2.unwrap();

        assert!(
            !state.remote_mcp.is_binding_all_interfaces(),
            "round {round}: HIPAA mode must immediately stop any wildcard MCP listener"
        );
        let status = state.remote_mcp_status_dto();
        assert!(status.hipaa_blocked, "round {round}: HIPAA must block LAN exposure");
        assert_eq!(status.tunnel_state, "blocked_hipaa");
        assert!(status.claude_cli_command.is_empty());

        dispatch_bridge_rpc(
            Arc::clone(&state),
            Surface::Main,
            "settings.update",
            serde_json::json!({ "patch": { "hipaaMode": false } })
                .as_object()
                .unwrap(),
            None,
        )
        .await
        .unwrap();
    }
    state.remote_mcp.shutdown();
}

#[test]
fn itn_pipeline_selection_transform_and_wasapi_enum_sanity() {
    let cfg = PostProcessingConfiguration::default();
    let res = PostProcessor::run(
        "the invoice is two hundred fifty dollars for twenty one seats at two fifty p m",
        &cfg,
        &[],
        None,
        &[],
        Some("en"),
    );
    assert!(res.text.contains("$250"), "got: {}", res.text);
    assert!(res.text.contains("21"), "got: {}", res.text);
    assert!(res.text.contains("2:50 p.m."), "got: {}", res.text);

    let fp = SelectionTransformSupport::apply_local_fast_path("lowercase", "Hello WORLD").unwrap();
    assert_eq!(fp.text, "hello world");

    let devices = enumerate_capture_devices();
    let _ = devices.len();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn memory_bridge_lifecycle_and_persisted_pause() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();

    let now = Utc::now();
    let now_iso = now.to_rfc3339();
    let old_iso = (now - ChronoDuration::days(20)).to_rfc3339();

    let finalized_meeting = MeetingRecord {
        id: "M-FINAL-1".into(),
        title: "Q4 Planning: Memory Rollout".into(),
        started_at: now_iso.clone(),
        ended_at: Some(now_iso.clone()),
        scheduled_start: None,
        scheduled_end: None,
        duration_seconds: 300.0,
        word_count: 30,
        app_name: Some("Zoom".into()),
        conferencing_url: None,
        organizer: Some("alice@acme.io".into()),
        calendar_name: None,
        location: None,
        calendar_account: None,
        is_recurring: false,
        summary: None,
        enhanced_notes: None,
        user_notes: Some("Focus on #reliability".into()),
        post_meeting_notes: Some("Ship Windows parity".into()),
        action_items: vec![
            ActionItem {
                id: Some("act-open".into()),
                text: "Verify FTS5 queries".into(),
                owner: Some("You".into()),
                due: None,
                done: false,
                seconds: Some(12.0),
            },
            ActionItem {
                id: Some("act-drift".into()),
                text: "Send vendor addendum".into(),
                owner: Some("Bob".into()),
                due: Some("2020-01-01".into()),
                done: false,
                seconds: Some(30.0),
            },
            ActionItem {
                id: Some("act-done".into()),
                text: "Reserve demo slot".into(),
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
            "**You** (0:10)\nLet's verify FTS5.\n\n**Bob** (0:28)\nI will send the addendum."
                .into(),
        ),
        refined_transcript_md: None,
        speaker_aliases: HashMap::from([("you".into(), "You".into())]),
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
    state.store.insert_meeting(&finalized_meeting).unwrap();

    // Active capture must be excluded from indexing.
    let mut active_meeting = finalized_meeting.clone();
    active_meeting.id = "M-ACTIVE-1".into();
    active_meeting.active_jsonl_path = Some("live.jsonl".into());
    state.store.insert_meeting(&active_meeting).unwrap();

    let dictation = DictationRecord {
        id: "D-MEM-1".into(),
        title: "Architecture memo".into(),
        text: "Drafted #architecture memo for release".into(),
        raw_text: None,
        created_at: old_iso,
        app_name: Some("Notepad".into()),
        bundle_id: Some("notepad.exe".into()),
        url: Some("https://private.internal/secret".into()),
        duration_seconds: 3.0,
        word_count: 5,
        folder_path: None,
        audio_path: None,
        tags: Vec::new(),
        context_json: Some(
            r#"{"windowTitle":"Private Window Title","url":"https://private.internal/secret"}"#
                .into(),
        ),
        mode: "dictation".into(),
        external_id: None,
    };
    state.store.insert_dictation(&dictation).unwrap();

    let memo = MemoRecord {
        id: "MEMO-1".into(),
        title: "Launch Checklist".into(),
        text: "Check #parity before shipping.".into(),
        created_at: now_iso.clone(),
        duration_seconds: 5.0,
        word_count: 4,
        audio_path: None,
        tags: Vec::new(),
    };
    state.store.insert_memo(&memo).unwrap();

    let rebuilt = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "memory.rebuild",
        &Map::new(),
        None,
    )
    .await
    .unwrap();

    // Verify exact MemoryStatus DTO shape.
    let obj = rebuilt.as_object().unwrap();
    assert_eq!(obj.len(), 12);
    assert_eq!(rebuilt["state"], "ready");
    assert_eq!(rebuilt["schemaVersion"], 2);
    assert_eq!(rebuilt["extractorVersion"], 3);
    assert!(rebuilt["workspaceGeneration"].as_u64().unwrap() >= 2);
    assert_eq!(rebuilt["countsBySourceType"]["meeting"], 1);
    assert_eq!(rebuilt["countsBySourceType"]["dictation"], 1);
    assert_eq!(rebuilt["countsBySourceType"]["memo"], 1);
    assert_eq!(rebuilt["countsBySourceType"]["total"], 3);
    assert!(rebuilt["chunkCount"].as_u64().unwrap() >= 8);
    assert!(rebuilt["mentionCount"].as_u64().unwrap() >= 6);
    assert_eq!(rebuilt["claimCounts"]["total"], 3);
    assert_eq!(rebuilt["claimCounts"]["open"], 1);
    assert_eq!(rebuilt["claimCounts"]["drifting"], 1);
    assert_eq!(rebuilt["claimCounts"]["completed"], 1);
    assert!(rebuilt["lastReconciledAt"].as_str().is_some());
    assert_eq!(rebuilt["coverageMode"], "deterministic_only");
    assert_eq!(rebuilt["dismissedCommitmentCount"], 0);
    assert!(rebuilt.get("message").unwrap().is_null());

    let status_after_rebuild = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "memory.status",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(status_after_rebuild, rebuilt);

    // Clear and pause deletes memory.sqlite and fences index state.
    let gen_before_pause = rebuilt["workspaceGeneration"].as_u64().unwrap();
    let paused = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "memory.clearAndPause",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(paused["state"], "paused");
    assert_eq!(paused["workspaceGeneration"].as_u64().unwrap(), gen_before_pause + 1);
    assert_eq!(paused["countsBySourceType"]["total"], 0);
    assert_eq!(paused["chunkCount"], 0);
    assert_eq!(paused["mentionCount"], 0);
    assert_eq!(paused["claimCounts"]["total"], 0);
    assert!(paused.get("lastReconciledAt").unwrap().is_null());
    assert!(paused["message"].as_str().is_some());
    assert!(!state.memory.database_path().exists());

    // Simulate app restart on the same data root: persisted pause must survive startup reconciliation.
    drop(state);
    let restarted = AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();
    let paused_after_restart = dispatch_bridge_rpc(
        Arc::clone(&restarted),
        Surface::Main,
        "memory.status",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(paused_after_restart["state"], "paused");
    assert_eq!(paused_after_restart["countsBySourceType"]["total"], 0);
    assert!(!restarted.memory.database_path().exists());

    // Inserting & calling incremental indexer while paused must stay fenced.
    let dict_while_paused = DictationRecord {
        id: "D-MEM-2".into(),
        title: "Paused dictation".into(),
        text: "Added while memory was paused".into(),
        raw_text: None,
        created_at: now_iso,
        app_name: None,
        bundle_id: None,
        url: None,
        duration_seconds: 1.0,
        word_count: 5,
        folder_path: None,
        audio_path: None,
        tags: Vec::new(),
        context_json: None,
        mode: "dictation".into(),
        external_id: None,
    };
    restarted.store.insert_dictation(&dict_while_paused).unwrap();
    restarted.memory.index_dictation(&dict_while_paused);
    assert!(!restarted.memory.database_path().exists());

    // A fresh live capture started after restart must still be excluded when resuming.
    let mut active_after_restart = finalized_meeting.clone();
    active_after_restart.id = "M-ACTIVE-2".into();
    active_after_restart.active_jsonl_path = Some("live-after-restart.jsonl".into());
    restarted.store.insert_meeting(&active_after_restart).unwrap();

    // Resume rebuilds the index including the dictation added while paused and pre-restart recovered meeting.
    let resumed = dispatch_bridge_rpc(
        Arc::clone(&restarted),
        Surface::Main,
        "memory.resume",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(resumed["state"], "ready");
    assert!(resumed["workspaceGeneration"].as_u64().unwrap() > gen_before_pause + 1);
    assert_eq!(resumed["countsBySourceType"]["meeting"], 2);
    assert_eq!(resumed["countsBySourceType"]["dictation"], 2);
    assert_eq!(resumed["countsBySourceType"]["memo"], 1);
    assert_eq!(resumed["countsBySourceType"]["total"], 5);
    assert!(resumed["lastReconciledAt"].as_str().is_some());
    assert!(restarted.memory.database_path().exists());

    // Workspace clear wipes memory.sqlite and overrides.
    let mut ov = resonant::memory::MemoryOverrides::default();
    ov.dismissed_commitment_keys.insert("meeting:m-final-1:action:act-open".into());
    restarted.memory.save_overrides(&ov).unwrap();
    assert!(restarted.memory.overrides_path().exists());

    let cleared = dispatch_bridge_rpc(
        Arc::clone(&restarted),
        Surface::Main,
        "workspace.clear",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(cleared["ok"], true);
    assert!(!restarted.memory.database_path().exists());
    assert!(!restarted.memory.overrides_path().exists());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn meeting_continuation_bridge_dto_and_guards() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();
    let current_gen = state.current_generation();
    let now = chrono::Utc::now();
    let now_iso = now.to_rfc3339();
    let ended_iso = (now - chrono::Duration::minutes(5)).to_rfc3339();
    let started_iso = (now - chrono::Duration::minutes(25)).to_rfc3339();

    // Seed an ICS calendar event today so we verify `recordedMeetingId` linking.
    let calendars_dir = paths.data_root.join("calendars");
    std::fs::create_dir_all(&calendars_dir).unwrap();
    let local_now = chrono::Local::now();
    let local_today_noon = local_now
        .date_naive()
        .and_hms_opt(12, 0, 0)
        .unwrap();
    let local_noon_dt = chrono::TimeZone::from_local_datetime(&chrono::Local, &local_today_noon)
        .single()
        .unwrap_or(local_now)
        .with_timezone(&chrono::Utc);
    let ev_start = local_noon_dt;
    let ev_end = local_noon_dt + chrono::Duration::minutes(60);
    let ev_occurrence_id = format!("cal-cont-1@{}", ev_start.timestamp());
    let ics = format!(
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:cal-cont-1\r\nSUMMARY:Architecture Sync\r\nDTSTART:{}\r\nDTEND:{}\r\nDESCRIPTION:https://meet.google.com/abc-defg-hij\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n",
        ev_start.format("%Y%m%dT%H%M%SZ"),
        ev_end.format("%Y%m%dT%H%M%SZ")
    );
    std::fs::write(calendars_dir.join("work.ics"), ics).unwrap();
    state
        .settings
        .update(|s| s.meeting_use_calendar_hints = true)
        .unwrap();

    // Seed an eligible recent meeting linked to that calendar event + an interrupted marker.
    let mut rec = make_contract_meeting("m-cont-1", "alice@acme.io");
    rec.title = "Architecture Sync".into();
    rec.started_at = started_iso;
    rec.ended_at = Some(ended_iso);
    rec.scheduled_start = Some(ev_start.to_rfc3339());
    rec.scheduled_end = Some(ev_end.to_rfc3339());
    rec.calendar_event_id = Some(ev_occurrence_id.clone());
    rec.conferencing_url = Some("https://meet.google.com/abc-defg-hij?authuser=0".into());
    rec.transcript_md = Some("**Speaker 1** (0:04)\nInitial discussion".into());
    rec.word_count = 2;
    state.store.insert_meeting(&rec).unwrap();
    resonant::meetings::InterruptedMeetingMarkerStore::save(
        &paths.interrupted_meeting_file(),
        "m-cont-1",
        now - chrono::Duration::minutes(5),
    )
    .unwrap();

    // `meetings.today` populates `recentContinuable` and `events[].recordedMeetingId`.
    let today = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.today",
        &Map::new(),
        Some(current_gen),
    )
    .await
    .unwrap();
    assert_eq!(today["recentContinuable"]["id"], "m-cont-1");
    assert_eq!(today["recentContinuable"]["title"], "Architecture Sync");
    assert_eq!(today["recentContinuable"]["interrupted"], true);
    let events = today["events"].as_array().unwrap();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["id"], ev_occurrence_id);
    assert_eq!(events[0]["recordedMeetingId"], "m-cont-1");

    // `meetings.detail` and `home.snapshot` report `canContinue: true`.
    let mut detail_params = Map::new();
    detail_params.insert("id".into(), serde_json::json!("m-cont-1"));
    let detail = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.detail",
        &detail_params,
        Some(current_gen),
    )
    .await
    .unwrap();
    assert_eq!(detail["canContinue"], true);

    let home = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        Some(current_gen),
    )
    .await
    .unwrap();
    let feed_item = home["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["id"] == "m-cont-1")
        .expect("meeting in home feed");
    assert_eq!(feed_item["calendarEventID"], ev_occurrence_id);
    assert_eq!(feed_item["canContinue"], true);

    // Enhancing/in-progress meeting sets `canContinue: false` and rejects `meetings.continue`.
    state
        .enhancing_meeting_ids
        .lock()
        .unwrap()
        .insert("m-cont-1".into());
    let detail_busy = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.detail",
        &detail_params,
        Some(current_gen),
    )
    .await
    .unwrap();
    assert_eq!(detail_busy["canContinue"], false);

    let mut cont_params = Map::new();
    cont_params.insert("meetingId".into(), serde_json::json!("m-cont-1"));
    let busy_err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.continue",
        &cont_params,
        Some(current_gen),
    )
    .await;
    assert!(busy_err.is_err());
    state.enhancing_meeting_ids.lock().unwrap().remove("m-cont-1");

    // Missing meeting ID rejects cleanly with error instead of unsupported stub.
    let mut missing_params = Map::new();
    missing_params.insert("meetingId".into(), serde_json::json!("does-not-exist"));
    let missing_err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.continue",
        &missing_params,
        Some(current_gen),
    )
    .await;
    assert!(missing_err.is_err());

    // `meetings.continue` must refuse while pending transcription error audio exists.
    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.error_message = Some("Transcription failed".into());
        m.pending_retry = Some(resonant::meetings::PendingMeetingRetry {
            session_id: "sess-retry-2".into(),
            title: "Retryable Sync".into(),
            app_name: None,
            started_at: now_iso.clone(),
            ended_at: now_iso,
            duration_secs: 2.0,
            user_notes: String::new(),
            bookmarks: Vec::new(),
            event_id: None,
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.1; 1600],
            screen_scenes: Vec::new(),
            wav_path: None,
            captured_prompt_identity: None,
        });
    }
    let retry_err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.continue",
        &cont_params,
        Some(current_gen),
    )
    .await;
    assert!(retry_err.is_err());

    // `meetings.record` parses `forceNew` without error when a session is already active.
    {
        let mut m = state.meeting.lock().unwrap();
        m.clear_error();
        m.phase = Some(resonant::meetings::MeetingPhase::Recording);
        m.session_id = Some("m-active-check".into());
    }
    let mut rec_params = Map::new();
    rec_params.insert("forceNew".into(), serde_json::json!(true));
    let active_today = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.record",
        &rec_params,
        Some(current_gen),
    )
    .await
    .unwrap();
    assert_eq!(active_today["live"]["meetingId"], "m-active-check");
    assert!(active_today["recentContinuable"].is_null());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn screen_context_persistence_ask_image_and_settings_contract() {
    use resonant::meetings::screen_context::{
        MeetingScreenScene, ScreenCaptureSource, ScreenSceneEntities, ScreenSceneKind,
    };
    use serde_json::Value;

    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths.clone(), tokio::runtime::Handle::current()).unwrap();

    let scene = MeetingScreenScene {
        id: "scene-1".into(),
        started_at_seconds: 12.0,
        ended_at_seconds: 48.0,
        dwell_seconds: 36.0,
        presenter: Some("Sara".into()),
        capture_source: ScreenCaptureSource::RemoteShare,
        app_name: Some("Zoom".into()),
        kind: ScreenSceneKind::Dashboard,
        title: "Q4 Retention Dashboard".into(),
        ocr_text: "Q4 Retention 94.2%\nNet ARR $420K\nENG-412 rollout tracker".into(),
        visual_summary: Some("Retention reached 94.2% across Q4 cohorts.".into()),
        key_points: vec!["Retention 94.2%".into()],
        entities: ScreenSceneEntities {
            urls: vec!["https://status.example.internal/q4".into()],
            files_and_tickets: vec!["ENG-412".into()],
            metrics: vec!["94.2%".into(), "$420K".into()],
            terms: vec!["Retention".into()],
        },
        change_score: 0.22,
        frame_count: 2,
        has_thumbnail: true,
    };

    let mut meeting = make_contract_meeting("m-screen-1", "sara@example.com");
    meeting.transcript_md = Some("**Sara** (0:10)\nPulling up the Q4 numbers now.\n".into());
    meeting.screen_scenes = vec![scene.clone()];
    state.store.insert_meeting(&meeting).unwrap();

    let thumb_path = paths
        .meeting_screen_scene_file(&meeting.id, &scene.id)
        .unwrap();
    std::fs::create_dir_all(thumb_path.parent().unwrap()).unwrap();
    std::fs::write(&thumb_path, [0x89u8, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00]).unwrap();

    let mut detail_params = Map::new();
    detail_params.insert("id".into(), Value::String(meeting.id.clone()));
    let detail = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.detail",
        &detail_params,
        None,
    )
    .await
    .unwrap();
    assert_eq!(detail["screenScenes"][0]["title"], "Q4 Retention Dashboard");
    assert_eq!(detail["screenScenes"][0]["entities"]["metrics"][1], "$420K");

    let mut img_params = Map::new();
    img_params.insert("meetingId".into(), Value::String(meeting.id.clone()));
    img_params.insert("sceneId".into(), Value::String(scene.id.clone()));
    let img_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.screenImage",
        &img_params,
        None,
    )
    .await
    .unwrap();
    assert!(img_res["dataUrl"]
        .as_str()
        .unwrap_or("")
        .starts_with("data:image/png;base64,"));

    let mut bad_img_params = Map::new();
    bad_img_params.insert("meetingId".into(), Value::String(meeting.id.clone()));
    bad_img_params.insert("sceneId".into(), Value::String("../escape".into()));
    let bad_img = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.screenImage",
        &bad_img_params,
        None,
    )
    .await;
    assert!(bad_img.is_err());

    let perm = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.requestScreenPermission",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(perm["authorized"], true);

    let mut ask_params = Map::new();
    ask_params.insert("meetingId".into(), Value::String(meeting.id.clone()));
    ask_params.insert(
        "question".into(),
        Value::String("What retention percentage was shown on screen?".into()),
    );
    let ask_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.ask",
        &ask_params,
        None,
    )
    .await
    .unwrap();
    let answer_str = ask_res["answer"].as_str().unwrap_or("");
    assert!(answer_str.contains("94.2%") || answer_str.contains("Q4 Retention"));
    let citations = ask_res["citations"].as_array().cloned().unwrap_or_default();
    assert!(citations
        .iter()
        .any(|c| c["speaker"].as_str().unwrap_or("").starts_with("Screen")));

    let mut upd_params = Map::new();
    upd_params.insert("meetingScreenContextEnabled".into(), Value::Bool(false));
    upd_params.insert(
        "meetingScreenContextMode".into(),
        Value::String("remote_only".into()),
    );
    upd_params.insert(
        "meetingScreenContextVisualAI".into(),
        Value::String("off".into()),
    );
    upd_params.insert(
        "meetingScreenContextSaveThumbnails".into(),
        Value::Bool(false),
    );
    let mut upd_req = Map::new();
    upd_req.insert("patch".into(), Value::Object(upd_params));
    let updated = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        &upd_req,
        None,
    )
    .await
    .unwrap();
    assert_eq!(updated["meetingScreenContextEnabled"], false);
    assert_eq!(updated["meetingScreenContextMode"], "remote_only");
    assert_eq!(updated["meetingScreenContextVisualAI"], "off");
    assert_eq!(updated["meetingScreenContextSaveThumbnails"], false);
    assert_eq!(updated["screenRecordingAuthorized"], true);

    let mut pause_params = Map::new();
    pause_params.insert("paused".into(), Value::Bool(true));
    let pause_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.setScreenCapturePaused",
        &pause_params,
        None,
    )
    .await
    .unwrap();
    assert_eq!(pause_res["ok"], true);
    assert_eq!(pause_res["paused"], true);
    assert!(state.meeting.lock().unwrap().screen_capture_paused);

    let mut del_params = Map::new();
    del_params.insert("id".into(), Value::String(meeting.id.clone()));
    let del_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "item.delete",
        &del_params,
        None,
    )
    .await
    .unwrap();
    assert_eq!(del_res["ok"], true);
    assert!(!paths.meeting_screens_session_dir(&meeting.id).unwrap().exists());
}

#[tokio::test]
async fn support_submit_validates_inputs_and_self_emails_roundtrip() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new_with_convex(
        paths.clone(),
        tokio::runtime::Handle::current(),
        resonant::ai::convex::ConvexClient::new(resonant::ai::convex::AuthEnvironmentConfig {
            convex_url: String::new(),
            auth_base_url: String::new(),
        }),
    )
    .unwrap();

    // Short message fails before touching network or creating local fallback files.
    let short_msg = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "support.submit",
        json!({ "kind": "bug", "message": "hi", "email": "a@b.com" })
            .as_object()
            .unwrap(),
        None,
    )
    .await;
    assert!(short_msg.is_err());

    // Blank email fails before touching network or creating local fallback files.
    let blank_email = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "support.submit",
        json!({ "kind": "bug", "message": "Microphone stopped", "email": "   " })
            .as_object()
            .unwrap(),
        None,
    )
    .await;
    assert!(blank_email.is_err());

    // Valid inputs still fail closed when hosted support is unconfigured in Community builds.
    let unconfigured = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "support.submit",
        json!({
            "kind": "bug",
            "message": "Microphone stopped working",
            "email": "user@example.com",
            "includeDiagnostics": true
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await;
    let err_msg = unconfigured.unwrap_err().to_string();
    assert!(
        err_msg.contains("not configured"),
        "expected unconfigured Community support error, got: {err_msg}"
    );
    if paths.logs_dir.exists() {
        let any_ticket = std::fs::read_dir(&paths.logs_dir)
            .unwrap()
            .flatten()
            .any(|e| e.file_name().to_string_lossy().starts_with("support_"));
        assert!(!any_ticket, "rejected support.submit must not write local ticket");
    }

    // selfEmails round-trips via settings.update, org.setSelf, and home.snapshot.
    let updated = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        json!({ "patch": { "selfEmails": ["Me@Example.com", "Alias@Corp.io"] } })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        updated["selfEmails"],
        json!(["alias@corp.io", "me@example.com"])
    );
    assert_eq!(updated["detectedSelfEmails"], json!([]));

    let toggled = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.setSelf",
        json!({ "email": "alias@corp.io", "isSelf": false })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(toggled["ok"], true);

    let snap = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(snap["selfEmails"], json!(["me@example.com"]));
}

#[tokio::test]
async fn folder_emoji_roundtrip_and_bridge_snapshots() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    // 1. Create folder with multi-grapheme input -> normalized to first emoji grapheme.
    let created = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.createFolder",
        json!({ "name": "Dev Team", "emoji": "👨‍💻 dev team" })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let folder_id = created["folderId"].as_str().unwrap().to_string();

    // 2. Rename without emoji keeps existing emoji; invalid non-empty string also preserves it.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.renameFolder",
        json!({ "folderId": folder_id, "name": "Engineering" })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.renameFolder",
        json!({ "folderId": folder_id, "name": "Engineering", "emoji": "not-an-emoji" })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();

    let snap = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    let folders = snap["folders"].as_array().unwrap();
    let eng = folders.iter().find(|f| f["id"] == folder_id).unwrap();
    assert_eq!(eng["name"], "Engineering");
    assert_eq!(eng["emoji"], "👨‍💻");
    assert_eq!(eng["origin"], "user");

    // 3. Create another folder with plain invalid emoji (omitted) and test Saved meeting savedFolders.
    let plain = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.createFolder",
        json!({ "name": "Plain", "emoji": "plain" })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let plain_id = plain["folderId"].as_str().unwrap().to_string();

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Saved);
        m.saved_meeting_id = Some("m-saved-emoji".to_string());
    }
    let today = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.today",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    let saved_folders = today["live"]["savedFolders"].as_array().unwrap();
    let saved_eng = saved_folders.iter().find(|f| f["id"] == folder_id).unwrap();
    let saved_plain = saved_folders.iter().find(|f| f["id"] == plain_id).unwrap();
    assert_eq!(saved_eng["emoji"], "👨‍💻");
    assert!(saved_plain.get("emoji").is_none());

    // 4. Rename updates valid emoji, then clears it on null and whitespace.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.renameFolder",
        json!({ "folderId": folder_id, "name": "Engineering", "emoji": "🚀" })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let snap2 = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        snap2["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == folder_id)
            .unwrap()["emoji"],
        "🚀"
    );

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "org.renameFolder",
        json!({ "folderId": folder_id, "name": "Engineering", "emoji": null })
            .as_object()
            .unwrap(),
        None,
    )
    .await
    .unwrap();
    let snap3 = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "home.snapshot",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    assert!(
        snap3["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == folder_id)
            .unwrap()
            .get("emoji")
            .is_none()
    );
}

#[tokio::test]
async fn dismissing_saved_or_error_meeting_does_not_suppress_active_call_prompt() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let det = resonant::meetings::DetectedMeetingApp {
        app_name: "Google Meet".to_string(),
        process_hint: "msedge".to_string(),
        window_title: "Meet - abc-defg-hij".to_string(),
        conferencing_url: Some("https://meet.google.com/abc-defg-hij".to_string()),
        can_start_room_mode: false,
    };
    let active_prompt = resonant::meetings::PromptIdentity::from_detected(&det, None, false);
    *state.last_detected_prompt_identity.lock().unwrap() = Some(active_prompt.clone());

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Saved);
        m.saved_meeting_id = Some("m-saved-dismiss".to_string());
    }
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.dismiss",
        &Map::new(),
        None,
    )
    .await
    .unwrap();

    // Dismissing the Saved card reset the saved meeting without suppressing the unrelated call prompt.
    assert_eq!(state.meeting.lock().unwrap().phase, None);
    let suppressed_after_saved = state
        .call_prompt_tracker
        .lock()
        .unwrap()
        .should_suppress_dismissed(&active_prompt, &|_| true, Utc::now());
    assert!(!suppressed_after_saved);

    // Dismissing while idle in detecting phase DOES record the dismissal for the displayed prompt.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.dismiss",
        &Map::new(),
        None,
    )
    .await
    .unwrap();
    let suppressed_after_prompt_dismiss = state
        .call_prompt_tracker
        .lock()
        .unwrap()
        .should_suppress_dismissed(&active_prompt, &|_| true, Utc::now());
    assert!(suppressed_after_prompt_dismiss);
}

#[tokio::test]
async fn meetings_update_detects_notes_conflict_and_allows_rebased_save() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut meeting = make_contract_meeting("m-conflict", "alice@example.com");
    meeting.user_notes = Some("Before call line.\nNotes recorded during continuation.".to_string());
    state.store.insert_meeting(&meeting).unwrap();

    // Stale save carrying pre-continuation expectedUserNotes must reject without overwriting.
    let conflict = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-conflict",
            "userNotes": "Before call line.\nUser pre-call draft.",
            "postMeetingNotes": "",
            "expectedUserNotes": "Before call line.",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(conflict["notesConflict"], json!(true));
    assert_eq!(
        conflict["latest"]["userNotes"],
        json!("Before call line.\nNotes recorded during continuation.")
    );
    let stored = state.store.get_meeting("m-conflict").unwrap().unwrap();
    assert_eq!(
        stored.user_notes.as_deref(),
        Some("Before call line.\nNotes recorded during continuation.")
    );

    // Retrying with the latest expected notes commits cleanly.
    let updated = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-conflict",
            "userNotes": "Before call line.\nNotes recorded during continuation.\n\nUser pre-call draft.",
            "postMeetingNotes": "",
            "expectedUserNotes": "Before call line.\nNotes recorded during continuation.",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert!(updated.get("notesConflict").is_none());
    assert_eq!(
        updated["userNotes"],
        json!("Before call line.\nNotes recorded during continuation.\n\nUser pre-call draft.")
    );

    // Background finalization must preserve concurrent personal edits saved onto the provisional row.
    let mut provisional = make_contract_meeting("m-finalize-preserve", "bob@example.com");
    provisional.title = "Provisional Call".to_string();
    provisional.user_notes = Some("Pre-stop note.".to_string());
    state.store.insert_meeting(&provisional).unwrap();

    let saved_during_processing = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-finalize-preserve",
            "customTitle": "Renamed During Processing",
            "userNotes": "Edited personal note during enhancement.",
            "postMeetingNotes": "Follow-up saved during enhancement.",
            "expectedUserNotes": "Pre-stop note.",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(saved_during_processing["title"], json!("Renamed During Processing"));

    let mut finalized = provisional;
    finalized.ended_at = Some("2026-12-01T10:15:00Z".to_string());
    finalized.summary = Some("Generated summary".to_string());
    finalized.enhanced_notes = Some("## Overview\nGenerated enhanced notes.".to_string());
    finalized.transcript_md = Some("**Speaker** (0:01)\nHello".to_string());

    let committed = state
        .store
        .upsert_meeting_preserving_user_edits(&finalized)
        .unwrap();
    assert_eq!(committed.title, "Renamed During Processing");
    assert_eq!(
        committed.user_notes.as_deref(),
        Some("Edited personal note during enhancement.")
    );
    assert_eq!(
        committed.post_meeting_notes.as_deref(),
        Some("Follow-up saved during enhancement.")
    );
    assert_eq!(committed.summary.as_deref(), Some("Generated summary"));
    assert_eq!(
        committed.enhanced_notes.as_deref(),
        Some("## Overview\nGenerated enhanced notes.")
    );
    assert_eq!(committed.transcript_md.as_deref(), Some("**Speaker** (0:01)\nHello"));

    // End-to-end live recording -> rename -> live notes -> initial stop -> retry -> finalization -> owner-aware action completion.
    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::recorder::MeetingPhase::Recording);
        m.session_id = Some("m-live-flow".to_string());
        m.title = Some("Initial Recording".to_string());
        m.started_at_iso = Some("2026-12-01T11:00:00Z".to_string());
        m.notes.clear();
    }
    state.persist_active_meeting_row();

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-live-flow",
            "customTitle": "Renamed Live Call",
            "expectedUserNotes": "",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    {
        let m = state.meeting.lock().unwrap();
        assert_eq!(m.title.as_deref(), Some("Renamed Live Call"));
    }

    let notes_res = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.notes",
        json!({
            "text": "Captured live notes before stop.",
            "session": "2026-12-01T11:00:00Z"
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(notes_res["ok"], json!(true));
    let persisted_notes = {
        let m = state.meeting.lock().unwrap();
        assert_eq!(m.notes, "Captured live notes before stop.");
        m.notes.clone()
    };
    assert_eq!(
        state
            .store
            .get_meeting("m-live-flow")
            .unwrap()
            .and_then(|r| r.user_notes),
        Some("Captured live notes before stop.".to_string())
    );

    // Initial stop (`prefer_incoming_user_notes = true`) retains live recorder notes AND SQLite's renamed title.
    let mut initial_provisional = make_contract_meeting("m-live-flow", "alice@example.com");
    initial_provisional.title = "Stale Recorder Title".to_string();
    initial_provisional.user_notes = if persisted_notes.is_empty() {
        None
    } else {
        Some(persisted_notes)
    };
    let after_initial_stop = state
        .store
        .upsert_provisional_meeting_preserving_user_edits(&initial_provisional, true)
        .unwrap();
    assert_eq!(after_initial_stop.title, "Renamed Live Call");
    assert_eq!(
        after_initial_stop.user_notes.as_deref(),
        Some("Captured live notes before stop.")
    );

    // Seed owner-specific pending action items onto the meeting, mark only Alice done, and edit title/notes post-stop.
    let mut with_actions = after_initial_stop;
    with_actions.action_items = vec![
        ActionItem {
            id: Some("old-alice".to_string()),
            text: "Send proposal".to_string(),
            owner: Some("Alice".to_string()),
            due: None,
            done: true,
            seconds: None,
        },
        ActionItem {
            id: Some("old-bob".to_string()),
            text: "Send proposal".to_string(),
            owner: Some("Bob".to_string()),
            due: None,
            done: false,
            seconds: None,
        },
    ];
    state.store.insert_meeting(&with_actions).unwrap();

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-live-flow",
            "customTitle": "Renamed After Stop",
            "userNotes": "Edited personal note before retry.",
            "postMeetingNotes": "Post note before retry.",
            "expectedUserNotes": "Captured live notes before stop.",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    // Retry provisional write (`prefer_incoming_user_notes = false`) must NOT restore stale retry payload title or notes.
    let mut stale_retry_provisional = make_contract_meeting("m-live-flow", "alice@example.com");
    stale_retry_provisional.title = "Initial Recording".to_string();
    stale_retry_provisional.user_notes = Some("Captured live notes before stop.".to_string());
    let after_retry = state
        .store
        .upsert_provisional_meeting_preserving_user_edits(&stale_retry_provisional, false)
        .unwrap();
    assert_eq!(after_retry.title, "Renamed After Stop");
    assert_eq!(
        after_retry.user_notes.as_deref(),
        Some("Edited personal note before retry.")
    );
    assert_eq!(
        after_retry.post_meeting_notes.as_deref(),
        Some("Post note before retry.")
    );
    let live_orig_path = state.paths.meeting_original_archive_file("m-live-flow").unwrap();
    assert!(
        !live_orig_path.exists(),
        ".original.md must not be created while meeting is still recording or processing"
    );

    // Background finalization with new action item IDs preserves ONLY Alice's completion and syncs Markdown checkbox.
    let mut finalized_live = make_contract_meeting("m-live-flow", "alice@example.com");
    finalized_live.title = "Initial Recording".to_string();
    finalized_live.ended_at = Some("2026-12-01T11:30:00Z".to_string());
    finalized_live.transcript_md =
        Some("**Alice** (0:05)\nPlease send proposal.\n**Bob** (0:10)\nWill do.".to_string());
    finalized_live.enhanced_notes = Some(
        "## Actions\n- [ ] Send proposal *(Alice)*\n- [ ] Send proposal *(Bob)*\n".to_string(),
    );
    finalized_live.action_items = vec![
        ActionItem {
            id: Some("new-alice".to_string()),
            text: "Send proposal".to_string(),
            owner: Some("Alice".to_string()),
            due: None,
            done: false,
            seconds: None,
        },
        ActionItem {
            id: Some("new-bob".to_string()),
            text: "Send proposal".to_string(),
            owner: Some("Bob".to_string()),
            due: None,
            done: false,
            seconds: None,
        },
    ];
    let committed_live = state
        .store
        .upsert_meeting_preserving_user_edits(&finalized_live)
        .unwrap();
    assert_eq!(committed_live.title, "Renamed After Stop");
    assert_eq!(
        committed_live.user_notes.as_deref(),
        Some("Edited personal note before retry.")
    );
    assert_eq!(
        committed_live.post_meeting_notes.as_deref(),
        Some("Post note before retry.")
    );
    assert!(committed_live.action_items[0].done);
    assert!(!committed_live.action_items[1].done);
    let md = committed_live.enhanced_notes.as_deref().unwrap();
    assert!(md.contains("- [x] Send proposal *(Alice)*"));
    assert!(md.contains("- [ ] Send proposal *(Bob)*"));

    // Toggling an action item or renaming a speaker preserves concurrent note updates atomically.
    let toggled_detail = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.toggleActionItem",
        json!({
            "id": "m-live-flow",
            "actionItemId": "new-bob",
            "text": "Send proposal",
            "owner": "Bob",
            "done": true
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        toggled_detail["userNotes"],
        json!("Edited personal note before retry.")
    );
    let renamed_speaker = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-live-flow",
            "speakerKey": "them",
            "label": "Alice Manager"
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(
        renamed_speaker["userNotes"],
        json!("Edited personal note before retry.")
    );
    assert_eq!(
        renamed_speaker["speakerAliases"]["them"],
        json!("Alice Manager")
    );

    // Stale action item ID after finalization still resolves the matching owner instead of toggling Alice's row.
    let stale_id_toggled = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.toggleActionItem",
        json!({
            "id": "m-live-flow",
            "actionItemId": "old-bob",
            "text": "Send proposal",
            "owner": "Bob",
            "done": false
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    let stale_items = stale_id_toggled["actionItems"].as_array().unwrap();
    assert_eq!(stale_items.len(), 2);
    assert_eq!(stale_items[0]["done"], json!(true));
    assert_eq!(stale_items[1]["done"], json!(false));

    let archived = state.archive.write_meeting(&committed_live).unwrap();
    assert!(archived.original_path.exists());
    let archived_orig = std::fs::read_to_string(&archived.original_path).unwrap();
    assert!(archived_orig.contains("Send proposal"));
}

#[test]
fn update_meeting_atomic_serializes_concurrent_sqlite_connections() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let store = DataStore::open(&paths.db_path).unwrap();
    let mut initial = make_contract_meeting("m-sqlite-lock", "alice@example.com");
    initial.user_notes = Some("initial".to_string());
    store.insert_meeting(&initial).unwrap();

    let ext_conn = rusqlite::Connection::open(&paths.db_path).unwrap();
    ext_conn
        .busy_timeout(std::time::Duration::from_secs(5))
        .unwrap();
    ext_conn
        .execute_batch("BEGIN IMMEDIATE; UPDATE meetings SET post_meeting_notes = 'from external tx' WHERE id = 'm-sqlite-lock';")
        .unwrap();

    let db_path = paths.db_path.clone();
    let (tx_started, rx_started) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let worker_store = DataStore::open(&db_path).unwrap();
        let _ = tx_started.send(());
        worker_store
            .update_meeting_atomic("m-sqlite-lock", None, None, |rec| {
                rec.user_notes = Some("updated atomically".to_string());
                Ok(())
            })
            .unwrap();
    });

    rx_started.recv().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(75));
    ext_conn.execute_batch("COMMIT;").unwrap();
    worker.join().unwrap();

    let final_rec = store.get_meeting("m-sqlite-lock").unwrap().unwrap();
    assert_eq!(final_rec.user_notes.as_deref(), Some("updated atomically"));
    assert_eq!(
        final_rec.post_meeting_notes.as_deref(),
        Some("from external tx")
    );
}

#[tokio::test]
async fn continuation_cleared_speaker_alias_is_not_resurrected_on_finalization() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut existing = make_contract_meeting("m-alias-clear", "alice@example.com");
    existing
        .speaker_aliases
        .insert("them".to_string(), "Alice".to_string());
    existing
        .speaker_aliases
        .insert("you".to_string(), "Moderator".to_string());
    state.store.insert_meeting(&existing).unwrap();

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-alias-clear",
            "speakerKey": "them",
            "label": "   "
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert!(state.cleared_speaker_alias_keys("m-alias-clear").contains("them"));

    // Finalization with a stale seed map still carrying `them: Alice` must keep `them` cleared.
    let mut generated = make_contract_meeting("m-alias-clear", "alice@example.com");
    generated
        .speaker_aliases
        .insert("them".to_string(), "Alice".to_string());
    generated
        .speaker_aliases
        .insert("you".to_string(), "Moderator".to_string());
    let cleared_keys = state.cleared_speaker_alias_keys("m-alias-clear");
    let committed = state
        .store
        .upsert_meeting_preserving_user_edits_with_cleared_aliases(&generated, &cleared_keys)
        .unwrap();
    assert!(!committed.speaker_aliases.contains_key("them"));
    assert_eq!(
        committed.speaker_aliases.get("you").map(String::as_str),
        Some("Moderator")
    );

    // Re-adding a non-empty label clears the tracked deletion key.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-alias-clear",
            "speakerKey": "them",
            "label": "Bob"
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();
    assert!(!state.cleared_speaker_alias_keys("m-alias-clear").contains("them"));
}

#[tokio::test]
async fn error_pending_retry_defers_archive_and_prepare_for_shutdown_preserves_post_error_edits() {
    use resonant::meetings::recorder::{MeetingPhase, PendingMeetingRetry};

    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut initial = make_contract_meeting("m-error-retry", "alice@example.com");
    initial.title = "Stale Title".to_string();
    initial.user_notes = Some("Before stop notes".to_string());
    initial
        .speaker_aliases
        .insert("them".to_string(), "Old Guest".to_string());
    initial.active_jsonl_path = None;
    initial.transcript_md = None;
    state.store.insert_meeting(&initial).unwrap();

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(MeetingPhase::Error);
        m.session_id = Some("m-error-retry".to_string());
        m.pending_retry = Some(PendingMeetingRetry {
            session_id: "m-error-retry".to_string(),
            title: "Stale Title".to_string(),
            app_name: Some("Zoom".to_string()),
            started_at: "2026-12-01T10:00:00Z".to_string(),
            ended_at: "2026-12-01T10:20:00Z".to_string(),
            duration_secs: 1200.0,
            user_notes: "Before stop notes".to_string(),
            bookmarks: Vec::new(),
            event_id: None,
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.0; 1600],
            wav_path: None,
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }

    assert!(state.should_defer_meeting_archive(&initial));

    let detail = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.detail",
        json!({ "id": "m-error-retry" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(detail["canContinue"], json!(false));

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-error-retry",
            "customTitle": "Edited After Error",
            "userNotes": "Edited notes after error",
            "postMeetingNotes": "Post note after error",
            "expectedUserNotes": "Before stop notes",
            "expectedPostMeetingNotes": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.toggleActionItem",
        json!({
            "id": "m-error-retry",
            "actionItemId": "err-act-1",
            "text": "Retry follow-up",
            "done": true
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-error-retry",
            "speakerKey": "them",
            "label": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    let orig_path = state
        .paths
        .meeting_original_archive_file("m-error-retry")
        .unwrap();
    assert!(
        !orig_path.exists(),
        ".original.md must stay deferred while pending_retry is active"
    );

    state.prepare_for_shutdown();

    let persisted = state.store.get_meeting("m-error-retry").unwrap().unwrap();
    assert_eq!(persisted.title, "Edited After Error");
    assert_eq!(
        persisted.user_notes.as_deref(),
        Some("Edited notes after error")
    );
    assert_eq!(
        persisted.post_meeting_notes.as_deref(),
        Some("Post note after error")
    );
    assert!(!persisted.speaker_aliases.contains_key("them"));
    assert_eq!(persisted.action_items.len(), 1);
    assert!(persisted.action_items[0].done);
    assert!(
        !orig_path.exists(),
        "shutdown flush of error retry with no transcript must not lock empty .original.md"
    );
}

#[tokio::test]
async fn continuation_error_retry_shutdown_preserves_prior_segment_and_post_error_edits() {
    use resonant::meetings::continuation::MeetingContinuationSeed;
    use resonant::meetings::recorder::{MeetingPhase, PendingMeetingRetry};

    fn write_test_stereo_wav(path: &std::path::Path, frames: usize, sample_val: i16) {
        let spec = hound::WavSpec {
            channels: 2,
            sample_rate: 16_000,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        let mut writer = hound::WavWriter::create(path, spec).unwrap();
        for _ in 0..frames {
            writer.write_sample(sample_val).unwrap();
            writer.write_sample(sample_val).unwrap();
        }
        writer.finalize().unwrap();
    }

    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let prior_wav_path = tmp.path().join("prior-segment.wav");
    write_test_stereo_wav(&prior_wav_path, 1_600, 100);
    let seg2_wav_path = tmp.path().join("seg2-segment.wav");
    write_test_stereo_wav(&seg2_wav_path, 3_200, 200);

    let mut prior = make_contract_meeting("m-cont-retry", "alice@example.com");
    prior.title = "Prior Part 1".to_string();
    prior.duration_seconds = 600.0;
    prior.word_count = 5;
    prior.summary = Some("Part 1 summary".to_string());
    prior.enhanced_notes = Some("## Part 1\nKey decisions".to_string());
    prior.user_notes = Some("Part 1 notes".to_string());
    prior.post_meeting_notes = Some("Part 1 post note".to_string());
    prior.transcript_md = Some("**Alice** (0:05)\nPrior segment words here.".to_string());
    prior.refined_transcript_md =
        Some("**Alice** (0:05)\nPrior refined segment words here.".to_string());
    prior
        .speaker_aliases
        .insert("them".to_string(), "Alice".to_string());
    prior
        .speaker_aliases
        .insert("you".to_string(), "Host".to_string());
    prior.has_audio = true;
    prior.audio_path = Some(prior_wav_path.to_string_lossy().to_string());
    state.store.insert_meeting(&prior).unwrap();

    let seed = MeetingContinuationSeed::from_record(&prior);

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(MeetingPhase::Error);
        m.session_id = Some("m-cont-retry".to_string());
        m.pending_retry = Some(PendingMeetingRetry {
            session_id: "m-cont-retry".to_string(),
            title: "Prior Part 1".to_string(),
            app_name: Some("Zoom".to_string()),
            started_at: "2026-12-01T10:30:00Z".to_string(),
            ended_at: "2026-12-01T10:45:00Z".to_string(),
            duration_secs: 120.0,
            user_notes: "Part 1 notes".to_string(),
            bookmarks: Vec::new(),
            event_id: None,
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: Some(seed.clone()),
            mixed_16k: vec![0.0; 1600],
            wav_path: Some(seg2_wav_path.clone()),
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }

    // Provisional retry upsert must honor cleared speaker aliases instead of resurrecting from seed.
    state.record_speaker_alias_edit("m-cont-retry", "them", true);
    let _ = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-cont-retry",
            "speakerKey": "them",
            "label": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    let mut provisional_retry = make_contract_meeting("m-cont-retry", "alice@example.com");
    provisional_retry.speaker_aliases = seed.prior_speaker_aliases.clone();
    provisional_retry.user_notes = Some("Part 1 notes".to_string());
    let cleared_set = state.cleared_speaker_alias_keys("m-cont-retry");
    let after_provisional = state
        .store
        .upsert_provisional_meeting_preserving_user_edits_with_cleared_aliases(
            &provisional_retry,
            false,
            &cleared_set,
        )
        .unwrap();
    assert!(!after_provisional.speaker_aliases.contains_key("them"));
    assert_eq!(
        after_provisional.speaker_aliases.get("you").map(String::as_str),
        Some("Host")
    );

    // Edit title & notes while Error/pending_retry is active, then quit cleanly.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-cont-retry",
            "customTitle": "Renamed Continuation Retry",
            "userNotes": "Updated notes after continuation error",
            "expectedUserNotes": "Part 1 notes",
            "expectedPostMeetingNotes": "Part 1 post note"
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    state.prepare_for_shutdown();

    let persisted = state.store.get_meeting("m-cont-retry").unwrap().unwrap();
    assert_eq!(persisted.title, "Renamed Continuation Retry");
    assert_eq!(
        persisted.user_notes.as_deref(),
        Some("Updated notes after continuation error")
    );
    assert_eq!(
        persisted.post_meeting_notes.as_deref(),
        Some("Part 1 post note")
    );
    assert_eq!(persisted.summary.as_deref(), Some("Part 1 summary"));
    assert_eq!(
        persisted.enhanced_notes.as_deref(),
        Some("## Part 1\nKey decisions")
    );
    assert_eq!(
        persisted.refined_transcript_md.as_deref(),
        Some("**Alice** (0:05)\nPrior refined segment words here.")
    );
    assert!(persisted
        .transcript_md
        .as_deref()
        .is_some_and(|t| t.contains("Prior segment words here.")));
    assert_eq!(
        persisted.audio_path.as_deref(),
        Some(prior_wav_path.to_string_lossy().as_ref())
    );
    assert!(persisted.has_audio);
    let merged_reader = hound::WavReader::open(&prior_wav_path).unwrap();
    assert_eq!(
        merged_reader.duration(),
        4_800,
        "shutdown retry flush must merge prior (1600) + segment 2 (3200) WAV frames"
    );
    assert!(!seg2_wav_path.exists());
    assert!((persisted.duration_seconds - 720.0).abs() < 0.01);
    assert!(!persisted.speaker_aliases.contains_key("them"));
    assert_eq!(
        persisted.speaker_aliases.get("you").map(String::as_str),
        Some("Host")
    );
}

#[tokio::test]
async fn regenerate_notes_rejects_overlap_during_finalization_and_preserves_marker() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut rec = make_contract_meeting("m-regen-overlap", "alice@example.com");
    rec.transcript_md = Some("**Alice** (0:05)\nPrior continuation transcript.".to_string());
    rec.active_jsonl_path = None;
    state.store.insert_meeting(&rec).unwrap();

    {
        let mut set = state.enhancing_meeting_ids.lock().unwrap();
        set.insert("m-regen-overlap".to_string());
    }

    let err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.regenerateNotes",
        json!({ "id": "m-regen-overlap" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap_err();
    assert!(err.message.contains("processing") || err.message.contains("generated"));
    assert!(
        state
            .enhancing_meeting_ids
            .lock()
            .unwrap()
            .contains("m-regen-overlap"),
        "Rejected overlap must leave finalization's enhancing marker intact"
    );
    let orig_path = state
        .paths
        .meeting_original_archive_file("m-regen-overlap")
        .unwrap();
    assert!(
        !orig_path.exists(),
        "Rejected overlap must not write an immutable archive before finalization completes"
    );
}

#[tokio::test]
async fn db_transaction_keeps_cleared_speaker_alias_authoritative_without_pre_snapshot() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut existing = make_contract_meeting("m-alias-race", "alice@example.com");
    existing
        .speaker_aliases
        .insert("them".to_string(), "Alice".to_string());
    existing
        .speaker_aliases
        .insert("you".to_string(), "Moderator".to_string());
    state.store.insert_meeting(&existing).unwrap();

    // Finalization takes an earlier snapshot with stale aliases and zero cleared keys.
    let stale_generated = existing.clone();

    // User clears `them` via renameSpeaker before finalization commits its DB transaction.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.renameSpeaker",
        json!({
            "id": "m-alias-race",
            "speakerKey": "them",
            "label": ""
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    // Even calling the bare upsert without pre-snapshotted `cleared_alias_keys` must NOT resurrect `them`.
    let committed = state
        .store
        .upsert_meeting_preserving_user_edits(&stale_generated)
        .unwrap();
    assert!(!committed.speaker_aliases.contains_key("them"));
    assert_eq!(
        committed.speaker_aliases.get("you").map(String::as_str),
        Some("Moderator")
    );
}

#[tokio::test]
async fn continuation_and_regeneration_enforce_atomic_mutual_exclusion() {
    use resonant::meetings::recorder::MeetingPhase;

    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut rec = make_contract_meeting("m-cont-regen-race", "alice@example.com");
    rec.transcript_md = Some("**Alice** (0:05)\nPrior segment.".to_string());
    rec.summary = Some("Old summary before regen".to_string());
    rec.enhanced_notes = Some("## Old Notes".to_string());
    rec.active_jsonl_path = None;
    state.store.insert_meeting(&rec).unwrap();

    // Case 1: Seed is checked while idle, then regeneration claims `enhancing_meeting_ids`
    // before `claim_continued_session_slot` acquires the locks. Continuation must abort cleanly.
    let _stale_precheck = state.build_continuation_seed("m-cont-regen-race").unwrap();
    {
        let mut set = state.enhancing_meeting_ids.lock().unwrap();
        set.insert("m-cont-regen-race".to_string());
    }
    let err = state
        .claim_continued_session_slot("m-cont-regen-race", None, None, false, None, None)
        .unwrap_err();
    assert!(err.to_string().contains("finalizing or regenerating"));
    {
        let m = state.meeting.lock().unwrap();
        assert!(m.phase.is_none());
        assert!(m.session_id.is_none());
    }

    // Case 2: Regeneration finishes after precheck and commits new summary/enhanced_notes/template_id,
    // releasing `enhancing_meeting_ids`. `claim_continued_session_slot` must reload the fresh seed.
    state
        .store
        .update_meeting_atomic("m-cont-regen-race", None, None, |r| {
            r.summary = Some("Freshly regenerated summary".to_string());
            r.enhanced_notes = Some("## Regenerated Decisions".to_string());
            r.template_id = Some("executive".to_string());
            Ok(())
        })
        .unwrap();
    {
        let mut set = state.enhancing_meeting_ids.lock().unwrap();
        set.remove("m-cont-regen-race");
    }
    let claimed = state
        .claim_continued_session_slot("m-cont-regen-race", None, None, false, None, None)
        .unwrap();
    assert!(claimed.is_some());
    {
        let m = state.meeting.lock().unwrap();
        assert_eq!(m.phase, Some(MeetingPhase::Starting));
        assert_eq!(m.session_id.as_deref(), Some("m-cont-regen-race"));
        let seed_loaded = m.continuation_seed.as_ref().unwrap();
        assert_eq!(seed_loaded.prior_summary.as_deref(), Some("Freshly regenerated summary"));
        assert_eq!(seed_loaded.prior_enhanced_notes.as_deref(), Some("## Regenerated Decisions"));
        assert_eq!(seed_loaded.prior_template_id.as_deref(), Some("executive"));
    }

    // Case 3: While continuation holds Starting phase, `meetings.regenerateNotes` must reject
    // before inserting into `enhancing_meeting_ids`.
    let regen_err = dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.regenerateNotes",
        json!({ "id": "m-cont-regen-race" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap_err();
    assert!(regen_err.message.contains("recording or processing"));
    assert!(
        !state
            .enhancing_meeting_ids
            .lock()
            .unwrap()
            .contains("m-cont-regen-race"),
        "Rejected regeneration must not leak an enhancing marker"
    );
}

#[tokio::test]
async fn late_edit_deferred_during_processing_is_reconciled_to_archive_when_ready() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let mut rec = make_contract_meeting("m-late-archive", "alice@example.com");
    rec.title = "Initial Archived Title".to_string();
    rec.user_notes = Some("Initial note".to_string());
    rec.transcript_md = Some("**Alice** (0:05)\nTranscript body.".to_string());
    rec.active_jsonl_path = None;
    state.store.insert_meeting(&rec).unwrap();
    state.archive.write_meeting(&rec).unwrap();

    // Hold enhancement marker as if finalization/regeneration has just committed SQLite
    // and is about to release ownership.
    {
        let mut set = state.enhancing_meeting_ids.lock().unwrap();
        set.insert("m-late-archive".to_string());
    }

    // Late edit hits SQLite while archive write is deferred.
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.update",
        json!({
            "id": "m-late-archive",
            "customTitle": "Late Intervening Title",
            "userNotes": "Late intervening note"
        })
        .as_object()
        .unwrap(),
        None,
    )
    .await
    .unwrap();

    let md_path = state.paths.meeting_archive_file("m-late-archive").unwrap();
    let before_reconcile = std::fs::read_to_string(&md_path).unwrap();
    assert!(before_reconcile.contains("Initial Archived Title"));
    assert!(!before_reconcile.contains("Late Intervening Title"));

    // Release processing lock and reconcile: Markdown archive must now receive the late edits.
    {
        let mut set = state.enhancing_meeting_ids.lock().unwrap();
        set.remove("m-late-archive");
    }
    state.sync_meeting_archive_if_ready("m-late-archive");

    let after_reconcile = std::fs::read_to_string(&md_path).unwrap();
    assert!(after_reconcile.contains("Late Intervening Title"));
    assert!(after_reconcile.contains("Late intervening note"));
}

#[tokio::test]
async fn dismissing_error_meeting_closes_companion_and_suppresses_reprompt() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let det = resonant::meetings::DetectedMeetingApp {
        app_name: "Google Meet".to_string(),
        process_hint: "msedge".to_string(),
        window_title: "Meet - abc-defg-hij".to_string(),
        conferencing_url: Some("https://meet.google.com/abc-defg-hij".to_string()),
        can_start_room_mode: false,
    };
    let active_prompt = resonant::meetings::PromptIdentity::from_detected(&det, None, false);
    *state.last_detected_prompt_identity.lock().unwrap() = Some(active_prompt.clone());

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.app_name = Some("Google Meet".to_string());
        m.title = Some("Meet - abc-defg-hij".to_string());
        m.detect_url = Some("https://meet.google.com/abc-defg-hij".to_string());
        m.error_message = Some("Microphone isn't responding".to_string());
    }
    state.companion.lock().unwrap().set_mode("detect");

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.dismiss",
        &Map::new(),
        None,
    )
    .await
    .unwrap();

    assert_eq!(state.meeting.lock().unwrap().phase, None);
    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Closed
    );
    let suppressed = state
        .call_prompt_tracker
        .lock()
        .unwrap()
        .should_suppress_dismissed(&active_prompt, &|_| true, Utc::now());
    assert!(suppressed);
}

#[tokio::test]
async fn calendar_dismissal_preserves_unrelated_error_and_retry_audio() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let ev_a = resonant::meetings::CalendarEvent {
        id: "ev-calendar-a".to_string(),
        title: "Design Review".to_string(),
        start: Utc::now().to_rfc3339(),
        end: (Utc::now() + chrono::Duration::minutes(30)).to_rfc3339(),
        url: None,
        organizer: None,
        location: None,
        calendar_name: None,
        attendees: 0,
        attendee_names: Vec::new(),
    };
    let ev_b = resonant::meetings::CalendarEvent {
        id: "ev-recording-b".to_string(),
        title: "Zoom Call".to_string(),
        ..ev_a.clone()
    };
    let zoom_det = resonant::meetings::DetectedMeetingApp {
        app_name: "Zoom".to_string(),
        process_hint: "Zoom.exe".to_string(),
        window_title: "Zoom Call".to_string(),
        conferencing_url: None,
        can_start_room_mode: false,
    };
    let prompt_a = resonant::meetings::PromptIdentity::calendar_only(&ev_a);
    let prompt_b = resonant::meetings::PromptIdentity::from_detected(&zoom_det, Some(&ev_b), false);

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.app_name = Some("Zoom".to_string());
        m.title = Some("Zoom Call".to_string());
        m.event_id = Some("ev-recording-b".to_string());
        m.error_message = Some("Transcription failed".to_string());
        m.pending_retry = Some(resonant::meetings::PendingMeetingRetry {
            session_id: "sess-b".to_string(),
            title: "Zoom Call".to_string(),
            app_name: Some("Zoom".to_string()),
            started_at: Utc::now().to_rfc3339(),
            ended_at: Utc::now().to_rfc3339(),
            duration_secs: 0.1,
            user_notes: String::new(),
            bookmarks: Vec::new(),
            event_id: Some("ev-recording-b".to_string()),
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.25; 1600],
            wav_path: None,
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "meetings.dismiss",
        json!({ "eventId": "ev-calendar-a" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();

    {
        let m = state.meeting.lock().unwrap();
        assert_eq!(m.phase, Some(resonant::meetings::MeetingPhase::Error));
        assert_eq!(
            m.pending_retry.as_ref().map(|r| r.mixed_16k.len()),
            Some(1600)
        );
    }
    let mut tracker = state.call_prompt_tracker.lock().unwrap();
    assert!(tracker.should_suppress_dismissed(&prompt_a, &|_| true, Utc::now()));
    assert!(!tracker.should_suppress_dismissed(&prompt_b, &|_| true, Utc::now()));
}

#[tokio::test]
async fn transcription_retry_does_not_record_manual_dismissal() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let det = resonant::meetings::DetectedMeetingApp {
        app_name: "Google Meet".to_string(),
        process_hint: "msedge.exe".to_string(),
        window_title: "Meet - retry-test".to_string(),
        conferencing_url: Some("https://meet.google.com/abc-defg-hij".to_string()),
        can_start_room_mode: false,
    };
    let prompt_id = resonant::meetings::PromptIdentity::from_detected(&det, None, false);

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.app_name = Some("Google Meet".to_string());
        m.title = Some("Meet - retry-test".to_string());
        m.detect_url = Some("https://meet.google.com/abc-defg-hij".to_string());
        m.error_message = Some("Transcription failed".to_string());
        m.pending_retry = Some(resonant::meetings::PendingMeetingRetry {
            session_id: "sess-retry".to_string(),
            title: "Meet - retry-test".to_string(),
            app_name: Some("Google Meet".to_string()),
            started_at: Utc::now().to_rfc3339(),
            ended_at: Utc::now().to_rfc3339(),
            duration_secs: 0.01,
            user_notes: String::new(),
            bookmarks: Vec::new(),
            event_id: None,
            detect_url: Some("https://meet.google.com/abc-defg-hij".to_string()),
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.0; 160],
            wav_path: None,
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.keepRecording",
        &Map::new(),
        None,
    )
    .await
    .unwrap();

    let suppressed = state
        .call_prompt_tracker
        .lock()
        .unwrap()
        .should_suppress_dismissed(&prompt_id, &|_| true, Utc::now());
    assert!(!suppressed);
}

#[tokio::test]
async fn same_event_calendar_dismissal_preserves_retryable_error_audio() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let ev_same = resonant::meetings::CalendarEvent {
        id: "ev-same-1".to_string(),
        title: "Design Review".to_string(),
        start: Utc::now().to_rfc3339(),
        end: (Utc::now() + chrono::Duration::minutes(30)).to_rfc3339(),
        url: None,
        organizer: None,
        location: None,
        calendar_name: None,
        attendees: 0,
        attendee_names: Vec::new(),
    };
    let prompt_same = resonant::meetings::PromptIdentity::calendar_only(&ev_same);

    {
        let mut m = state.meeting.lock().unwrap();
        m.phase = Some(resonant::meetings::MeetingPhase::Error);
        m.app_name = Some("Zoom".to_string());
        m.title = Some("Design Review".to_string());
        m.event_id = Some("ev-same-1".to_string());
        m.error_message = Some("Transcription failed".to_string());
        m.pending_retry = Some(resonant::meetings::PendingMeetingRetry {
            session_id: "sess-same".to_string(),
            title: "Design Review".to_string(),
            app_name: Some("Zoom".to_string()),
            started_at: Utc::now().to_rfc3339(),
            ended_at: Utc::now().to_rfc3339(),
            duration_secs: 0.1,
            user_notes: String::new(),
            bookmarks: Vec::new(),
            event_id: Some("ev-same-1".to_string()),
            detect_url: None,
            scheduled_start: None,
            scheduled_end: None,
            organizer: None,
            calendar_name: None,
            location: None,
            people: Vec::new(),
            continuation_seed: None,
            mixed_16k: vec![0.5; 1600],
            wav_path: None,
            screen_scenes: Vec::new(),
            captured_prompt_identity: None,
        });
    }
    state.companion.lock().unwrap().set_mode("detect");

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.dismiss",
        json!({ "eventId": "ev-same-1" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();

    {
        let m = state.meeting.lock().unwrap();
        assert_eq!(m.phase, Some(resonant::meetings::MeetingPhase::Error));
        assert_eq!(
            m.pending_retry.as_ref().map(|r| r.mixed_16k.len()),
            Some(1600)
        );
    }
    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Detect
    );
    assert!(state
        .call_prompt_tracker
        .lock()
        .unwrap()
        .should_suppress_dismissed(&prompt_same, &|_| true, Utc::now()));
}

#[tokio::test]
async fn stale_companion_calendar_dismissal_does_not_close_newer_detected_prompt() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    let meet_b = resonant::meetings::DetectedMeetingApp {
        app_name: "Google Meet".to_string(),
        process_hint: "msedge.exe".to_string(),
        window_title: "Meet - xyz-uvwx-rst - Microsoft Edge".to_string(),
        conferencing_url: Some("https://meet.google.com/xyz-uvwx-rst".to_string()),
        can_start_room_mode: false,
    };
    let meet_b_prompt = resonant::meetings::PromptIdentity::from_detected(&meet_b, None, false);
    *state.displayed_prompt_identity.lock().unwrap() = Some(meet_b_prompt);
    state.companion.lock().unwrap().set_mode("detect");

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "meetings.dismiss",
        json!({ "eventId": "ev-cal-a" }).as_object().unwrap(),
        None,
    )
    .await
    .unwrap();

    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Detect
    );
    assert_eq!(
        state
            .displayed_prompt_identity
            .lock()
            .unwrap()
            .as_ref()
            .and_then(|id| id.url_key.as_deref()),
        Some("url::https://meet.google.com/xyz-uvwx-rst")
    );
}

#[tokio::test]
async fn bridge_companion_mode_rejects_stale_detect_during_active_recording_for_both_styles() {
    let tmp = TempDir::new().unwrap();
    let paths = AppPaths::from_root(tmp.path());
    let state = AppState::new(paths, tokio::runtime::Handle::current()).unwrap();

    // 1. screenEdge recording keeps Dock and rejects stale Detect.
    state
        .settings
        .update(|s| {
            s.meeting_recording_enabled = true;
            s.meeting_join_prompt_enabled = true;
            s.labs_all_indicators_enabled = false;
            s.meeting_auto_open_floating_notes = false;
        })
        .unwrap();
    {
        let mut m = state.meeting.lock().unwrap();
        m.session_id = Some("m-bridge-detect-edge".to_string());
        m.start_generation = 1;
        m.phase = Some(resonant::meetings::MeetingPhase::Recording);
        m.cancel_requested = false;
    }
    state.companion.lock().unwrap().set_mode("dock");
    state.displayed_prompt_identity.lock().unwrap().take();

    let current_gen = Some(state.current_generation());
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "companion.mode",
        json!({ "mode": "detect" }).as_object().unwrap(),
        current_gen,
    )
    .await
    .unwrap();

    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Dock
    );
    assert!(state.displayed_prompt_identity.lock().unwrap().is_none());

    // 2. bottomPill recording keeps Closed and rejects stale Detect.
    state
        .settings
        .update(|s| {
            s.meeting_recording_enabled = true;
            s.meeting_join_prompt_enabled = true;
            s.labs_all_indicators_enabled = true;
            s.meeting_indicator_style = "bottomPill".to_string();
            s.meeting_auto_open_floating_notes = false;
        })
        .unwrap();
    state.companion.lock().unwrap().set_mode("closed");

    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "companion.mode",
        json!({ "mode": "detect" }).as_object().unwrap(),
        current_gen,
    )
    .await
    .unwrap();

    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Closed
    );
    assert!(state.displayed_prompt_identity.lock().unwrap().is_none());

    // 3. Idle recorder rejects Detect while recording is disabled.
    state.meeting.lock().unwrap().reset_to_idle();
    state
        .settings
        .update(|s| {
            s.meeting_recording_enabled = false;
        })
        .unwrap();
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "companion.mode",
        json!({ "mode": "detect" }).as_object().unwrap(),
        current_gen,
    )
    .await
    .unwrap();
    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Closed
    );

    // 4. Idle recorder accepts Detect when recording and join prompts are enabled.
    state
        .settings
        .update(|s| {
            s.meeting_recording_enabled = true;
            s.meeting_join_prompt_enabled = true;
        })
        .unwrap();
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Companion,
        "companion.mode",
        json!({ "mode": "detect" }).as_object().unwrap(),
        current_gen,
    )
    .await
    .unwrap();

    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Detect
    );

    // 5. Disabling meetingRecordingEnabled via settings.update closes open Detect
    // and clears displayed_prompt_identity.
    let det = resonant::meetings::DetectedMeetingApp {
        app_name: "Google Meet".to_string(),
        process_hint: "msedge.exe".to_string(),
        window_title: "Meet - abc-defg-hij - Microsoft Edge".to_string(),
        conferencing_url: None,
        can_start_room_mode: false,
    };
    *state.displayed_prompt_identity.lock().unwrap() =
        Some(resonant::meetings::PromptIdentity::from_detected(&det, None, false));
    dispatch_bridge_rpc(
        Arc::clone(&state),
        Surface::Main,
        "settings.update",
        json!({ "patch": { "meetingRecordingEnabled": false } })
            .as_object()
            .unwrap(),
        current_gen,
    )
    .await
    .unwrap();

    assert_eq!(
        state.companion.lock().unwrap().mode,
        resonant::meetings::CompanionMode::Closed
    );
    assert!(state.displayed_prompt_identity.lock().unwrap().is_none());
}
