use chrono::{DateTime, Duration, Local, NaiveDate, NaiveTime, TimeZone, Utc};
use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceToolSpec {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceToolCallResult {
    pub tool_name: String,
    pub is_error: bool,
    pub error_message: Option<String>,
    pub payload: Value,
}

pub enum WorkspaceTools {}

impl WorkspaceTools {
    pub fn all_tools() -> Vec<WorkspaceToolSpec> {
        let from_prop = json!({
            "type": "string",
            "description": "Start of date range. Accepts YYYY-MM-DD, ISO8601, or relative: 'today', 'yesterday', '3d', '2w', '1m'. Overrides 'days' when set."
        });
        let to_prop = json!({
            "type": "string",
            "description": "End of date range (same formats as 'from'). Defaults to now."
        });

        let list_schema = |extra: Vec<(&str, Value)>, default_days: i64, default_limit: i64, limit_desc: &str| {
            let mut props = serde_json::Map::new();
            props.insert("days".into(), json!({"type": "integer", "description": format!("Look back N days. Defaults to {default_days}. Ignored if 'from' is set.")}));
            props.insert("from".into(), from_prop.clone());
            props.insert("to".into(), to_prop.clone());
            props.insert("limit".into(), json!({"type": "integer", "description": format!("{limit_desc} Defaults to {default_limit}.") }));
            for (k, v) in extra {
                props.insert(k.to_string(), v);
            }
            json!({ "type": "object", "properties": props })
        };

        vec![
            WorkspaceToolSpec {
                name: "search".into(),
                description: "Search across all dictations, memos, meetings, and journals. Supports multi-word queries (all terms must match), quoted phrases, and relevance ranking.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "query": { "type": "string", "description": "Search query. Multiple words use AND logic. Use quotes for exact phrases." },
                        "type": { "type": "string", "enum": ["dictation", "memo", "meeting", "ambient", "journal"] },
                        "app": { "type": "string" },
                        "days": { "type": "integer" },
                        "from": from_prop,
                        "to": to_prop,
                        "limit": { "type": "integer" }
                    },
                    "required": ["query"]
                }),
            },
            WorkspaceToolSpec {
                name: "recent_activity".into(),
                description: "Get recent dictations, memos, and meetings, grouped chronologically with app context.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "hours": { "type": "integer" },
                        "from": from_prop,
                        "to": to_prop,
                        "limit": { "type": "integer" }
                    }
                }),
            },
            WorkspaceToolSpec {
                name: "get_meeting".into(),
                description: "Get a specific meeting's full transcript and notes by ID or exact title.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "description": "Meeting UUID" },
                        "title": { "type": "string", "description": "Meeting title. Exact match, case-insensitive." }
                    }
                }),
            },
            WorkspaceToolSpec {
                name: "save_meeting_refinement".into(),
                description: "Save a refined meeting transcript (and optional updated summary or speaker aliases) while keeping the original transcript untouched.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "id": { "type": "string" },
                        "refined_transcript": { "type": "string" },
                        "summary": { "type": "string" },
                        "speaker_aliases": { "type": "object" },
                        "model": { "type": "string" }
                    },
                    "required": ["id", "refined_transcript"]
                }),
            },
            WorkspaceToolSpec {
                name: "get_journal".into(),
                description: "Get the journal summary for a specific date, including activity blocks and accomplishments.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "date": { "type": "string" } }
                }),
            },
            WorkspaceToolSpec {
                name: "list_meetings".into(),
                description: "List recent meetings with metadata (date, duration, app, organizer, participants).".into(),
                input_schema: list_schema(vec![
                    ("organizer", json!({"type": "string"})),
                    ("attendee", json!({"type": "string"})),
                ], 7, 20, "Maximum meetings to return."),
            },
            WorkspaceToolSpec {
                name: "list_dictations".into(),
                description: "List recent dictations with full app/window context.".into(),
                input_schema: list_schema(vec![
                    ("app", json!({"type": "string"})),
                ], 7, 50, "Maximum dictations to return."),
            },
            WorkspaceToolSpec {
                name: "get_dictation".into(),
                description: "Get a specific dictation by ID.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "id": { "type": "string" } },
                    "required": ["id"]
                }),
            },
            WorkspaceToolSpec {
                name: "list_memos".into(),
                description: "List recent voice memos with titles and summaries.".into(),
                input_schema: list_schema(vec![], 30, 50, "Maximum memos to return."),
            },
            WorkspaceToolSpec {
                name: "get_memo".into(),
                description: "Get a specific memo by ID.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "id": { "type": "string" } },
                    "required": ["id"]
                }),
            },
            WorkspaceToolSpec {
                name: "ambient_timeline".into(),
                description: "Get a timeline of screen activity from ambient context capture.".into(),
                input_schema: list_schema(vec![
                    ("app", json!({"type": "string"})),
                    ("url_host", json!({"type": "string"})),
                ], 1, 100, "Maximum snapshots to return."),
            },
            WorkspaceToolSpec {
                name: "ambient_app_usage".into(),
                description: "Get aggregated app usage statistics from ambient context.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "days": { "type": "integer" },
                        "from": from_prop,
                        "to": to_prop
                    }
                }),
            },
            WorkspaceToolSpec {
                name: "ambient_search".into(),
                description: "Search ambient context snapshots by keyword.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "query": { "type": "string" },
                        "days": { "type": "integer" },
                        "from": from_prop,
                        "to": to_prop,
                        "app": { "type": "string" },
                        "url_host": { "type": "string" },
                        "window_substring": { "type": "string" },
                        "limit": { "type": "integer" }
                    },
                    "required": ["query"]
                }),
            },
            WorkspaceToolSpec {
                name: "list_apps".into(),
                description: "List apps seen in ambient context with total dwell time and switch counts.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "days": { "type": "integer" },
                        "from": from_prop,
                        "to": to_prop
                    }
                }),
            },
            WorkspaceToolSpec {
                name: "list_journals".into(),
                description: "List recent journal entries.".into(),
                input_schema: list_schema(vec![], 7, 30, "Maximum journal entries to return."),
            },
            WorkspaceToolSpec {
                name: "get_ambient_snapshot".into(),
                description: "Get the single most recent ambient context snapshot.".into(),
                input_schema: json!({ "type": "object", "properties": {} }),
            },
            WorkspaceToolSpec {
                name: "get_personalization_memory".into(),
                description: "Read-only access to the user's locally learned personalization memory. Disabled while HIPAA Mode is enabled.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "app": { "type": "string" },
                        "surface": { "type": "string" },
                        "include_suppressed": { "type": "boolean" },
                        "limit": { "type": "integer" }
                    }
                }),
            },
            WorkspaceToolSpec {
                name: "type_text".into(),
                description: "Type text into the user's currently active application using Resonant's text delivery system.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "text": { "type": "string" },
                        "app_hint": { "type": "string" }
                    },
                    "required": ["text"]
                }),
            },
            WorkspaceToolSpec {
                name: "open_url".into(),
                description: "Open a URL in the user's default browser.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "url": { "type": "string" } },
                    "required": ["url"]
                }),
            },
            WorkspaceToolSpec {
                name: "open_app".into(),
                description: "Open or switch to an application by name.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "name": { "type": "string" } },
                    "required": ["name"]
                }),
            },
            WorkspaceToolSpec {
                name: "notify_user".into(),
                description: "Show a notification to the user via Resonant's overlay.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "message": { "type": "string" },
                        "speak": { "type": "boolean" }
                    },
                    "required": ["message"]
                }),
            },
            WorkspaceToolSpec {
                name: "record_notification_hint".into(),
                description: "Record a recent app notification hint for context resolution.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "app_name": { "type": "string" },
                        "bundle_id": { "type": "string" },
                        "title": { "type": "string" },
                        "body": { "type": "string" },
                        "url": { "type": "string" },
                        "received_at": { "type": "string" }
                    },
                    "required": ["app_name"]
                }),
            },
            WorkspaceToolSpec {
                name: "run_command".into(),
                description: "Execute a voice command through Resonant's Dispatch system.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "command": { "type": "string" } },
                    "required": ["command"]
                }),
            },
            WorkspaceToolSpec {
                name: "dispatch_capabilities".into(),
                description: "Describe what Dispatch can do locally per app/operation.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": { "app": { "type": "string" } }
                }),
            },
            WorkspaceToolSpec {
                name: "dispatch_test_run".into(),
                description: "Run a Dispatch dry-run scenario.".into(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "command": { "type": "string" },
                        "execute": { "type": "boolean" }
                    },
                    "required": ["command"]
                }),
            },
        ]
    }

    pub fn handle(
        tool: &str,
        args: &serde_json::Map<String, Value>,
        db_path: &Path,
        archive_dir: Option<&Path>,
        hipaa_mode: bool,
    ) -> WorkspaceToolCallResult {
        Self::handle_with_settings(tool, args, db_path, archive_dir, None, hipaa_mode)
    }

    pub fn handle_with_settings(
        tool: &str,
        args: &serde_json::Map<String, Value>,
        db_path: &Path,
        archive_dir: Option<&Path>,
        settings_path: Option<&Path>,
        hipaa_mode: bool,
    ) -> WorkspaceToolCallResult {
        let err = |msg: String| WorkspaceToolCallResult {
            tool_name: tool.to_string(),
            is_error: true,
            error_message: Some(msg.clone()),
            payload: json!({ "error": msg }),
        };
        let ok = |payload: Value| WorkspaceToolCallResult {
            tool_name: tool.to_string(),
            is_error: false,
            error_message: None,
            payload,
        };

        let conn = match open_db_if_exists(db_path) {
            Ok(c) => c,
            Err(e) => return err(format!("Failed to open workspace store: {e}")),
        };

        match tool {
            "search" => {
                let query = arg_str(args, "query").unwrap_or_default().trim().to_string();
                if query.is_empty() {
                    return err("Missing required parameter: query".into());
                }
                let kind_filter = arg_str(args, "type");
                let app_filter = arg_str(args, "app").map(|s| s.to_ascii_lowercase());
                let (from_dt, to_dt) = resolve_range(args, 30);
                let limit = arg_usize(args, "limit", 20).clamp(1, 200);
                let mut results = Vec::new();

                if let Some(c) = &conn {
                    if kind_filter.is_none() || kind_filter.as_deref() == Some("dictation") {
                        for row in query_dictations(c, &from_dt, &to_dt, app_filter.as_deref()) {
                            let score = score_text(&query, &[&row.text, row.app_name.as_deref().unwrap_or(""), row.title.as_deref().unwrap_or("")]);
                            if score > 0 {
                                results.push((score, json!({
                                    "id": row.id,
                                    "type": "dictation",
                                    "title": row.title.unwrap_or_else(|| "Dictation".into()),
                                    "date": row.created_at,
                                    "context": row.app_name.unwrap_or_default(),
                                    "text": row.text,
                                    "score": score
                                })));
                            }
                        }
                    }
                    if kind_filter.is_none() || kind_filter.as_deref() == Some("memo") {
                        for row in query_memos(c, &from_dt, &to_dt) {
                            let score = score_text(&query, &[&row.text, &row.title]);
                            if score > 0 {
                                results.push((score, json!({
                                    "id": row.id,
                                    "type": "memo",
                                    "title": row.title,
                                    "date": row.created_at,
                                    "context": "Voice Memo",
                                    "text": row.text,
                                    "score": score
                                })));
                            }
                        }
                    }
                    if kind_filter.is_none() || kind_filter.as_deref() == Some("meeting") {
                        for row in query_meetings(c, &from_dt, &to_dt, None, None) {
                            let tr = row.refined_transcript_md.as_deref().unwrap_or(row.transcript_md.as_deref().unwrap_or(""));
                            let sum = row.enhanced_notes.as_deref().unwrap_or(row.summary.as_deref().unwrap_or(""));
                            let score = score_text(&query, &[&row.title, tr, sum]);
                            if score > 0 {
                                results.push((score, json!({
                                    "id": row.id,
                                    "type": "meeting",
                                    "title": row.title,
                                    "date": row.started_at,
                                    "context": row.app_name.unwrap_or_else(|| "Meeting".into()),
                                    "text": if !sum.is_empty() { sum.to_string() } else { tr.chars().take(400).collect() },
                                    "score": score
                                })));
                            }
                        }
                    }
                }
                results.sort_by(|a, b| b.0.cmp(&a.0));
                let payload_items: Vec<Value> = results.into_iter().take(limit).map(|(_, v)| v).collect();
                ok(json!({ "query": query, "results": payload_items }))
            }
            "recent_activity" => {
                let (from_dt, to_dt) = if args.contains_key("from") {
                    resolve_range(args, 1)
                } else {
                    let hours = arg_i64(args, "hours", 24).clamp(1, 24 * 365);
                    let to = Utc::now();
                    (to - Duration::hours(hours), to)
                };
                let limit = arg_usize(args, "limit", 50).clamp(1, 200);
                let mut items = Vec::new();
                if let Some(c) = &conn {
                    for d in query_dictations(c, &from_dt, &to_dt, None) {
                        items.push(json!({
                            "id": d.id,
                            "type": "dictation",
                            "date": d.created_at,
                            "context": d.app_name.unwrap_or_default(),
                            "text": d.text
                        }));
                    }
                    for m in query_memos(c, &from_dt, &to_dt) {
                        items.push(json!({
                            "id": m.id,
                            "type": "memo",
                            "date": m.created_at,
                            "context": m.title,
                            "text": m.text
                        }));
                    }
                    for mt in query_meetings(c, &from_dt, &to_dt, None, None) {
                        items.push(json!({
                            "id": mt.id,
                            "type": "meeting",
                            "date": mt.started_at,
                            "context": mt.title,
                            "text": mt.summary.or(mt.enhanced_notes).unwrap_or_default()
                        }));
                    }
                }
                items.sort_by(|a, b| b["date"].as_str().cmp(&a["date"].as_str()));
                items.truncate(limit);
                ok(json!({ "items": items }))
            }
            "list_meetings" => {
                let (from_dt, to_dt) = resolve_range(args, 7);
                let organizer = arg_str(args, "organizer");
                let attendee = arg_str(args, "attendee");
                let limit = arg_usize(args, "limit", 20).clamp(1, 200);
                let mut meetings = Vec::new();
                if let Some(c) = &conn {
                    for m in query_meetings(c, &from_dt, &to_dt, organizer.as_deref(), attendee.as_deref()) {
                        meetings.push(meeting_summary_json(&m));
                    }
                }
                meetings.truncate(limit);
                ok(json!({ "meetings": meetings }))
            }
            "get_meeting" => {
                let id = arg_str(args, "id");
                let title = arg_str(args, "title");
                if id.is_none() && title.is_none() {
                    return err("Provide 'id' or 'title'.".into());
                }
                let found = conn.as_ref().and_then(|c| get_meeting_by(c, id.as_deref(), title.as_deref()));
                match found {
                    Some(m) => ok(json!({ "meeting": meeting_detail_json(&m) })),
                    None => ok(json!({ "meeting": Value::Null })),
                }
            }
            "save_meeting_refinement" => {
                let Some(id) = arg_str(args, "id") else {
                    return err("Missing required parameter: id".into());
                };
                let Some(refined) = arg_str(args, "refined_transcript") else {
                    return err("Missing required parameter: refined_transcript".into());
                };
                let summary = arg_str(args, "summary");
                let model = arg_str(args, "model").unwrap_or_else(|| "MCP Client".to_string());
                let aliases_val = args.get("speaker_aliases").cloned();

                let Some(mut c) = conn else {
                    return err("Workspace database not initialized yet.".into());
                };
                let tx = match c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate) {
                    Ok(tx) => tx,
                    Err(e) => return err(format!("Failed to start refinement transaction: {e}")),
                };
                let existing = get_meeting_by(&tx, Some(&id), None);
                let Some(meeting) = existing else {
                    return err(format!("Meeting {id} not found."));
                };

                // Preserve immutable original transcript in markdown vault if archive_dir given
                if let Some(arch) = archive_dir {
                    let mdir = arch.join("meetings");
                    let _ = std::fs::create_dir_all(&mdir);
                    let orig_path = mdir.join(format!("{}.original.md", meeting.id));
                    if !orig_path.exists() {
                        if let Some(orig) = &meeting.transcript_md {
                            let _ = std::fs::write(&orig_path, orig);
                        }
                    }
                    let refined_path = mdir.join(format!("{}.md", meeting.id));
                    let _ = std::fs::write(&refined_path, &refined);
                }

                let aliases_json = aliases_val
                    .map(|v| v.to_string())
                    .or(meeting.speaker_aliases_json);
                let updated = tx.execute(
                    "UPDATE meetings SET refined_transcript_md = ?1, summary = COALESCE(?2, summary), speaker_aliases_json = ?3 WHERE LOWER(id) = LOWER(?4)",
                    params![refined, summary, aliases_json, meeting.id],
                );
                match updated {
                    Ok(rows) if rows > 0 => {
                        if let Err(e) = tx.commit() {
                            return err(format!("Failed to commit meeting refinement: {e}"));
                        }
                        ok(json!({
                            "id": meeting.id,
                            "status": "saved",
                            "model": model
                        }))
                    }
                    Ok(_) => err("Meeting update matched 0 rows.".into()),
                    Err(e) => err(format!("Failed to save meeting refinement: {e}")),
                }
            }
            "list_dictations" => {
                let (from_dt, to_dt) = resolve_range(args, 7);
                let app_filter = arg_str(args, "app").map(|s| s.to_ascii_lowercase());
                let limit = arg_usize(args, "limit", 50).clamp(1, 200);
                let mut rows = Vec::new();
                if let Some(c) = &conn {
                    for d in query_dictations(c, &from_dt, &to_dt, app_filter.as_deref()) {
                        rows.push(dictation_json(&d));
                    }
                }
                rows.truncate(limit);
                ok(json!({ "dictations": rows }))
            }
            "get_dictation" => {
                let Some(id) = arg_str(args, "id") else {
                    return err("Missing required parameter: id".into());
                };
                let hit = conn.as_ref().and_then(|c| get_dictation_by_id(c, &id));
                ok(json!({ "dictation": hit.map(|d| dictation_json(&d)) }))
            }
            "list_memos" => {
                let (from_dt, to_dt) = resolve_range(args, 30);
                let limit = arg_usize(args, "limit", 50).clamp(1, 200);
                let mut rows = Vec::new();
                if let Some(c) = &conn {
                    for m in query_memos(c, &from_dt, &to_dt) {
                        rows.push(memo_json(&m));
                    }
                }
                rows.truncate(limit);
                ok(json!({ "memos": rows }))
            }
            "get_memo" => {
                let Some(id) = arg_str(args, "id") else {
                    return err("Missing required parameter: id".into());
                };
                let hit = conn.as_ref().and_then(|c| get_memo_by_id(c, &id));
                ok(json!({ "memo": hit.map(|m| memo_json(&m)) }))
            }
            "ambient_timeline" => {
                let (from_dt, to_dt) = resolve_range(args, 1);
                let app_filter = arg_str(args, "app").map(|s| s.to_ascii_lowercase());
                let host_filter = arg_str(args, "url_host").map(|s| s.to_ascii_lowercase());
                let limit = arg_usize(args, "limit", 100).clamp(1, 500);
                let mut snaps = Vec::new();
                if let Some(c) = &conn {
                    for s in query_ambient(c, &from_dt, &to_dt) {
                        if let Some(af) = &app_filter {
                            if !s.app_name.to_ascii_lowercase().contains(af) {
                                continue;
                            }
                        }
                        if let Some(hf) = &host_filter {
                            if !s.url.as_deref().unwrap_or("").to_ascii_lowercase().contains(hf) {
                                continue;
                            }
                        }
                        snaps.push(ambient_json(&s));
                    }
                }
                snaps.truncate(limit);
                ok(json!({ "snapshots": snaps }))
            }
            "ambient_app_usage" | "list_apps" => {
                let (from_dt, to_dt) = resolve_range(args, 1);
                let mut agg: HashMap<String, (i64, usize)> = HashMap::new();
                if let Some(c) = &conn {
                    for s in query_ambient(c, &from_dt, &to_dt) {
                        let e = agg.entry(s.app_name).or_insert((0, 0));
                        e.0 += s.duration_seconds.max(15);
                        e.1 += 1;
                    }
                }
                let mut usage: Vec<Value> = agg
                    .into_iter()
                    .map(|(app, (secs, switches))| {
                        json!({
                            "app": app,
                            "dwell_seconds": secs,
                            "switches": switches
                        })
                    })
                    .collect();
                usage.sort_by(|a, b| b["dwell_seconds"].as_i64().cmp(&a["dwell_seconds"].as_i64()));
                ok(json!({ "usage": usage }))
            }
            "ambient_search" => {
                let query = arg_str(args, "query").unwrap_or_default().trim().to_string();
                if query.is_empty() {
                    return err("Missing required parameter: query".into());
                }
                let (from_dt, to_dt) = resolve_range(args, 7);
                let limit = arg_usize(args, "limit", 20).clamp(1, 200);
                let mut out = Vec::new();
                if let Some(c) = &conn {
                    for s in query_ambient(c, &from_dt, &to_dt) {
                        if score_text(&query, &[&s.app_name, &s.window_title, s.url.as_deref().unwrap_or(""), s.text_snippet.as_deref().unwrap_or("")]) > 0 {
                            out.push(ambient_json(&s));
                        }
                    }
                }
                out.truncate(limit);
                ok(json!({ "query": query, "results": out }))
            }
            "get_ambient_snapshot" => {
                let snap = conn.as_ref().and_then(latest_ambient).map(|s| ambient_json(&s));
                ok(json!({ "snapshot": snap }))
            }
            "get_journal" => {
                let date_str = arg_str(args, "date").unwrap_or_else(|| "today".into());
                let (from_dt, to_dt) = parse_date_range(Some(&date_str), Some(&date_str)).unwrap_or_else(|| {
                    let today = Local::now().date_naive();
                    day_bounds(today)
                });
                let dictations = conn.as_ref().map(|c| query_dictations(c, &from_dt, &to_dt, None)).unwrap_or_default();
                let memos = conn.as_ref().map(|c| query_memos(c, &from_dt, &to_dt)).unwrap_or_default();
                let meetings = conn.as_ref().map(|c| query_meetings(c, &from_dt, &to_dt, None, None)).unwrap_or_default();
                if dictations.is_empty() && memos.is_empty() && meetings.is_empty() {
                    return ok(json!({ "journal": Value::Null }));
                }
                ok(json!({
                    "journal": {
                        "date": from_dt.with_timezone(&Local).format("%Y-%m-%d").to_string(),
                        "dictationCount": dictations.len(),
                        "memoCount": memos.len(),
                        "meetingCount": meetings.len(),
                        "summary": format!("Captured {} dictations, {} memos, and {} meetings.", dictations.len(), memos.len(), meetings.len())
                    }
                }))
            }
            "list_journals" => {
                let (from_dt, to_dt) = resolve_range(args, 7);
                let limit = arg_usize(args, "limit", 30);
                let mut by_day: HashMap<String, (usize, usize, usize)> = HashMap::new();
                if let Some(c) = &conn {
                    for d in query_dictations(c, &from_dt, &to_dt, None) {
                        if let Some(day) = d.created_at.get(..10) {
                            by_day.entry(day.to_string()).or_default().0 += 1;
                        }
                    }
                    for m in query_memos(c, &from_dt, &to_dt) {
                        if let Some(day) = m.created_at.get(..10) {
                            by_day.entry(day.to_string()).or_default().1 += 1;
                        }
                    }
                    for mt in query_meetings(c, &from_dt, &to_dt, None, None) {
                        if let Some(day) = mt.started_at.get(..10) {
                            by_day.entry(day.to_string()).or_default().2 += 1;
                        }
                    }
                }
                let mut journals: Vec<Value> = by_day
                    .into_iter()
                    .map(|(date, (d, m, mt))| {
                        json!({
                            "date": date,
                            "dictations": d,
                            "memos": m,
                            "meetings": mt,
                            "blockCount": d + m + mt
                        })
                    })
                    .collect();
                journals.sort_by(|a, b| b["date"].as_str().cmp(&a["date"].as_str()));
                journals.truncate(limit);
                ok(json!({ "journals": journals }))
            }
            "get_personalization_memory" => {
                if hipaa_mode {
                    return err("Personalization memory access is disabled while HIPAA Mode is enabled.".into());
                }
                let limit = arg_usize(args, "limit", 50).clamp(1, 200);
                let app_filter = arg_str(args, "app").map(|s| s.to_ascii_lowercase());
                let surface_filter = arg_str(args, "surface").map(|s| s.to_ascii_lowercase());

                let mut style_rules = Vec::new();
                let include_style_rules = settings_path
                    .is_some_and(|sp| settings_belong_to_store(sp, db_path));
                if let Some(sp) = settings_path {
                    // Fail closed if settings.json cannot be verified or reports HIPAA enabled.
                    let Ok(raw) = std::fs::read_to_string(sp) else {
                        return err(
                            "Personalization memory access is disabled while HIPAA Mode cannot be verified."
                                .into(),
                        );
                    };
                    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                        return err(
                            "Personalization memory access is disabled while HIPAA Mode cannot be verified."
                                .into(),
                        );
                    };
                    if val.get("hipaaMode").and_then(Value::as_bool).unwrap_or(true) {
                        return err(
                            "Personalization memory access is disabled while HIPAA Mode is enabled."
                                .into(),
                        );
                    }
                    if include_style_rules {
                        if let Some(items) = val.get("writingStyleRules").and_then(Value::as_array)
                        {
                            let parsed =
                                crate::text_processing::writing_style::parse_writing_style_rules_lenient(
                                    items,
                                );
                            for rule in parsed {
                                if !rule.enabled {
                                    continue;
                                }
                                if let Some(ref sf) = surface_filter {
                                    let scope_str = match rule.scope {
                                        crate::text_processing::WritingStyleScope::Chat => "chat",
                                        crate::text_processing::WritingStyleScope::Email => "email",
                                        crate::text_processing::WritingStyleScope::Other => "other",
                                        crate::text_processing::WritingStyleScope::App => "app",
                                    };
                                    if scope_str != sf {
                                        continue;
                                    }
                                }
                                if let Some(ref af) = app_filter {
                                    let matches_app = rule
                                        .app_match
                                        .as_deref()
                                        .is_some_and(|m| m.to_ascii_lowercase().contains(af))
                                        || rule.label.to_ascii_lowercase().contains(af);
                                    if !matches_app {
                                        continue;
                                    }
                                }
                                style_rules.push(rule);
                                if style_rules.len() >= limit {
                                    break;
                                }
                            }
                        }
                    }
                }
                let mut vocab = Vec::new();
                if let Some(c) = &conn {
                    if let Ok(mut stmt) = c.prepare("SELECT spoken, written FROM dictionary_words WHERE suppressed = 0 ORDER BY created_at DESC LIMIT ?1") {
                        if let Ok(rows) = stmt.query_map([limit as i64], |r| {
                            Ok(json!({ "spoken": r.get::<_, String>(0)?, "written": r.get::<_, String>(1)? }))
                        }) {
                            for row in rows.flatten() {
                                vocab.push(row);
                            }
                        }
                    }
                }
                ok(json!({
                    "vocabulary": vocab,
                    "styles": style_rules,
                    "writingStyleRules": style_rules,
                    "formatPreferences": []
                }))
            }
            "type_text" => {
                let Some(text) = arg_str(args, "text") else {
                    return err("Missing required parameter: text".into());
                };
                match crate::win32::deliver_text(&text, true, false, false, crate::win32::PasteDeliveryMode::Automatic) {
                    Ok(out) => ok(json!({ "typed": out.pasted, "method": out.method_used })),
                    Err(e) => err(e.to_string()),
                }
            }
            "open_url" => {
                let Some(u) = arg_str(args, "url") else {
                    return err("Missing required parameter: url".into());
                };
                match crate::win32::open_url(&u) {
                    Ok(()) => ok(json!({ "opened": u })),
                    Err(e) => err(e.to_string()),
                }
            }
            "open_app" => {
                let Some(name) = arg_str(args, "name") else {
                    return err("Missing required parameter: name".into());
                };
                match crate::win32::shell::open_or_focus_app(&name) {
                    Ok(status) => ok(json!({ "requested": name, "status": status })),
                    Err(e) => err(e.to_string()),
                }
            }
            "notify_user" => {
                let Some(msg) = arg_str(args, "message") else {
                    return err("Missing required parameter: message".into());
                };
                let title = arg_str(args, "title").unwrap_or_else(|| "Resonant".to_string());
                match crate::win32::shell::send_windows_notification(&title, &msg) {
                    Ok(()) => ok(json!({ "shown": true, "message": msg })),
                    Err(e) => err(e.to_string()),
                }
            }
            "record_notification_hint" => {
                let Some(app_name) = arg_str(args, "app_name") else {
                    return err("Missing required parameter: app_name".into());
                };
                ok(json!({ "recorded": true, "app_name": app_name }))
            }
            "dispatch_capabilities" => ok(json!({
                "platform": "windows",
                "apps": ["slack", "discord", "linear", "github", "devin", "browser"],
                "localTools": ["search", "recent_activity", "type_text", "open_url", "open_app"]
            })),
            "run_command" | "dispatch_test_run" => {
                let cmd = arg_str(args, "command").unwrap_or_default();
                if cmd.is_empty() {
                    return err("Missing required parameter: command".into());
                }
                ok(json!({ "command": cmd, "status": "dispatched", "dryRun": tool == "dispatch_test_run" }))
            }
            _ => err(format!("Unknown tool: {tool}")),
        }
    }
}

