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
use std::future::Future;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::futures::OwnedNotified;
use tokio::sync::Notify;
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
    pub settings_path: Option<PathBuf>,
    pub hipaa_mode: bool,
    pub secret_path_enabled: bool,
    pub bind_all_interfaces: bool,
    pub public_origin: Option<String>,
    pub port: u16,
    pub auth: Arc<MCPAuthManager>,
    pub on_clients_changed: Arc<dyn Fn() + Send + Sync>,
}

#[derive(Clone)]
struct MCPHttpState {
    db_path: PathBuf,
    archive_dir: PathBuf,
    settings_path: Option<PathBuf>,
    hipaa_mode: Arc<RwLock<bool>>,
    secret_path_enabled: Arc<AtomicBool>,
    revoked: Arc<AtomicBool>,
    public_origin: Arc<RwLock<Option<String>>>,
    local_port: u16,
    auth: Arc<MCPAuthManager>,
    on_clients_changed: Arc<dyn Fn() + Send + Sync>,
}

pub struct MCPHttpHandle {
    pub port: u16,
    pub bind_all_interfaces: bool,
    port_file: PathBuf,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    shutdown_done: Arc<(Mutex<bool>, Condvar)>,
    shutdown_notify: Arc<Notify>,
    revoked: Arc<AtomicBool>,
    cancel_notify: Arc<Notify>,
    hipaa_mode: Arc<RwLock<bool>>,
    secret_path_enabled: Arc<AtomicBool>,
    public_origin: Arc<RwLock<Option<String>>>,
}

impl Drop for MCPHttpHandle {
    fn drop(&mut self) {
        self.begin_shutdown();
        let _ = std::fs::remove_file(&self.port_file);
    }
}

impl MCPHttpHandle {
    fn begin_shutdown(&mut self) {
        self.revoked.store(true, Ordering::Release);
        self.set_hipaa_mode(true);
        self.cancel_notify.notify_waiters();
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
    }

    pub fn shutdown_and_wait(&mut self, timeout: Duration) -> bool {
        self.begin_shutdown();
        let mut finished = false;
        let (lock, cvar) = &*self.shutdown_done;
        if let Ok(mut done) = lock.lock() {
            let deadline = Instant::now() + timeout;
            while !*done {
                let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
                    break;
                };
                match cvar.wait_timeout(done, rem) {
                    Ok((guard, wait_res)) => {
                        done = guard;
                        if wait_res.timed_out() {
                            break;
                        }
                    }
                    Err(poisoned) => {
                        done = poisoned.into_inner().0;
                        break;
                    }
                }
            }
            finished = *done;
        }
        let _ = std::fs::remove_file(&self.port_file);
        finished
    }

    pub async fn shutdown_async(&mut self, timeout: Duration) -> bool {
        let notified = Arc::clone(&self.shutdown_notify).notified_owned();
        tokio::pin!(notified);
        notified.as_mut().enable();
        self.begin_shutdown();
        let already_done = self
            .shutdown_done
            .0
            .lock()
            .map(|d| *d)
            .unwrap_or(false);
        let finished = if already_done {
            true
        } else {
            tokio::time::timeout(timeout, notified).await.is_ok()
        };
        let _ = std::fs::remove_file(&self.port_file);
        finished
    }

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

fn bind_tcp_listener(bind_ip: [u8; 4], requested_port: u16) -> anyhow::Result<std::net::TcpListener> {
    let addr: SocketAddr = (bind_ip, requested_port).into();
    let mut last_err = None;
    for attempt in 0..5 {
        match std::net::TcpListener::bind(addr) {
            Ok(l) => return Ok(l),
            Err(err) if err.kind() == std::io::ErrorKind::AddrInUse && requested_port != 0 && attempt < 4 => {
                last_err = Some(err);
                std::thread::sleep(Duration::from_millis(30));
            }
            Err(err) => {
                last_err = Some(err);
                break;
            }
        }
    }
    if requested_port != 0 {
        return Ok(std::net::TcpListener::bind(SocketAddr::from((bind_ip, 0)))?);
    }
    Err(last_err
        .map(anyhow::Error::from)
        .unwrap_or_else(|| anyhow::anyhow!("Failed to bind MCP HTTP socket")))
}

