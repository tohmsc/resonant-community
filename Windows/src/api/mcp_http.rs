use crate::api::mcp_oauth::{MCPAuthManager, OAuthAuthorizeResponse};
use crate::api::mcp_server::{JSONRPCRequest, MCPServer};
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path as AxumPath, Query, Request, State};
use axum::http::header::{ALLOW, CACHE_CONTROL, CONTENT_TYPE, LOCATION};
use axum::http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{Html, IntoResponse, Json, Response};
use axum::routing::{get, post};
use axum::Router;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use tokio::net::TcpListener;
use url::Url;
use uuid::Uuid;

pub const DEFAULT_MCP_HTTP_PORT: u16 = 19223;
const MAX_MCP_BODY_BYTES: usize = 4 * 1024 * 1024;
const CONSENT_CSP: &str =
    "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'";

pub struct MCPHttpConfig {
    pub dot_resonant_dir: PathBuf,
    pub db_path: PathBuf,
    pub archive_dir: PathBuf,
    pub hipaa_mode: bool,
    pub secret_path_enabled: bool,
    pub public_origin: Option<String>,
    pub port: u16,
    pub auth: Arc<MCPAuthManager>,
    pub on_clients_changed: Arc<dyn Fn() + Send + Sync>,
}

#[derive(Clone)]
struct MCPHttpState {
    db_path: PathBuf,
    archive_dir: PathBuf,
    hipaa_mode: Arc<RwLock<bool>>,
    secret_path_enabled: Arc<AtomicBool>,
    public_origin: Arc<RwLock<Option<String>>>,
    local_port: u16,
    auth: Arc<MCPAuthManager>,
    on_clients_changed: Arc<dyn Fn() + Send + Sync>,
}

pub struct MCPHttpHandle {
    pub port: u16,
    port_file: PathBuf,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    hipaa_mode: Arc<RwLock<bool>>,
    secret_path_enabled: Arc<AtomicBool>,
    public_origin: Arc<RwLock<Option<String>>>,
}

impl Drop for MCPHttpHandle {
    fn drop(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        let _ = std::fs::remove_file(&self.port_file);
    }
}

impl MCPHttpHandle {
    pub fn set_hipaa_mode(&self, enabled: bool) {
        if let Ok(mut g) = self.hipaa_mode.write() {
            *g = enabled;
        }
    }

    pub fn set_secret_path_enabled(&self, enabled: bool) {
        self.secret_path_enabled.store(enabled, Ordering::Relaxed);
    }

    pub fn set_public_origin(&self, origin: Option<String>) {
        if let Ok(mut g) = self.public_origin.write() {
            *g = origin;
        }
    }
}

pub async fn start_mcp_http_server(cfg: MCPHttpConfig) -> anyhow::Result<MCPHttpHandle> {
    start_mcp_http_server_on(cfg, &tokio::runtime::Handle::current())
}

pub fn start_mcp_http_server_on(
    cfg: MCPHttpConfig,
    rt: &tokio::runtime::Handle,
) -> anyhow::Result<MCPHttpHandle> {
    let hipaa_arc = Arc::new(RwLock::new(cfg.hipaa_mode));
    let secret_path_arc = Arc::new(AtomicBool::new(cfg.secret_path_enabled));
    let public_origin_arc = Arc::new(RwLock::new(cfg.public_origin));

    let addr: SocketAddr = ([127, 0, 0, 1], cfg.port).into();
    let std_listener = match std::net::TcpListener::bind(addr) {
        Ok(l) => l,
        Err(_) => std::net::TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))?,
    };
    std_listener.set_nonblocking(true)?;
    let _rt_guard = rt.enter();
    let listener = TcpListener::from_std(std_listener)?;
    let bound_port = listener.local_addr()?.port();
    std::fs::create_dir_all(&cfg.dot_resonant_dir)?;
    let port_file = cfg.dot_resonant_dir.join("mcp-http.port");
    std::fs::write(&port_file, bound_port.to_string())?;

    let state = MCPHttpState {
        db_path: cfg.db_path,
        archive_dir: cfg.archive_dir,
        hipaa_mode: hipaa_arc.clone(),
        secret_path_enabled: secret_path_arc.clone(),
        public_origin: public_origin_arc.clone(),
        local_port: bound_port,
        auth: cfg.auth,
        on_clients_changed: cfg.on_clients_changed,
    };

    let app = build_mcp_router(state);
    let (tx, rx) = tokio::sync::oneshot::channel();
    rt.spawn(async move {
        let _ = axum::serve(listener, app)
            .with_graceful_shutdown(async move {
                let _ = rx.await;
            })
            .await;
    });

    Ok(MCPHttpHandle {
        port: bound_port,
        port_file,
        shutdown_tx: Some(tx),
        hipaa_mode: hipaa_arc,
        secret_path_enabled: secret_path_arc,
        public_origin: public_origin_arc,
    })
}

