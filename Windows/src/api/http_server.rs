use crate::api::mcp_oauth::constant_time_eq;
use crate::api::workspace_tools::{WorkspaceToolCallResult, WorkspaceTools};
use axum::body::Bytes;
use axum::extract::{Path as AxumPath, Query, Request, State};
use axum::http::{HeaderMap, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Json, Response};
use axum::routing::{get, post};
use axum::Router;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use tokio::net::TcpListener;

pub const DEFAULT_LOCAL_API_PORT: u16 = 19222;

#[derive(Debug, Clone)]
pub struct LocalApiConfig {
    pub dot_resonant_dir: PathBuf,
    pub db_path: PathBuf,
    pub archive_dir: PathBuf,
    pub settings_path: Option<PathBuf>,
    pub hipaa_mode: bool,
    pub port: u16,
}

#[derive(Clone)]
struct ApiState {
    db_path: PathBuf,
    archive_dir: PathBuf,
    settings_path: Option<PathBuf>,
    hipaa_mode: Arc<RwLock<bool>>,
    token: String,
}

pub struct LocalApiHandle {
    pub port: u16,
    port_file: PathBuf,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    hipaa_mode: Arc<RwLock<bool>>,
}

impl Drop for LocalApiHandle {
    fn drop(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        let _ = std::fs::remove_file(&self.port_file);
    }
}

impl LocalApiHandle {
    pub fn set_hipaa_mode(&self, enabled: bool) {
        if let Ok(mut g) = self.hipaa_mode.write() {
            *g = enabled;
        }
    }
}

pub fn load_or_create_api_token(dot_resonant_dir: &Path) -> anyhow::Result<String> {
    let token_path = dot_resonant_dir.join("api.token");
    if let Ok(existing) = std::fs::read_to_string(&token_path) {
        let trimmed = existing.trim();
        if !trimmed.is_empty() {
            return Ok(trimmed.to_string());
        }
    }
    std::fs::create_dir_all(dot_resonant_dir)?;
    let token = format!(
        "{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    );
    std::fs::write(&token_path, &token)?;
    Ok(token)
}

pub fn build_router(
    db_path: PathBuf,
    archive_dir: PathBuf,
    hipaa_mode: Arc<RwLock<bool>>,
    token: String,
) -> Router {
    build_router_with_settings(db_path, archive_dir, None, hipaa_mode, token)
}

pub fn build_router_with_settings(
    db_path: PathBuf,
    archive_dir: PathBuf,
    settings_path: Option<PathBuf>,
    hipaa_mode: Arc<RwLock<bool>>,
    token: String,
) -> Router {
    let state = ApiState {
        db_path,
        archive_dir,
        settings_path,
        hipaa_mode,
        token,
    };

    let protected = Router::new()
        .route("/tools", get(get_tools))
        .route("/v1/tools", get(get_tools))
        .route("/tools/call", get(get_tool_call).post(post_tool_call))
        .route("/v1/tools/call", get(get_tool_call).post(post_tool_call))
        .route("/search", get(get_search))
        .route("/v1/search", get(get_search))
        .route("/recent", get(get_recent))
        .route("/v1/recent", get(get_recent))
        .route("/meetings", get(get_meetings))
        .route("/v1/meetings", get(get_meetings))
        .route("/meetings/{id}", get(get_meeting_by_id))
        .route("/v1/meetings/{id}", get(get_meeting_by_id))
        .route("/meetings/{id}/refinement", post(post_meeting_refinement))
        .route("/v1/meetings/{id}/refinement", post(post_meeting_refinement))
        .route("/dictations", get(get_dictations))
        .route("/v1/dictations", get(get_dictations))
        .route("/dictations/{id}", get(get_dictation_by_id))
        .route("/v1/dictations/{id}", get(get_dictation_by_id))
        .route("/memos", get(get_memos))
        .route("/v1/memos", get(get_memos))
        .route("/memos/{id}", get(get_memo_by_id))
        .route("/v1/memos/{id}", get(get_memo_by_id))
        .route("/journal", get(get_journal))
        .route("/v1/journal", get(get_journal))
        .route("/ambient/timeline", get(get_ambient_timeline))
        .route("/v1/ambient/timeline", get(get_ambient_timeline))
        .route("/ambient/usage", get(get_ambient_usage))
        .route("/v1/ambient/usage", get(get_ambient_usage))
        .route("/ambient/search", get(get_ambient_search))
        .route("/v1/ambient/search", get(get_ambient_search))
        .layer(middleware::from_fn_with_state(state.clone(), require_bearer_auth));

    Router::new()
        .route("/status", get(get_status))
        .route("/v1/status", get(get_status))
        .merge(protected)
        .with_state(state)
}

async fn require_bearer_auth(
    State(state): State<ApiState>,
    headers: HeaderMap,
    request: Request,
    next: Next,
) -> Response {
    let auth = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let provided = auth.strip_prefix("Bearer ").unwrap_or("");
    if provided.is_empty() || !constant_time_eq(provided.as_bytes(), state.token.as_bytes()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "Unauthorized. Pass Authorization: Bearer <token> from ~/.resonant-community/api.token." })),
        )
            .into_response();
    }
    next.run(request).await
}