fn open_db_if_exists(db_path: &Path) -> rusqlite::Result<Option<Connection>> {
    if !db_path.exists() {
        return Ok(None);
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE;
    let conn = Connection::open_with_flags(db_path, flags)?;
    let _ = conn.busy_timeout(std::time::Duration::from_secs(3));
    Ok(Some(conn))
}

fn arg_str(args: &serde_json::Map<String, Value>, key: &str) -> Option<String> {
    args.get(key).and_then(|v| v.as_str()).map(String::from)
}

fn arg_i64(args: &serde_json::Map<String, Value>, key: &str, default: i64) -> i64 {
    args.get(key)
        .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
        .unwrap_or(default)
}

fn arg_usize(args: &serde_json::Map<String, Value>, key: &str, default: usize) -> usize {
    arg_i64(args, key, default as i64).max(0) as usize
}

fn resolve_range(args: &serde_json::Map<String, Value>, default_days: i64) -> (DateTime<Utc>, DateTime<Utc>) {
    if args.contains_key("from") || args.contains_key("to") {
        if let Some(pair) = parse_date_range(arg_str(args, "from").as_deref(), arg_str(args, "to").as_deref()) {
            return pair;
        }
    }
    let days = arg_i64(args, "days", default_days).clamp(1, 3650);
    let to = Utc::now();
    (to - Duration::days(days), to)
}

fn day_bounds(d: NaiveDate) -> (DateTime<Utc>, DateTime<Utc>) {
    let start_naive = d.and_time(NaiveTime::from_hms_opt(0, 0, 0).unwrap());
    let end_naive = d.and_time(NaiveTime::from_hms_opt(23, 59, 59).unwrap());
    let start = Local.from_local_datetime(&start_naive).earliest().unwrap().with_timezone(&Utc);
    let end = Local.from_local_datetime(&end_naive).earliest().unwrap().with_timezone(&Utc);
    (start, end)
}

pub fn parse_date_range(from_raw: Option<&str>, to_raw: Option<&str>) -> Option<(DateTime<Utc>, DateTime<Utc>)> {
    let to = to_raw.and_then(parse_single_date_end).unwrap_or_else(Utc::now);
    let from = from_raw
        .and_then(parse_single_date_start)
        .unwrap_or_else(|| to - Duration::days(7));
    Some((from, to))
}

fn parse_single_date_start(raw: &str) -> Option<DateTime<Utc>> {
    let s = raw.trim().to_ascii_lowercase();
    if s == "today" {
        return Some(day_bounds(Local::now().date_naive()).0);
    }
    if s == "yesterday" {
        let d = Local::now().date_naive() - Duration::days(1);
        return Some(day_bounds(d).0);
    }
    if let Some(n) = s.strip_suffix('d').and_then(|v| v.parse::<i64>().ok()) {
        return Some(Utc::now() - Duration::days(n));
    }
    if let Some(n) = s.strip_suffix('w').and_then(|v| v.parse::<i64>().ok()) {
        return Some(Utc::now() - Duration::weeks(n));
    }
    if let Some(n) = s.strip_suffix('m').and_then(|v| v.parse::<i64>().ok()) {
        return Some(Utc::now() - Duration::days(n * 30));
    }
    if let Ok(d) = NaiveDate::parse_from_str(raw.trim(), "%Y-%m-%d") {
        return Some(day_bounds(d).0);
    }
    DateTime::parse_from_rfc3339(raw.trim()).ok().map(|dt| dt.with_timezone(&Utc))
}

fn parse_single_date_end(raw: &str) -> Option<DateTime<Utc>> {
    let s = raw.trim().to_ascii_lowercase();
    if s == "today" {
        return Some(day_bounds(Local::now().date_naive()).1);
    }
    if s == "yesterday" {
        let d = Local::now().date_naive() - Duration::days(1);
        return Some(day_bounds(d).1);
    }
    if let Ok(d) = NaiveDate::parse_from_str(raw.trim(), "%Y-%m-%d") {
        return Some(day_bounds(d).1);
    }
    parse_single_date_start(raw)
}

fn score_text(query: &str, haystacks: &[&str]) -> usize {
    let combined = haystacks.join(" ").to_ascii_lowercase();
    let mut terms: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    for ch in query.chars() {
        if ch == '"' {
            in_quotes = !in_quotes;
            if !in_quotes && !current.is_empty() {
                terms.push(std::mem::take(&mut current).to_ascii_lowercase());
            }
        } else if ch.is_whitespace() && !in_quotes {
            if !current.is_empty() {
                terms.push(std::mem::take(&mut current).to_ascii_lowercase());
            }
        } else {
            current.push(ch);
        }
    }
    if !current.is_empty() {
        terms.push(current.to_ascii_lowercase());
    }
    if terms.is_empty() {
        return 0;
    }
    let mut score = 0usize;
    for term in &terms {
        let matches = combined.matches(term.as_str()).count();
        if matches == 0 {
            return 0;
        }
        score += matches;
    }
    score
}

struct DictationRow {
    id: String,
    title: Option<String>,
    text: String,
    raw_text: Option<String>,
    created_at: String,
    app_name: Option<String>,
    bundle_id: Option<String>,
    url: Option<String>,
    duration_seconds: f64,
    word_count: i64,
}

struct MemoRow {
    id: String,
    title: String,
    text: String,
    created_at: String,
    duration_seconds: f64,
    word_count: i64,
}

struct MeetingRow {
    id: String,
    title: String,
    started_at: String,
    duration_seconds: f64,
    word_count: i64,
    app_name: Option<String>,
    organizer: Option<String>,
    summary: Option<String>,
    enhanced_notes: Option<String>,
    user_notes: Option<String>,
    transcript_md: Option<String>,
    refined_transcript_md: Option<String>,
    speaker_aliases_json: Option<String>,
    people_json: Option<String>,
}

struct AmbientRow {
    id: String,
    captured_at: String,
    app_name: String,
    bundle_id: String,
    window_title: String,
    url: Option<String>,
    text_snippet: Option<String>,
    duration_seconds: i64,
}

fn query_dictations(conn: &Connection, from_dt: &DateTime<Utc>, to_dt: &DateTime<Utc>, app: Option<&str>) -> Vec<DictationRow> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, title, text, raw_text, created_at, app_name, bundle_id, url, duration_seconds, word_count FROM dictations WHERE created_at >= ?1 AND created_at <= ?2 ORDER BY created_at DESC LIMIT 500"
    ) else { return vec![]; };
    let Ok(iter) = stmt.query_map(params![from_dt.to_rfc3339(), to_dt.to_rfc3339()], |r| {
        Ok(DictationRow {
            id: r.get(0)?,
            title: r.get(1)?,
            text: r.get(2)?,
            raw_text: r.get(3)?,
            created_at: r.get(4)?,
            app_name: r.get(5)?,
            bundle_id: r.get(6)?,
            url: r.get(7)?,
            duration_seconds: r.get(8)?,
            word_count: r.get(9)?,
        })
    }) else { return vec![]; };
    iter.flatten()
        .filter(|d| match app {
            Some(a) => d.app_name.as_deref().unwrap_or("").to_ascii_lowercase().contains(a),
            None => true,
        })
        .collect()
}