fn build_mcp_router(state: MCPHttpState) -> Router {
    Router::new()
        .route("/health", get(get_health))
        .route(
            "/.well-known/oauth-protected-resource",
            get(get_protected_resource),
        )
        .route(
            "/.well-known/oauth-protected-resource/mcp",
            get(get_protected_resource),
        )
        .route(
            "/.well-known/oauth-authorization-server",
            get(get_authorization_server),
        )
        .route("/oauth/mcp/register", post(post_oauth_register))
        .route(
            "/oauth/mcp/authorize",
            get(get_oauth_authorize).post(post_oauth_authorize),
        )
        .route("/oauth/mcp/token", post(post_oauth_token))
        .route(
            "/mcp",
            post(post_mcp).get(get_mcp_method_not_allowed).delete(delete_mcp),
        )
        .route(
            "/mcp/t/{token}",
            post(post_mcp_secret)
                .get(get_mcp_secret_method_not_allowed)
                .delete(delete_mcp_secret),
        )
        .layer(DefaultBodyLimit::max(MAX_MCP_BODY_BYTES + 1024))
        .layer(middleware::from_fn(cors_middleware))
        .with_state(state)
}

async fn cors_middleware(request: Request, next: Next) -> Response {
    if request.method() == Method::OPTIONS {
        let mut resp = StatusCode::NO_CONTENT.into_response();
        apply_cors_headers(resp.headers_mut());
        return resp;
    }
    let mut resp = next.run(request).await;
    apply_cors_headers(resp.headers_mut());
    resp
}

fn apply_cors_headers(headers: &mut HeaderMap) {
    headers.insert(
        HeaderName::from_static("access-control-allow-origin"),
        HeaderValue::from_static("*"),
    );
    headers.insert(
        HeaderName::from_static("access-control-allow-methods"),
        HeaderValue::from_static("GET, POST, DELETE, OPTIONS"),
    );
    headers.insert(
        HeaderName::from_static("access-control-allow-headers"),
        HeaderValue::from_static(
            "Authorization, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version",
        ),
    );
    headers.insert(
        HeaderName::from_static("access-control-expose-headers"),
        HeaderValue::from_static("Mcp-Session-Id, WWW-Authenticate"),
    );
}

async fn get_health() -> Json<Value> {
    Json(json!({ "ok": true, "server": "resonant-mcp" }))
}

async fn get_protected_resource(State(state): State<MCPHttpState>, headers: HeaderMap) -> Json<Value> {
    let origin = derive_request_origin(&state, &headers);
    Json(json!({
        "resource": format!("{origin}/mcp"),
        "authorization_servers": [origin],
        "bearer_methods_supported": ["header"],
        "scopes_supported": ["mcp"]
    }))
}

async fn get_authorization_server(
    State(state): State<MCPHttpState>,
    headers: HeaderMap,
) -> Json<Value> {
    let origin = derive_request_origin(&state, &headers);
    Json(json!({
        "issuer": origin,
        "authorization_endpoint": format!("{origin}/oauth/mcp/authorize"),
        "token_endpoint": format!("{origin}/oauth/mcp/token"),
        "registration_endpoint": format!("{origin}/oauth/mcp/register"),
        "response_types_supported": ["code"],
        "grant_types_supported": ["authorization_code"],
        "code_challenge_methods_supported": ["S256"],
        "token_endpoint_auth_methods_supported": ["none"],
        "scopes_supported": ["mcp"]
    }))
}