struct CancelableStream {
    inner: TcpStream,
    revoked: Arc<AtomicBool>,
    notified: Pin<Box<OwnedNotified>>,
}

impl CancelableStream {
    fn is_aborted(&mut self, cx: &mut Context<'_>) -> bool {
        if Future::poll(self.notified.as_mut(), cx).is_ready() {
            return true;
        }
        self.revoked.load(Ordering::Acquire)
    }

    fn aborted_error() -> io::Error {
        io::Error::new(io::ErrorKind::ConnectionAborted, "MCP HTTP listener retired")
    }
}

impl AsyncRead for CancelableStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if self.is_aborted(cx) {
            return Poll::Ready(Err(Self::aborted_error()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for CancelableStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        if self.is_aborted(cx) {
            return Poll::Ready(Err(Self::aborted_error()));
        }
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        if self.is_aborted(cx) {
            return Poll::Ready(Err(Self::aborted_error()));
        }
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        if self.is_aborted(cx) {
            return Poll::Ready(Err(Self::aborted_error()));
        }
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bufs: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        if self.is_aborted(cx) {
            return Poll::Ready(Err(Self::aborted_error()));
        }
        Pin::new(&mut self.inner).poll_write_vectored(cx, bufs)
    }

    fn is_write_vectored(&self) -> bool {
        self.inner.is_write_vectored()
    }
}

struct CancelableListener {
    inner: TcpListener,
    revoked: Arc<AtomicBool>,
    cancel_notify: Arc<Notify>,
    restrict_to_private_peers: bool,
}

impl axum::serve::Listener for CancelableListener {
    type Io = CancelableStream;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        loop {
            let (stream, addr) = <TcpListener as axum::serve::Listener>::accept(&mut self.inner).await;
            if self.restrict_to_private_peers && !is_allowed_lan_peer_ip(addr.ip()) {
                drop(stream);
                continue;
            }
            return (
                CancelableStream {
                    inner: stream,
                    revoked: Arc::clone(&self.revoked),
                    notified: Box::pin(Arc::clone(&self.cancel_notify).notified_owned()),
                },
                addr,
            );
        }
    }

    fn local_addr(&self) -> io::Result<Self::Addr> {
        self.inner.local_addr()
    }
}

pub fn start_mcp_http_server_on(
    cfg: MCPHttpConfig,
    rt: &tokio::runtime::Handle,
) -> anyhow::Result<MCPHttpHandle> {
    let hipaa_arc = Arc::new(RwLock::new(cfg.hipaa_mode));
    let secret_path_arc = Arc::new(AtomicBool::new(cfg.secret_path_enabled));
    let revoked_arc = Arc::new(AtomicBool::new(false));
    let cancel_notify = Arc::new(Notify::new());
    let shutdown_notify = Arc::new(Notify::new());
    let public_origin_arc = Arc::new(RwLock::new(cfg.public_origin));

    let bind_ip = if cfg.bind_all_interfaces {
        [0, 0, 0, 0]
    } else {
        [127, 0, 0, 1]
    };
    let std_listener = bind_tcp_listener(bind_ip, cfg.port)?;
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
        settings_path: cfg.settings_path,
        hipaa_mode: hipaa_arc.clone(),
        secret_path_enabled: secret_path_arc.clone(),
        revoked: revoked_arc.clone(),
        public_origin: public_origin_arc.clone(),
        local_port: bound_port,
        auth: cfg.auth,
        on_clients_changed: cfg.on_clients_changed,
    };

    let app = build_mcp_router(state);
    let cancelable = CancelableListener {
        inner: listener,
        revoked: Arc::clone(&revoked_arc),
        cancel_notify: Arc::clone(&cancel_notify),
        restrict_to_private_peers: cfg.bind_all_interfaces,
    };
    let (tx, rx) = tokio::sync::oneshot::channel();
    let shutdown_done = Arc::new((Mutex::new(false), Condvar::new()));
    let done_signal = Arc::clone(&shutdown_done);
    let done_notify = Arc::clone(&shutdown_notify);
    rt.spawn(async move {
        let _ = axum::serve(cancelable, app)
            .with_graceful_shutdown(async move {
                let _ = rx.await;
            })
            .await;
        let (lock, cvar) = &*done_signal;
        if let Ok(mut done) = lock.lock() {
            *done = true;
            cvar.notify_all();
        }
        done_notify.notify_waiters();
    });

    Ok(MCPHttpHandle {
        port: bound_port,
        bind_all_interfaces: cfg.bind_all_interfaces,
        port_file,
        shutdown_tx: Some(tx),
        shutdown_done,
        shutdown_notify,
        revoked: revoked_arc,
        cancel_notify,
        hipaa_mode: hipaa_arc,
        secret_path_enabled: secret_path_arc,
        public_origin: public_origin_arc,
    })
}