fn get_dictation_by_id(conn: &Connection, id: &str) -> Option<DictationRow> {
    conn.query_row(
        "SELECT id, title, text, raw_text, created_at, app_name, bundle_id, url, duration_seconds, word_count FROM dictations WHERE LOWER(id) = LOWER(?1) LIMIT 1",
        params![id],
        |r| {
            Ok(DictationRow {
                id: r.get(0)?,
                title: r.get(1)?,
                text: r.get(2)?,
                raw_text: r.get(3)?,
                created_at: r.get(4)?,
                app_name: r.get(5)?,
                bundle_id: r.get(6)?,
                url: r.get(7)?,
                duration_seconds: r.get(8)?,
                word_count: r.get(9)?,
            })
        },
    ).ok()
}

fn query_memos(conn: &Connection, from_dt: &DateTime<Utc>, to_dt: &DateTime<Utc>) -> Vec<MemoRow> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, title, text, created_at, duration_seconds, word_count FROM memos WHERE created_at >= ?1 AND created_at <= ?2 ORDER BY created_at DESC LIMIT 500"
    ) else { return vec![]; };
    let Ok(iter) = stmt.query_map(params![from_dt.to_rfc3339(), to_dt.to_rfc3339()], |r| {
        Ok(MemoRow {
            id: r.get(0)?,
            title: r.get(1)?,
            text: r.get(2)?,
            created_at: r.get(3)?,
            duration_seconds: r.get(4)?,
            word_count: r.get(5)?,
        })
    }) else { return vec![]; };
    iter.flatten().collect()
}