async fn post_oauth_register(State(state): State<MCPHttpState>, body: Bytes) -> Response {
    if body.len() > MAX_MCP_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "error": "Request body too large" })),
        )
            .into_response();
    }
    let (status, val) = state.auth.handle_register(&body);
    (status, Json(val)).into_response()
}

async fn get_oauth_authorize(
    State(state): State<MCPHttpState>,
    Query(query): Query<HashMap<String, String>>,
) -> Response {
    authorize_response_to_axum(state.auth.handle_authorize_get(&query))
}

async fn post_oauth_authorize(State(state): State<MCPHttpState>, body: Bytes) -> Response {
    if body.len() > MAX_MCP_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "error": "Request body too large" })),
        )
            .into_response();
    }
    authorize_response_to_axum(state.auth.handle_authorize_post(&body))
}

fn authorize_response_to_axum(resp: OAuthAuthorizeResponse) -> Response {
    match resp {
        OAuthAuthorizeResponse::Html { status, html } => {
            let mut r = (status, Html(html)).into_response();
            let h = r.headers_mut();
            h.insert(
                HeaderName::from_static("content-security-policy"),
                HeaderValue::from_static(CONSENT_CSP),
            );
            h.insert(
                HeaderName::from_static("x-frame-options"),
                HeaderValue::from_static("DENY"),
            );
            h.insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            r
        }
        OAuthAuthorizeResponse::Redirect { location } => {
            let Ok(val) = HeaderValue::from_str(&location) else {
                return (StatusCode::BAD_REQUEST, "Invalid redirect URI").into_response();
            };
            let mut r = StatusCode::FOUND.into_response();
            r.headers_mut().insert(LOCATION, val);
            r.headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            r
        }
        OAuthAuthorizeResponse::BadRequest { status, error } => {
            let mut r = (status, Json(json!({ "error": "invalid_request", "error_description": error }))).into_response();
            r.headers_mut()
                .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
            r
        }
    }
}

async fn post_oauth_token(
    State(state): State<MCPHttpState>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if body.len() > MAX_MCP_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "error": "Request body too large" })),
        )
            .into_response();
    }
    let content_type = headers.get(CONTENT_TYPE).and_then(|v| v.to_str().ok());
    let (status, val, created) = state.auth.handle_token(content_type, &body);
    if created.is_some() {
        (state.on_clients_changed)();
    }
    let mut r = (status, Json(val)).into_response();
    r.headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    r
}

async fn get_mcp_method_not_allowed() -> Response {
    method_not_allowed_mcp()
}

async fn delete_mcp() -> StatusCode {
    StatusCode::NO_CONTENT
}

async fn post_mcp(State(state): State<MCPHttpState>, headers: HeaderMap, body: Bytes) -> Response {
    let bearer = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer ").or_else(|| s.strip_prefix("bearer ")))
        .map(str::trim)
        .unwrap_or("");
    let auth_result = state.auth.verify_bearer_or_oauth_token(bearer);
    if !auth_result.authorized {
        return unauthorized_mcp_response(&state, &headers);
    }
    if auth_result.client_updated {
        (state.on_clients_changed)();
    }
    execute_mcp_post(&state, &headers, &body)
}

async fn get_mcp_secret_method_not_allowed(
    State(state): State<MCPHttpState>,
    headers: HeaderMap,
    AxumPath(token): AxumPath<String>,
) -> Response {
    if let Some(err) = verify_secret_path(&state, &headers, &token) {
        return err;
    }
    method_not_allowed_mcp()
}

async fn delete_mcp_secret(
    State(state): State<MCPHttpState>,
    headers: HeaderMap,
    AxumPath(token): AxumPath<String>,
) -> Response {
    if let Some(err) = verify_secret_path(&state, &headers, &token) {
        return err;
    }
    StatusCode::NO_CONTENT.into_response()
}

async fn post_mcp_secret(
    State(state): State<MCPHttpState>,
    headers: HeaderMap,
    AxumPath(token): AxumPath<String>,
    body: Bytes,
) -> Response {
    if let Some(err) = verify_secret_path(&state, &headers, &token) {
        return err;
    }
    execute_mcp_post(&state, &headers, &body)
}