async fn reject_if_revoked(
    State(state): State<MCPHttpState>,
    request: Request,
    next: Next,
) -> Response {
    if state.revoked.load(Ordering::Acquire) {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    }
    next.run(request).await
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
        .layer(middleware::from_fn_with_state(state.clone(), reject_if_revoked))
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
            "Authorization, X-API-Key, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version",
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

fn extract_auth_credential(headers: &HeaderMap) -> &str {
    if let Some(raw_auth) = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if raw_auth.len() >= 7 && raw_auth[..7].eq_ignore_ascii_case("bearer ") {
            let val = raw_auth[7..].trim();
            if !val.is_empty() {
                return val;
            }
        }
        if raw_auth.len() >= 7 && raw_auth[..7].eq_ignore_ascii_case("apikey ") {
            let val = raw_auth[7..].trim();
            if !val.is_empty() {
                return val;
            }
        }
    }
    if let Some(api_key) = headers
        .get("x-api-key")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return api_key;
    }
    ""
}

async fn post_mcp(State(state): State<MCPHttpState>, headers: HeaderMap, body: Bytes) -> Response {
    let credential = extract_auth_credential(&headers);
    let auth_result = state.auth.verify_bearer_or_oauth_token(credential);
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
        Json(json!({ "error": "Unauthorized. Pass X-API-Key: <api-key>, Authorization: Bearer <api-key>, or authenticate via OAuth 2.1." })),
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
    let mcp = MCPServer::with_settings_path(
        state.db_path.clone(),
        state.archive_dir.clone(),
        state.settings_path.clone(),
        hipaa,
    );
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
            if is_private_or_local_host(hostname) {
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

pub(crate) fn is_rfc1918_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168)
}

pub(crate) fn is_tailscale_cgnat(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    a == 100 && (64..=127).contains(&b)
}

fn is_allowed_lan_ipv4(ip: Ipv4Addr) -> bool {
    ip.is_loopback() || is_rfc1918_ipv4(ip) || is_tailscale_cgnat(ip) || ip.is_link_local()
}

fn is_allowed_lan_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(mapped) = ip.to_ipv4_mapped() {
        return is_allowed_lan_ipv4(mapped);
    }
    let seg0 = ip.segments()[0];
    ip.is_loopback() || (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80
}

pub(crate) fn is_allowed_lan_peer_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_allowed_lan_ipv4(v4),
        IpAddr::V6(v6) => is_allowed_lan_ipv6(v6),
    }
}

pub(crate) fn is_private_ipv4(ip: Ipv4Addr) -> bool {
    is_rfc1918_ipv4(ip) || is_tailscale_cgnat(ip) || ip.is_loopback()
}