pub async fn start_local_api_server(cfg: LocalApiConfig) -> anyhow::Result<LocalApiHandle> {
    let token = load_or_create_api_token(&cfg.dot_resonant_dir)?;
    let hipaa_arc = Arc::new(RwLock::new(cfg.hipaa_mode));

    let addr: SocketAddr = ([127, 0, 0, 1], cfg.port).into();
    let listener = match TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(_) => TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0))).await?,
    };
    let bound_port = listener.local_addr()?.port();
    std::fs::create_dir_all(&cfg.dot_resonant_dir)?;
    let port_file = cfg.dot_resonant_dir.join("api.port");
    std::fs::write(&port_file, bound_port.to_string())?;

    let app = build_router_with_settings(
        cfg.db_path,
        cfg.archive_dir,
        cfg.settings_path,
        hipaa_arc.clone(),
        token,
    );
    let (tx, rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let _ = axum::serve(listener, app)
            .with_graceful_shutdown(async move {
                let _ = rx.await;
            })
            .await;
    });

    Ok(LocalApiHandle {
        port: bound_port,
        port_file,
        shutdown_tx: Some(tx),
        hipaa_mode: hipaa_arc,
    })
}

async fn get_status() -> Json<Value> {
    Json(json!({
        "server": "resonant",
        "platform": "windows",
        "version": "1.0.0",
        "auth": "Bearer token required on all endpoints except /status. Token lives at ~/.resonant-community/api.token.",
        "endpoints": [
            "/search",
            "/recent",
            "/meetings",
            "/dictations",
            "/memos",
            "/journal",
            "/tools",
            "/tools/call",
            "POST /tools/call",
            "POST /meetings/:id/refinement",
            "/ambient/timeline",
            "/ambient/usage",
            "/ambient/search"
        ]
    }))
}

async fn get_tools() -> Json<Value> {
    let tools = WorkspaceTools::all_tools();
    let count = tools.len();
    Json(json!({ "tools": tools, "count": count }))
}

fn call_tool(state: &ApiState, name: &str, args: &serde_json::Map<String, Value>) -> WorkspaceToolCallResult {
    let hipaa = state.hipaa_mode.read().map(|g| *g).unwrap_or(false);
    WorkspaceTools::handle_with_settings(
        name,
        args,
        &state.db_path,
        Some(&state.archive_dir),
        state.settings_path.as_deref(),
        hipaa,
    )
}

fn query_to_map(query: &HashMap<String, String>, drop_keys: &[&str], aliases: &[(&str, &str)]) -> serde_json::Map<String, Value> {
    let mut map = serde_json::Map::new();
    for (k, v) in query {
        if drop_keys.contains(&k.as_str()) {
            continue;
        }
        let target_key = aliases
            .iter()
            .find(|(from, _)| *from == k.as_str())
            .map(|(_, to)| *to)
            .unwrap_or(k.as_str());
        let parsed_val = if let Ok(n) = v.parse::<i64>() {
            json!(n)
        } else if v == "true" {
            json!(true)
        } else if v == "false" {
            json!(false)
        } else {
            json!(v)
        };
        map.insert(target_key.to_string(), parsed_val);
    }
    map
}