fn verify_secret_path(state: &MCPHttpState, headers: &HeaderMap, token: &str) -> Option<Response> {
    if !state.secret_path_enabled.load(Ordering::Relaxed) {
        return Some((StatusCode::NOT_FOUND, Json(json!({ "error": "Not found" }))).into_response());
    }
    if !state.auth.verify_secret_path_token(token) {
        return Some(unauthorized_mcp_response(state, headers));
    }
    None
}

fn method_not_allowed_mcp() -> Response {
    let mut r = (
        StatusCode::METHOD_NOT_ALLOWED,
        Json(json!({ "error": "Method not allowed. Use POST /mcp for JSON-RPC requests." })),
    )
        .into_response();
    r.headers_mut()
        .insert(ALLOW, HeaderValue::from_static("POST, DELETE, OPTIONS"));
    r
}

fn unauthorized_mcp_response(state: &MCPHttpState, headers: &HeaderMap) -> Response {
    let origin = derive_request_origin(state, headers);
    let www_auth = format!(
        "Bearer realm=\"resonant-mcp\", resource_metadata=\"{origin}/.well-known/oauth-protected-resource\""
    );
    let mut r = (
        StatusCode::UNAUTHORIZED,
        Json(json!({ "error": "Unauthorized. Authenticate via OAuth 2.1 or pass Authorization: Bearer <token>." })),
    )
        .into_response();
    if let Ok(val) = HeaderValue::from_str(&www_auth) {
        r.headers_mut()
            .insert(axum::http::header::WWW_AUTHENTICATE, val);
    }
    r
}

fn execute_mcp_post(state: &MCPHttpState, headers: &HeaderMap, body: &Bytes) -> Response {
    if body.len() > MAX_MCP_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "error": "Request body too large" })),
        )
            .into_response();
    }

    let Ok(parsed) = serde_json::from_slice::<Value>(body) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({
                "jsonrpc": "2.0",
                "id": null,
                "error": { "code": -32700, "message": "Parse error" }
            })),
        )
            .into_response();
    };

    let hipaa = state.hipaa_mode.read().map(|g| *g).unwrap_or(false);
    let mcp = MCPServer::new(state.db_path.clone(), state.archive_dir.clone(), hipaa);
    let incoming_session_id = headers
        .get("mcp-session-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| {
            !s.is_empty() && s.len() <= 128 && s.bytes().all(|b| b.is_ascii() && !b.is_ascii_control())
        })
        .map(str::to_string);

    let (response_json, saw_initialize) = match parsed {
        Value::Array(items) => {
            if items.is_empty() {
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({
                        "jsonrpc": "2.0",
                        "id": null,
                        "error": { "code": -32600, "message": "Invalid Request" }
                    })),
                )
                    .into_response();
            }
            let mut responses = Vec::new();
            let mut init_seen = false;
            for item in items {
                match serde_json::from_value::<JSONRPCRequest>(item) {
                    Ok(req) => {
                        if req.method == "initialize" {
                            init_seen = true;
                        }
                        if let Some(resp) = mcp.dispatch_http(&req) {
                            if let Ok(v) = serde_json::to_value(resp) {
                                responses.push(v);
                            }
                        }
                    }
                    Err(_) => {
                        responses.push(json!({
                            "jsonrpc": "2.0",
                            "id": null,
                            "error": { "code": -32600, "message": "Invalid Request" }
                        }));
                    }
                }
            }
            if responses.is_empty() {
                return StatusCode::ACCEPTED.into_response();
            }
            (Value::Array(responses), init_seen)
        }
        Value::Object(_) => match serde_json::from_value::<JSONRPCRequest>(parsed) {
            Ok(req) => {
                let init_seen = req.method == "initialize";
                match mcp.dispatch_http(&req) {
                    Some(resp) => match serde_json::to_value(resp) {
                        Ok(v) => (v, init_seen),
                        Err(_) => {
                            return (
                                StatusCode::INTERNAL_SERVER_ERROR,
                                Json(json!({
                                    "jsonrpc": "2.0",
                                    "id": null,
                                    "error": { "code": -32603, "message": "Serialization failed" }
                                })),
                            )
                                .into_response();
                        }
                    },
                    None => return StatusCode::ACCEPTED.into_response(),
                }
            }
            Err(_) => {
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({
                        "jsonrpc": "2.0",
                        "id": null,
                        "error": { "code": -32600, "message": "Invalid Request" }
                    })),
                )
                    .into_response();
            }
        },
        _ => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "jsonrpc": "2.0",
                    "id": null,
                    "error": { "code": -32600, "message": "Invalid Request" }
                })),
            )
                .into_response();
        }
    };

    let mut r = (StatusCode::OK, Json(response_json)).into_response();
    if saw_initialize || incoming_session_id.is_some() {
        let session_id = incoming_session_id.unwrap_or_else(|| Uuid::new_v4().to_string());
        if let Ok(val) = HeaderValue::from_str(&session_id) {
            r.headers_mut()
                .insert(HeaderName::from_static("mcp-session-id"), val);
        }
    }
    r
}