pub(crate) fn is_private_or_local_host(hostname: &str) -> bool {
    let lower = hostname.to_ascii_lowercase();
    if is_loopback_host(&lower) || lower.ends_with(".local") {
        return true;
    }
    lower
        .parse::<Ipv4Addr>()
        .is_ok_and(is_private_ipv4)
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
            settings_path: None,
            hipaa_mode: hipaa.clone(),
            secret_path_enabled: secret_flag.clone(),
            revoked: Arc::new(AtomicBool::new(false)),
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

    #[tokio::test]
    async fn x_api_key_and_apikey_scheme_authenticate_and_cors_allows_header() {
        let (router, auth, _secret, _hipaa, _dir) = test_router(false, None);
        let api_key = auth.bearer_token();

        let ok_x = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("X-API-Key", &api_key)
                    .header("Content-Type", "application/json")
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(ok_x.status(), StatusCode::OK);

        let ok_scheme = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("Authorization", format!("ApiKey {api_key}"))
                    .header("Content-Type", "application/json")
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(ok_scheme.status(), StatusCode::OK);

        let unauth = router
            .clone()
            .oneshot(
                HttpReq::builder()
                    .method("POST")
                    .uri("/mcp")
                    .header("X-API-Key", "wrong-key")
                    .header("Content-Type", "application/json")
                    .body(Body::from(r#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauth.status(), StatusCode::UNAUTHORIZED);
        let unauth_body = String::from_utf8(
            axum::body::to_bytes(unauth.into_body(), 16384)
                .await
                .unwrap()
                .to_vec(),
        )
        .unwrap();
        assert!(unauth_body.contains("X-API-Key"));

        let opts = router
            .oneshot(
                HttpReq::builder()
                    .method("OPTIONS")
                    .uri("/mcp")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let allow_headers = opts
            .headers()
            .get("access-control-allow-headers")
            .unwrap()
            .to_str()
            .unwrap();
        assert!(allow_headers.contains("X-API-Key"));
    }

    #[test]
    fn private_and_tailscale_hosts_default_to_http_in_origin_derivation() {
        assert!(is_tailscale_cgnat(Ipv4Addr::new(100, 122, 15, 2)));
        assert!(!is_tailscale_cgnat(Ipv4Addr::new(100, 128, 0, 1)));
        assert!(is_private_or_local_host("192.168.1.42"));
        assert!(is_private_or_local_host("10.0.0.5"));
        assert!(is_private_or_local_host("100.122.15.2"));
        assert!(is_private_or_local_host("studio.local"));
        assert!(!is_private_or_local_host("example.com"));

        assert_eq!(
            derive_origin_from_parts(None, None, None, Some("192.168.1.42:19223"), 19223),
            "http://192.168.1.42:19223"
        );
        assert_eq!(
            derive_origin_from_parts(None, None, None, Some("100.122.15.2:19223"), 19223),
            "http://100.122.15.2:19223"
        );
        assert_eq!(
            derive_origin_from_parts(None, None, None, Some("studio.local:19223"), 19223),
            "http://studio.local:19223"
        );
        assert_eq!(
            derive_origin_from_parts(None, None, None, Some("voice.example.com"), 19223),
            "https://voice.example.com"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn bind_all_interfaces_server_starts_and_shuts_down() {
        let dir = tempfile::tempdir().unwrap();
        let auth = Arc::new(MCPAuthManager::new(dir.path()).unwrap());
        let mut handle = start_mcp_http_server(MCPHttpConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("missing.db"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            hipaa_mode: false,
            secret_path_enabled: false,
            bind_all_interfaces: true,
            public_origin: None,
            port: 0,
            auth,
            on_clients_changed: Arc::new(|| {}),
        })
        .await
        .unwrap();
        let port = handle.port;
        assert!(port > 0);
        assert!(handle.bind_all_interfaces);
        assert!(handle.shutdown_async(Duration::from_secs(2)).await);

        let rebound = TcpListener::bind(("0.0.0.0", port)).await.unwrap();
        drop(rebound);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn incomplete_connection_is_aborted_on_shutdown_and_retired_listener_rejects_requests() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let dir = tempfile::tempdir().unwrap();
        let auth = Arc::new(MCPAuthManager::new(dir.path()).unwrap());
        let api_key = auth.bearer_token();
        let mut handle = start_mcp_http_server(MCPHttpConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("missing.db"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            hipaa_mode: false,
            secret_path_enabled: false,
            bind_all_interfaces: true,
            public_origin: None,
            port: 0,
            auth,
            on_clients_changed: Arc::new(|| {}),
        })
        .await
        .unwrap();
        let port = handle.port;

        // Positive control: a complete authenticated request returns 200 before shutdown.
        let control_body = br#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#;
        let mut control_stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let control_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-API-Key: {api_key}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            control_body.len()
        );
        control_stream.write_all(control_req.as_bytes()).await.unwrap();
        control_stream.write_all(control_body).await.unwrap();
        control_stream.flush().await.unwrap();
        let mut control_buf = [0u8; 512];
        let n_control = tokio::time::timeout(Duration::from_secs(2), control_stream.read(&mut control_buf))
            .await
            .unwrap()
            .unwrap();
        let control_text = String::from_utf8_lossy(&control_buf[..n_control]);
        assert!(control_text.starts_with("HTTP/1.1 200"), "expected positive control 200, got: {control_text}");

        let part1 = r#"{"jsonrpc":"2.0","id":1,"#;
        let part2 = r#""method":"tools/list"}"#;
        let total_len = part1.len() + part2.len();
        let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let partial = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-API-Key: {api_key}\r\nContent-Type: application/json\r\nContent-Length: {total_len}\r\n\r\n{part1}"
        );
        stream.write_all(partial.as_bytes()).await.unwrap();
        stream.flush().await.unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;

        assert!(handle.shutdown_async(Duration::from_secs(2)).await);

        let _ = stream.write_all(part2.as_bytes()).await;
        let _ = stream.flush().await;
        let mut buf = [0u8; 512];
        let resp_text = match tokio::time::timeout(Duration::from_millis(500), stream.read(&mut buf)).await {
            Ok(Ok(n)) => String::from_utf8_lossy(&buf[..n]).to_string(),
            Ok(Err(_)) | Err(_) => String::new(),
        };
        assert!(
            !resp_text.starts_with("HTTP/1.1 200"),
            "retired listener must not serve 200 on surviving socket, got: {resp_text}"
        );
    }

    #[test]
    fn lan_peer_allowlist_and_rfc1918_reject_public_addresses() {
        assert!(is_rfc1918_ipv4(Ipv4Addr::new(10, 0, 0, 1)));
        assert!(is_rfc1918_ipv4(Ipv4Addr::new(172, 16, 5, 4)));
        assert!(is_rfc1918_ipv4(Ipv4Addr::new(172, 31, 255, 254)));
        assert!(!is_rfc1918_ipv4(Ipv4Addr::new(172, 32, 0, 1)));
        assert!(is_rfc1918_ipv4(Ipv4Addr::new(192, 168, 1, 20)));
        assert!(!is_rfc1918_ipv4(Ipv4Addr::new(100, 100, 100, 100)));
        assert!(!is_rfc1918_ipv4(Ipv4Addr::new(8, 8, 8, 8)));

        // Allowed LAN / Tailscale peers (IPv4, ULA/Tailscale IPv6, link-local, mapped private IPv4)
        assert!(is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::LOCALHOST)));
        assert!(is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::new(192, 168, 1, 10))));
        assert!(is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::new(100, 90, 1, 2))));
        assert!(is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::new(169, 254, 1, 2))));
        assert!(is_allowed_lan_peer_ip(IpAddr::V6(Ipv6Addr::LOCALHOST)));
        assert!(is_allowed_lan_peer_ip(IpAddr::V6("fd7a:115c:a1e0::1234".parse().unwrap())));
        assert!(is_allowed_lan_peer_ip(IpAddr::V6("fe80::1".parse().unwrap())));
        assert!(is_allowed_lan_peer_ip(IpAddr::V6("::ffff:192.168.1.50".parse().unwrap())));

        // Public IPv4, public IPv4-mapped IPv6, and global IPv6 must all be rejected.
        assert!(!is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::new(8, 8, 8, 8))));
        assert!(!is_allowed_lan_peer_ip(IpAddr::V4(Ipv4Addr::new(198, 51, 100, 10))));
        assert!(!is_allowed_lan_peer_ip(IpAddr::V6("::ffff:8.8.8.8".parse().unwrap())));
        assert!(!is_allowed_lan_peer_ip(IpAddr::V6("2001:4860:4860::8888".parse().unwrap())));
    }
}