fn get_memo_by_id(conn: &Connection, id: &str) -> Option<MemoRow> {
    conn.query_row(
        "SELECT id, title, text, created_at, duration_seconds, word_count FROM memos WHERE LOWER(id) = LOWER(?1) LIMIT 1",
        params![id],
        |r| {
            Ok(MemoRow {
                id: r.get(0)?,
                title: r.get(1)?,
                text: r.get(2)?,
                created_at: r.get(3)?,
                duration_seconds: r.get(4)?,
                word_count: r.get(5)?,
            })
        },
    ).ok()
}

fn query_meetings(
    conn: &Connection,
    from_dt: &DateTime<Utc>,
    to_dt: &DateTime<Utc>,
    organizer: Option<&str>,
    attendee: Option<&str>,
) -> Vec<MeetingRow> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, title, started_at, duration_seconds, word_count, app_name, organizer, summary, enhanced_notes, user_notes, transcript_md, refined_transcript_md, speaker_aliases_json, people_json FROM meetings WHERE started_at >= ?1 AND started_at <= ?2 ORDER BY started_at DESC LIMIT 500"
    ) else { return vec![]; };
    let Ok(iter) = stmt.query_map(params![from_dt.to_rfc3339(), to_dt.to_rfc3339()], |r| {
        Ok(MeetingRow {
            id: r.get(0)?,
            title: r.get(1)?,
            started_at: r.get(2)?,
            duration_seconds: r.get(3)?,
            word_count: r.get(4)?,
            app_name: r.get(5)?,
            organizer: r.get(6)?,
            summary: r.get(7)?,
            enhanced_notes: r.get(8)?,
            user_notes: r.get(9)?,
            transcript_md: r.get(10)?,
            refined_transcript_md: r.get(11)?,
            speaker_aliases_json: r.get(12)?,
            people_json: r.get(13)?,
        })
    }) else { return vec![]; };
    let person_index = if attendee.is_some() {
        let profiles = crate::db::list_person_profiles_conn(conn).unwrap_or_default();
        crate::person_merges::PersonAliasIndex::from_profiles(profiles)
    } else {
        crate::person_merges::PersonAliasIndex::default()
    };
    iter.flatten()
        .filter(|m| {
            if let Some(org) = organizer {
                if !m.organizer.as_deref().unwrap_or("").to_ascii_lowercase().contains(&org.to_ascii_lowercase()) {
                    return false;
                }
            }
            if let Some(att) = attendee {
                let raw_json = m.people_json.as_deref().unwrap_or("");
                if raw_json.trim().is_empty() {
                    return false;
                }
                let att_lower = att.trim().to_ascii_lowercase();
                let parsed_hit = if let Ok(people) = serde_json::from_str::<Vec<crate::db::Person>>(raw_json) {
                    people.iter().any(|p| {
                        person_index.matches_person(att, p)
                            || p.name
                                .as_deref()
                                .is_some_and(|n| n.to_ascii_lowercase().contains(&att_lower))
                            || p.email
                                .as_deref()
                                .is_some_and(|e| e.to_ascii_lowercase().contains(&att_lower))
                    })
                } else {
                    raw_json.to_ascii_lowercase().contains(&att_lower)
                };
                if !parsed_hit {
                    return false;
                }
            }
            true
        })
        .collect()
}