fn derive_request_origin(state: &MCPHttpState, headers: &HeaderMap) -> String {
    let configured = state.public_origin.read().ok().and_then(|g| g.clone());
    derive_origin_from_parts(
        configured.as_deref(),
        headers.get("x-forwarded-proto").and_then(|v| v.to_str().ok()),
        headers.get("x-forwarded-host").and_then(|v| v.to_str().ok()),
        headers.get(axum::http::header::HOST).and_then(|v| v.to_str().ok()),
        state.local_port,
    )
}

pub(crate) fn derive_origin_from_parts(
    configured_origin: Option<&str>,
    forwarded_proto: Option<&str>,
    forwarded_host: Option<&str>,
    host: Option<&str>,
    local_port: u16,
) -> String {
    let sanitized_proto = forwarded_proto
        .and_then(|p| p.split(',').next())
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .filter(|p| p == "https" || p == "http");

    let sanitized_host = forwarded_host
        .and_then(|h| h.split(',').next())
        .or(host)
        .and_then(sanitize_authority);

    if let Some(orig) = configured_origin {
        if let Ok(parsed) = Url::parse(orig) {
            let orig_host = parsed.host_str().unwrap_or("");
            if let Some(ref req_host) = sanitized_host {
                let req_hostname = authority_hostname(req_host);
                if req_hostname.eq_ignore_ascii_case(orig_host)
                    || (sanitized_proto.as_deref() == Some("https") && is_loopback_host(req_hostname))
                {
                    return orig.to_string();
                }
            } else if sanitized_proto.as_deref() == Some("https") {
                return orig.to_string();
            }
        }
    }

    if let Some(authority) = sanitized_host {
        let hostname = authority_hostname(&authority);
        let scheme = sanitized_proto.unwrap_or_else(|| {
            if is_loopback_host(hostname) {
                "http".to_string()
            } else {
                "https".to_string()
            }
        });
        return format!("{scheme}://{authority}");
    }

    format!("http://127.0.0.1:{local_port}")
}

fn sanitize_authority(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 255 {
        return None;
    }
    if trimmed.bytes().any(|b| {
        b.is_ascii_control()
            || b.is_ascii_whitespace()
            || matches!(b, b'/' | b'\\' | b'@' | b'?' | b'#')
    }) {
        return None;
    }
    let test_url = Url::parse(&format!("http://{trimmed}/")).ok()?;
    let host = test_url.host_str()?;
    if host.is_empty() {
        return None;
    }
    Some(trimmed.to_string())
}

fn authority_hostname(authority: &str) -> &str {
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            return &authority[..=end + 1];
        }
    }
    authority.split(':').next().unwrap_or(authority)
}