fn tool_response(res: WorkspaceToolCallResult) -> (StatusCode, Json<Value>) {
    let code = if res.is_error { StatusCode::BAD_REQUEST } else { StatusCode::OK };
    (
        code,
        Json(json!({
            "tool": res.tool_name,
            "isError": res.is_error,
            "payload": res.payload
        })),
    )
}

async fn get_tool_call(
    State(state): State<ApiState>,
    Query(query): Query<HashMap<String, String>>,
) -> (StatusCode, Json<Value>) {
    let Some(name) = query.get("name").filter(|s| !s.is_empty()) else {
        return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Missing required parameter: name" })));
    };
    if name == "save_meeting_refinement" {
        return (
            StatusCode::METHOD_NOT_ALLOWED,
            Json(json!({ "error": "Use POST /v1/tools/call or POST /v1/meetings/:id/refinement for write tools." })),
        );
    }
    let args = query_to_map(&query, &["name"], &[]);
    tool_response(call_tool(&state, name, &args))
}

async fn post_tool_call(
    State(state): State<ApiState>,
    Query(query): Query<HashMap<String, String>>,
    body: Bytes,
) -> (StatusCode, Json<Value>) {
    if body.len() > 4 * 1024 * 1024 {
        return (StatusCode::PAYLOAD_TOO_LARGE, Json(json!({ "error": "Request body too large" })));
    }
    let body_map: serde_json::Map<String, Value> = if body.is_empty() {
        serde_json::Map::new()
    } else {
        match serde_json::from_slice::<serde_json::Map<String, Value>>(&body) {
            Ok(m) => m,
            Err(_) => return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Invalid JSON body." }))),
        }
    };
    let name = body_map
        .get("name")
        .and_then(|v| v.as_str())
        .map(String::from)
        .or_else(|| query.get("name").cloned())
        .unwrap_or_default();
    if name.trim().is_empty() {
        return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Missing required parameter: name" })));
    }
    let args = body_map
        .get("arguments")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or(body_map);
    tool_response(call_tool(&state, &name, &args))
}

async fn get_search(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> (StatusCode, Json<Value>) {
    if query.get("q").map(String::as_str).unwrap_or("").is_empty() {
        return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Missing required parameter: q" })));
    }
    let args = query_to_map(&query, &[], &[("q", "query")]);
    let res = call_tool(&state, "search", &args);
    let results = res.payload["results"].as_array().cloned().unwrap_or_default();
    let count = results.len();
    (StatusCode::OK, Json(json!({ "results": results, "count": count })))
}

async fn get_recent(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "recent_activity", &args);
    let items = res.payload["items"].as_array().cloned().unwrap_or_default();
    let count = items.len();
    Json(json!({ "items": items, "count": count }))
}

async fn get_meetings(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "list_meetings", &args);
    let meetings = res.payload["meetings"].as_array().cloned().unwrap_or_default();
    let count = meetings.len();
    Json(json!({ "meetings": meetings, "count": count }))
}

async fn get_meeting_by_id(State(state): State<ApiState>, AxumPath(id): AxumPath<String>) -> (StatusCode, Json<Value>) {
    let mut args = serde_json::Map::new();
    args.insert("id".into(), json!(id));
    let res = call_tool(&state, "get_meeting", &args);
    let meeting = &res.payload["meeting"];
    if meeting.is_null() {
        (StatusCode::NOT_FOUND, Json(json!({ "error": "Meeting not found" })))
    } else {
        (StatusCode::OK, Json(meeting.clone()))
    }
}

async fn post_meeting_refinement(
    State(state): State<ApiState>,
    AxumPath(id): AxumPath<String>,
    body: Bytes,
) -> (StatusCode, Json<Value>) {
    let Ok(mut args) = serde_json::from_slice::<serde_json::Map<String, Value>>(&body) else {
        return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Invalid JSON body." })));
    };
    args.insert("id".into(), json!(id));
    tool_response(call_tool(&state, "save_meeting_refinement", &args))
}