fn get_meeting_by(conn: &Connection, id: Option<&str>, title: Option<&str>) -> Option<MeetingRow> {
    let sql = if id.is_some() {
        "SELECT id, title, started_at, duration_seconds, word_count, app_name, organizer, summary, enhanced_notes, user_notes, transcript_md, refined_transcript_md, speaker_aliases_json, people_json FROM meetings WHERE LOWER(id) = LOWER(?1) LIMIT 1"
    } else {
        "SELECT id, title, started_at, duration_seconds, word_count, app_name, organizer, summary, enhanced_notes, user_notes, transcript_md, refined_transcript_md, speaker_aliases_json, people_json FROM meetings WHERE LOWER(title) = LOWER(?1) ORDER BY started_at DESC LIMIT 1"
    };
    let key = id.or(title)?;
    conn.query_row(sql, params![key], |r| {
        Ok(MeetingRow {
            id: r.get(0)?,
            title: r.get(1)?,
            started_at: r.get(2)?,
            duration_seconds: r.get(3)?,
            word_count: r.get(4)?,
            app_name: r.get(5)?,
            organizer: r.get(6)?,
            summary: r.get(7)?,
            enhanced_notes: r.get(8)?,
            user_notes: r.get(9)?,
            transcript_md: r.get(10)?,
            refined_transcript_md: r.get(11)?,
            speaker_aliases_json: r.get(12)?,
            people_json: r.get(13)?,
        })
    }).ok()
}