fn is_loopback_host(hostname: &str) -> bool {
    matches!(
        hostname.to_ascii_lowercase().as_str(),
        "localhost" | "127.0.0.1" | "::1" | "[::1]"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::Request as HttpReq;
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine as _;
    use sha2::{Digest, Sha256};
    use tower::ServiceExt;

    fn test_router(
        secret_path_enabled: bool,
        public_origin: Option<&str>,
    ) -> (Router, Arc<MCPAuthManager>, Arc<AtomicBool>, Arc<RwLock<bool>>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let auth = Arc::new(MCPAuthManager::new(dir.path()).unwrap());
        let secret_flag = Arc::new(AtomicBool::new(secret_path_enabled));
        let hipaa = Arc::new(RwLock::new(false));
        let state = MCPHttpState {
            db_path: dir.path().join("missing.db"),
            archive_dir: dir.path().to_path_buf(),
            hipaa_mode: hipaa.clone(),
            secret_path_enabled: secret_flag.clone(),
            public_origin: Arc::new(RwLock::new(public_origin.map(str::to_string))),
            local_port: DEFAULT_MCP_HTTP_PORT,
            auth: auth.clone(),
            on_clients_changed: Arc::new(|| {}),
        };
        (build_mcp_router(state), auth, secret_flag, hipaa, dir)
    }

    #[tokio::test]
    async fn health_cors_and_oauth_discovery_and_mcp_roundtrip() {
        let (router, auth, secret_flag, _hipaa, _dir) =
            test_router(false, Some("https://voice.example.trycloudflare.com"));

        // Unauthenticated health succeeds
        let health = router
            .clone()
            .oneshot(HttpReq::builder().uri("/health").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(health.status(), StatusCode::OK);

        // Unauthenticated POST /mcp returns 401 with WWW-Authenticate resource_metadata
        let unauth = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("Host", "voice.example.trycloudflare.com")
                    .header("X-Forwarded-Proto", "https")
                    .header("Content-Type", "application/json")
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauth.status(), StatusCode::UNAUTHORIZED);
        let www_auth = unauth
            .headers()
            .get("www-authenticate")
            .unwrap()
            .to_str()
            .unwrap();
        assert!(www_auth.contains("https://voice.example.trycloudflare.com/.well-known/oauth-protected-resource"));

        // Well-known metadata reflects forwarded public origin
        let wk = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .uri("/.well-known/oauth-protected-resource")
                    .header("Host", "voice.example.trycloudflare.com")
                    .header("X-Forwarded-Proto", "https")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(wk.status(), StatusCode::OK);
        let wk_bytes = axum::body::to_bytes(wk.into_body(), 16384).await.unwrap();
        let wk_json: Value = serde_json::from_slice(&wk_bytes).unwrap();
        assert_eq!(
            wk_json["resource"],
            "https://voice.example.trycloudflare.com/mcp"
        );

        // OPTIONS CORS preflight
        let preflight = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("OPTIONS")
                    .uri("/mcp")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(preflight.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            preflight.headers().get("access-control-allow-origin").unwrap(),
            "*"
        );

        // GET /mcp -> 405 with Allow header; DELETE /mcp -> 204
        let get_mcp = router
            .clone()
            .oneshot(HttpReq::builder().uri("/mcp").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(get_mcp.status(), StatusCode::METHOD_NOT_ALLOWED);
        assert!(get_mcp
            .headers()
            .get("allow")
            .unwrap()
            .to_str()
            .unwrap()
            .contains("POST"));

        let del_mcp = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("DELETE")
                    .uri("/mcp")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(del_mcp.status(), StatusCode::NO_CONTENT);

        // Authenticated initialize + notification + batch
        let bearer = auth.bearer_token();
        let init_resp = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("Authorization", format!("Bearer {bearer}"))
                    .header("Content-Type", "application/json")
                    .body(Body::from(
                        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(init_resp.status(), StatusCode::OK);
        assert!(init_resp.headers().get("mcp-session-id").is_some());
        let init_bytes = axum::body::to_bytes(init_resp.into_body(), 16384).await.unwrap();
        let init_json: Value = serde_json::from_slice(&init_bytes).unwrap();
        assert_eq!(init_json["result"]["protocolVersion"], "2025-06-18");

        let notif_resp = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("Authorization", format!("Bearer {bearer}"))
                    .header("Content-Type", "application/json")
                    .body(Body::from(
                        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(notif_resp.status(), StatusCode::ACCEPTED);

        // Secret path is 404 while disabled, works when opted in
        let sp_off = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri(format!("/mcp/t/{bearer}"))
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(sp_off.status(), StatusCode::NOT_FOUND);

        secret_flag.store(true, Ordering::Relaxed);
        let sp_on = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri(format!("/mcp/t/{bearer}"))
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(sp_on.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn full_http_oauth_end_to_end_authorizes_mcp_calls() {
        let (router, auth, _flag, _hipaa, _dir) = test_router(false, None);

        // 1. Dynamic client registration
        let reg = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/oauth/mcp/register")
                    .header("Content-Type", "application/json")
                    .body(Body::from(
                        r#"{"client_name":"ChatGPT","redirect_uris":["https://chatgpt.com/connector_platform_oauth_redirect"]}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(reg.status(), StatusCode::CREATED);
        let reg_val: Value =
            serde_json::from_slice(&axum::body::to_bytes(reg.into_body(), 16384).await.unwrap())
                .unwrap();
        let client_id = reg_val["client_id"].as_str().unwrap().to_string();

        // 2. Authorize GET
        let verifier = "M25iVXpKU3puUjFaYWg3T1NDTDQtcW1ROUY5YXlwalNoc0hhakxifmZHag";
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        let auth_uri = format!(
            "/oauth/mcp/authorize?client_id={}&redirect_uri={}&response_type=code&code_challenge={}&code_challenge_method=S256&state=st9",
            url::form_urlencoded::byte_serialize(client_id.as_bytes()).collect::<String>(),
            url::form_urlencoded::byte_serialize(b"https://chatgpt.com/connector_platform_oauth_redirect").collect::<String>(),
            challenge
        );
        let get_auth = router
            .clone()
            .oneshot(HttpReq::builder().uri(&auth_uri).body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(get_auth.status(), StatusCode::OK);
        assert!(get_auth.headers().get("content-security-policy").is_some());
        let html = String::from_utf8(
            axum::body::to_bytes(get_auth.into_body(), 65536)
                .await
                .unwrap()
                .to_vec(),
        )
        .unwrap();
        let marker = "name=\"auth_req\" value=\"";
        let s = html.find(marker).unwrap() + marker.len();
        let e = html[s..].find('"').unwrap() + s;
        let auth_req = &html[s..e];

        // 3. Authorize POST with pairing code
        let post_body = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("auth_req", auth_req)
            .append_pair("pairing_code", &auth.pairing_code())
            .append_pair("decision", "approve")
            .finish();
        let post_auth = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/oauth/mcp/authorize")
                    .header("Content-Type", "application/x-www-form-urlencoded")
                    .body(Body::from(post_body))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(post_auth.status(), StatusCode::FOUND);
        let loc = post_auth.headers().get("location").unwrap().to_str().unwrap();
        let code = Url::parse(loc)
            .unwrap()
            .query_pairs()
            .find(|(k, _)| k == "code")
            .unwrap()
            .1
            .into_owned();

        // 4. Token exchange
        let tok_body = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("grant_type", "authorization_code")
            .append_pair("code", &code)
            .append_pair("client_id", &client_id)
            .append_pair(
                "redirect_uri",
                "https://chatgpt.com/connector_platform_oauth_redirect",
            )
            .append_pair("code_verifier", verifier)
            .finish();
        let tok_resp = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/oauth/mcp/token")
                    .header("Content-Type", "application/x-www-form-urlencoded")
                    .body(Body::from(tok_body))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(tok_resp.status(), StatusCode::OK);
        let tok_val: Value =
            serde_json::from_slice(&axum::body::to_bytes(tok_resp.into_body(), 16384).await.unwrap())
                .unwrap();
        let access_token = tok_val["access_token"].as_str().unwrap().to_string();

        // 5. Call /mcp using the issued OAuth token
        let mcp_resp = router
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("Authorization", format!("Bearer {access_token}"))
                    .header("Content-Type", "application/json")
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(mcp_resp.status(), StatusCode::OK);
    }

    #[test]
    fn origin_derivation_blocks_injection_and_preserves_tunnel_port() {
        assert_eq!(
            derive_origin_from_parts(
                Some("https://mymac.tailnet.ts.net:8443"),
                Some("https"),
                Some("mymac.tailnet.ts.net"),
                None,
                19223
            ),
            "https://mymac.tailnet.ts.net:8443"
        );
        assert_eq!(
            derive_origin_from_parts(
                None,
                Some("https"),
                Some("evil.com/path"),
                Some("127.0.0.1:19223"),
                19223
            ),
            "http://127.0.0.1:19223"
        );
    }
}