async fn get_dictations(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "list_dictations", &args);
    let dictations = res.payload["dictations"].as_array().cloned().unwrap_or_default();
    let count = dictations.len();
    Json(json!({ "dictations": dictations, "count": count }))
}

async fn get_dictation_by_id(State(state): State<ApiState>, AxumPath(id): AxumPath<String>) -> (StatusCode, Json<Value>) {
    let mut args = serde_json::Map::new();
    args.insert("id".into(), json!(id));
    let res = call_tool(&state, "get_dictation", &args);
    let item = &res.payload["dictation"];
    if item.is_null() {
        (StatusCode::NOT_FOUND, Json(json!({ "error": "Dictation not found" })))
    } else {
        (StatusCode::OK, Json(item.clone()))
    }
}

async fn get_memos(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "list_memos", &args);
    let memos = res.payload["memos"].as_array().cloned().unwrap_or_default();
    let count = memos.len();
    Json(json!({ "memos": memos, "count": count }))
}

async fn get_memo_by_id(State(state): State<ApiState>, AxumPath(id): AxumPath<String>) -> (StatusCode, Json<Value>) {
    let mut args = serde_json::Map::new();
    args.insert("id".into(), json!(id));
    let res = call_tool(&state, "get_memo", &args);
    let item = &res.payload["memo"];
    if item.is_null() {
        (StatusCode::NOT_FOUND, Json(json!({ "error": "Memo not found" })))
    } else {
        (StatusCode::OK, Json(item.clone()))
    }
}

async fn get_journal(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> (StatusCode, Json<Value>) {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "get_journal", &args);
    let j = &res.payload["journal"];
    if j.is_null() {
        (StatusCode::NOT_FOUND, Json(json!({ "error": "No journal entry for that date." })))
    } else {
        (StatusCode::OK, Json(j.clone()))
    }
}

async fn get_ambient_timeline(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "ambient_timeline", &args);
    let items = res.payload["snapshots"].as_array().cloned().unwrap_or_default();
    let count = items.len();
    Json(json!({ "items": items, "count": count }))
}

async fn get_ambient_usage(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> Json<Value> {
    let args = query_to_map(&query, &[], &[]);
    let res = call_tool(&state, "ambient_app_usage", &args);
    let apps = res.payload["usage"].as_array().cloned().unwrap_or_default();
    let count = apps.len();
    Json(json!({ "apps": apps, "count": count }))
}

async fn get_ambient_search(State(state): State<ApiState>, Query(query): Query<HashMap<String, String>>) -> (StatusCode, Json<Value>) {
    if query.get("q").map(String::as_str).unwrap_or("").is_empty() {
        return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Missing required parameter: q" })));
    }
    let args = query_to_map(&query, &[], &[("q", "query")]);
    let res = call_tool(&state, "ambient_search", &args);
    let results = res.payload["results"].as_array().cloned().unwrap_or_default();
    let count = results.len();
    (StatusCode::OK, Json(json!({ "results": results, "count": count })))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::Request as HttpReq;
    use tower::ServiceExt;

    #[tokio::test]
    async fn enforces_bearer_auth_and_exposes_status_and_tools() {
        let dir = tempfile::tempdir().unwrap();
        let router = build_router(
            dir.path().join("missing.db"),
            dir.path().to_path_buf(),
            Arc::new(RwLock::new(false)),
            "secret-token-123".into(),
        );

        let status_resp = router
            .clone()
            .oneshot(HttpReq::builder().uri("/status").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(status_resp.status(), StatusCode::OK);

        let unauth_resp = router
            .clone()
            .oneshot(HttpReq::builder().uri("/v1/tools").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(unauth_resp.status(), StatusCode::UNAUTHORIZED);

        let auth_resp = router
            .oneshot(
                HttpReq::builder()
                    .uri("/v1/tools")
                    .header("Authorization", "Bearer secret-token-123")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(auth_resp.status(), StatusCode::OK);
    }
}