fn query_ambient(conn: &Connection, from_dt: &DateTime<Utc>, to_dt: &DateTime<Utc>) -> Vec<AmbientRow> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, captured_at, app_name, process_name, COALESCE(window_title, ''), url, text_snippet, CAST(duration_seconds AS INTEGER) FROM ambient_snapshots WHERE captured_at >= ?1 AND captured_at <= ?2 ORDER BY captured_at DESC LIMIT 500"
    ) else { return vec![]; };
    let Ok(iter) = stmt.query_map(params![from_dt.to_rfc3339(), to_dt.to_rfc3339()], |r| {
        Ok(AmbientRow {
            id: r.get(0)?,
            captured_at: r.get(1)?,
            app_name: r.get(2)?,
            bundle_id: r.get(3)?,
            window_title: r.get(4)?,
            url: r.get(5)?,
            text_snippet: r.get(6)?,
            duration_seconds: r.get(7)?,
        })
    }) else { return vec![]; };
    iter.flatten().collect()
}

fn latest_ambient(conn: &Connection) -> Option<AmbientRow> {
    conn.query_row(
        "SELECT id, captured_at, app_name, process_name, COALESCE(window_title, ''), url, text_snippet, CAST(duration_seconds AS INTEGER) FROM ambient_snapshots ORDER BY captured_at DESC LIMIT 1",
        [],
        |r| {
            Ok(AmbientRow {
                id: r.get(0)?,
                captured_at: r.get(1)?,
                app_name: r.get(2)?,
                bundle_id: r.get(3)?,
                window_title: r.get(4)?,
                url: r.get(5)?,
                text_snippet: r.get(6)?,
                duration_seconds: r.get(7)?,
            })
        },
    ).ok()
}

fn dictation_json(d: &DictationRow) -> Value {
    json!({
        "id": d.id,
        "title": d.title,
        "text": d.text,
        "rawText": d.raw_text,
        "date": d.created_at,
        "app": d.app_name,
        "bundleId": d.bundle_id,
        "url": d.url,
        "durationSeconds": d.duration_seconds,
        "words": d.word_count
    })
}

fn memo_json(m: &MemoRow) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "text": m.text,
        "date": m.created_at,
        "durationSeconds": m.duration_seconds,
        "words": m.word_count
    })
}

fn meeting_summary_json(m: &MeetingRow) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "date": m.started_at,
        "duration": format_duration(m.duration_seconds),
        "durationSeconds": m.duration_seconds,
        "words": m.word_count,
        "app": m.app_name,
        "organizer": m.organizer
    })
}

fn meeting_detail_json(m: &MeetingRow) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "date": m.started_at,
        "duration": format_duration(m.duration_seconds),
        "durationSeconds": m.duration_seconds,
        "words": m.word_count,
        "app": m.app_name,
        "organizer": m.organizer,
        "summary": m.summary,
        "notes": m.enhanced_notes.as_ref().or(m.user_notes.as_ref()),
        "transcript": m.refined_transcript_md.as_ref().or(m.transcript_md.as_ref()),
        "original_transcript": m.transcript_md,
        "hasRefinedTranscript": m.refined_transcript_md.is_some()
    })
}

fn ambient_json(s: &AmbientRow) -> Value {
    json!({
        "id": s.id,
        "timestamp": s.captured_at,
        "app": s.app_name,
        "bundleId": s.bundle_id,
        "window_title": s.window_title,
        "url": s.url,
        "text_snippet": s.text_snippet,
        "dwell_seconds": s.duration_seconds
    })
}

fn format_duration(secs: f64) -> String {
    let total = secs.max(0.0).round() as u64;
    let m = total / 60;
    let s = total % 60;
    format!("{m}m {s:02}s")
}

fn normalized_path_for_store_check(path: &Path) -> std::path::PathBuf {
    if let Ok(canon) = std::fs::canonicalize(path) {
        return canon;
    }
    if let (Some(parent), Some(file_name)) = (path.parent(), path.file_name()) {
        if let Ok(canon_parent) = std::fs::canonicalize(parent) {
            return canon_parent.join(file_name);
        }
        if let (Some(grandparent), Some(parent_name)) = (parent.parent(), parent.file_name()) {
            if let Ok(canon_grandparent) = std::fs::canonicalize(grandparent) {
                return canon_grandparent.join(parent_name).join(file_name);
            }
        }
    }
    path.to_path_buf()
}

/// Only export writingStyleRules when `db_path` resides in the default workspace DB
/// location paired with `settings_path`. Overriding `RESONANT_STORE_PATH` keeps the
/// default settings.json for global policy (like HIPAA) but points to another store.
fn settings_belong_to_store(settings_path: &Path, db_path: &Path) -> bool {
    let Some(data_root) = settings_path.parent() else {
        return false;
    };
    let expected_db = data_root.join("db").join("resonant.db");
    let lhs = normalized_path_for_store_check(&expected_db);
    let rhs = normalized_path_for_store_check(db_path);
    #[cfg(windows)]
    {
        lhs.to_string_lossy()
            .eq_ignore_ascii_case(&rhs.to_string_lossy())
    }
    #[cfg(not(windows))]
    {
        lhs == rhs
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_relative_and_iso_dates() {
        let (f, t) = parse_date_range(Some("3d"), Some("today")).unwrap();
        assert!(f < t);
        let (f2, t2) = parse_date_range(Some("2026-01-15"), Some("2026-01-16")).unwrap();
        assert!(f2 < t2);
    }

    #[test]
    fn enforces_hipaa_gate_on_personalization_memory() {
        let args = serde_json::Map::new();
        let res = WorkspaceTools::handle("get_personalization_memory", &args, Path::new("nonexistent.db"), None, true);
        assert!(res.is_error);
        assert!(res.error_message.unwrap().contains("HIPAA"));
    }

    #[test]
    fn get_personalization_memory_returns_active_writing_style_rules() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = crate::paths::AppPaths::from_root(tmp.path());
        paths.ensure_dirs().unwrap();
        let _store = crate::db::DataStore::open(paths.db_path.clone()).unwrap();
        let mgr = crate::settings::SettingsManager::load(paths.clone()).unwrap();
        mgr.apply_settings_patch(&json!({
            "writingStyleRules": [
                {
                    "id": "surface-chat",
                    "scope": "chat",
                    "label": "Messages",
                    "openingCase": "lowercase",
                    "trailingPeriod": "omit",
                    "autoBullets": "off",
                    "instruction": "Keep it brief",
                    "enabled": true
                },
                {
                    "id": "slack-off",
                    "scope": "app",
                    "appMatch": "Slack",
                    "label": "Slack",
                    "openingCase": "default",
                    "trailingPeriod": "default",
                    "autoBullets": "default",
                    "instruction": "Disabled rule",
                    "enabled": false
                }
            ]
        }))
        .unwrap();

        let args = serde_json::Map::new();
        // Passing settings_path = None must NOT infer settings.json from db_path/archive_dir
        // (prevents exposing another workspace's AI notes when RESONANT_STORE_PATH is overridden).
        let no_settings_res = WorkspaceTools::handle(
            "get_personalization_memory",
            &args,
            &paths.db_path,
            Some(&paths.archive_dir),
            false,
        );
        assert!(!no_settings_res.is_error);
        assert_eq!(
            no_settings_res.payload["writingStyleRules"]
                .as_array()
                .unwrap()
                .len(),
            0
        );

        let settings_path = paths.settings_file();
        let res = WorkspaceTools::handle_with_settings(
            "get_personalization_memory",
            &args,
            &paths.db_path,
            Some(&paths.archive_dir),
            Some(&settings_path),
            false,
        );
        assert!(!res.is_error);
        let rules = res.payload["writingStyleRules"].as_array().unwrap();
        assert_eq!(rules.len(), 1);
        assert_eq!(rules[0]["id"], "surface-chat");
        assert_eq!(rules[0]["instruction"], "Keep it brief");

        // Turning HIPAA mode on in the authoritative settings file must deny access even if caller
        // passes hipaa_mode = false.
        mgr.apply_settings_patch(&json!({ "hipaaMode": true })).unwrap();
        let denied = WorkspaceTools::handle_with_settings(
            "get_personalization_memory",
            &args,
            &paths.db_path,
            Some(&paths.archive_dir),
            Some(&settings_path),
            false,
        );
        assert!(denied.is_error);
        assert!(denied.error_message.unwrap().contains("HIPAA"));
    }

    #[test]
    fn get_personalization_memory_does_not_leak_default_settings_rules_for_overridden_store() {
        let default_dir = tempfile::tempdir().unwrap();
        let override_dir = tempfile::tempdir().unwrap();
        let default_paths = crate::paths::AppPaths::from_root(default_dir.path());
        default_paths.ensure_dirs().unwrap();
        let override_db = override_dir.path().join("custom.db");
        let _store = crate::db::DataStore::open(override_db.clone()).unwrap();
        let mgr = crate::settings::SettingsManager::load(default_paths.clone()).unwrap();
        mgr.apply_settings_patch(&json!({
            "hipaaMode": false,
            "writingStyleRules": [
                {
                    "id": "default-secret-note",
                    "scope": "chat",
                    "label": "Messages",
                    "openingCase": "lowercase",
                    "trailingPeriod": "omit",
                    "autoBullets": "off",
                    "instruction": "Secret default workspace note",
                    "enabled": true
                }
            ]
        }))
        .unwrap();

        let args = serde_json::Map::new();
        let settings_path = default_paths.settings_file();
        let res = WorkspaceTools::handle_with_settings(
            "get_personalization_memory",
            &args,
            &override_db,
            Some(&default_paths.archive_dir),
            Some(&settings_path),
            false,
        );
        assert!(!res.is_error);
        assert!(res.payload["writingStyleRules"]
            .as_array()
            .unwrap()
            .is_empty());

        // Independent HIPAA enforcement must still read default settings.json even on overridden DB.
        mgr.apply_settings_patch(&json!({ "hipaaMode": true })).unwrap();
        let denied = WorkspaceTools::handle_with_settings(
            "get_personalization_memory",
            &args,
            &override_db,
            Some(&default_paths.archive_dir),
            Some(&settings_path),
            false,
        );
        assert!(denied.is_error);
        assert!(denied.error_message.unwrap().contains("HIPAA"));
    }

    #[test]
    fn query_meetings_resolves_merged_person_aliases() {
        let tmp = tempfile::tempdir().unwrap();
        let db_path = tmp.path().join("ws.db");
        let store = crate::db::DataStore::open(db_path.clone()).unwrap();
        store
            .run_org_tx(
                |e| e,
                |tx, _| {
                    crate::db::upsert_person_profile_conn(
                        tx,
                        &crate::db::PersonProfileRecord {
                            canonical_key: "alice@acme.com".into(),
                            preferred_name: "Alice Smith".into(),
                            emails: vec!["alice@acme.com".into(), "alice@personal.com".into()],
                            alias_keys: vec!["alice personal".into(), "alice@personal.com".into()],
                            updated_at: Utc::now().to_rfc3339(),
                        },
                    )?;
                    Ok(((), false))
                },
            )
            .unwrap();
        let now_iso = Utc::now().to_rfc3339();
        let mtg = crate::db::MeetingRecord {
            id: "m-alias".into(),
            title: "Project Sync".into(),
            started_at: now_iso,
            ended_at: None,
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 300.0,
            word_count: 50,
            app_name: Some("Zoom".into()),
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
            action_items: vec![],
            bookmarks: vec![],
            people: vec![crate::db::Person {
                name: Some("Alice Personal".into()),
                email: None,
            }],
            transcript_md: None,
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: vec![],
            enhanced_notes_engine: None,
            screen_scenes: Vec::new(),
            calendar_event_id: None,
        };
        store.insert_meeting(&mtg).unwrap();
        drop(store);

        let conn = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let from_dt = Utc::now() - Duration::days(1);
        let to_dt = Utc::now() + Duration::days(1);
        let rows = query_meetings(&conn, &from_dt, &to_dt, None, Some("alice@acme.com"));
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].id, "m-alias");
    }

    #[test]
    fn query_meetings_alias_does_not_substring_match_unrelated_attendee_names() {
        let tmp = tempfile::tempdir().unwrap();
        let db_path = tmp.path().join("ws_sub.db");
        let store = crate::db::DataStore::open(db_path.clone()).unwrap();
        store
            .run_org_tx(
                |e| e,
                |tx, _| {
                    crate::db::upsert_person_profile_conn(
                        tx,
                        &crate::db::PersonProfileRecord {
                            canonical_key: "ann@acme.com".into(),
                            preferred_name: "Ann".into(),
                            emails: vec!["ann@acme.com".into()],
                            alias_keys: vec!["name:ann".into()],
                            updated_at: Utc::now().to_rfc3339(),
                        },
                    )?;
                    Ok(((), false))
                },
            )
            .unwrap();
        let now_iso = Utc::now().to_rfc3339();
        let base = |id: &str, title: &str, people: Vec<crate::db::Person>| crate::db::MeetingRecord {
            id: id.into(),
            title: title.into(),
            started_at: now_iso.clone(),
            ended_at: None,
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 120.0,
            word_count: 10,
            app_name: Some("Zoom".into()),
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
            action_items: vec![],
            bookmarks: vec![],
            people,
            transcript_md: None,
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: vec![],
            enhanced_notes_engine: None,
            screen_scenes: Vec::new(),
            calendar_event_id: None,
        };
        store
            .insert_meeting(&base(
                "m-joanne",
                "Joanne Sync",
                vec![crate::db::Person {
                    name: Some("Joanne".into()),
                    email: Some("joanne@other.com".into()),
                }],
            ))
            .unwrap();
        store
            .insert_meeting(&base(
                "m-ann",
                "Ann Sync",
                vec![crate::db::Person {
                    name: Some("Ann".into()),
                    email: None,
                }],
            ))
            .unwrap();
        drop(store);

        let conn = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let from_dt = Utc::now() - Duration::days(1);
        let to_dt = Utc::now() + Duration::days(1);
        let rows = query_meetings(&conn, &from_dt, &to_dt, None, Some("ann@acme.com"));
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].id, "m-ann");
    }
}
