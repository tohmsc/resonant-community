use std::collections::HashMap;
use std::io::Write;
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Json};
use axum::routing::post;
use axum::Router;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use url::Url;
use uuid::Uuid;

use crate::settings::key_hint;
use super::stream::{parse_json_event, scrub_credentials, CommandStreamEvent};
use super::{
    validate_webhook_url, webhook_endpoint_origin, CommandWebhookAuthMode,
    CommandWebhookPayloadFormat, CommandWebhookPreset,
};

const PAIRING_TTL: Duration = Duration::from_secs(10 * 60);
const RUN_CALLBACK_TTL: Duration = Duration::from_secs(150);
const MAX_PAIRING_BODY_BYTES: usize = 32 * 1024;
const MAX_RUN_EVENT_BODY_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CommandPairingPayload {
    pub session_id: String,
    pub preset: String,
    pub name: String,
    pub url: String,
    pub auth_mode: String,
    pub auth_header_name: Option<String>,
    pub signature_prefix: Option<String>,
    pub payload_format: String,
    pub trigger_prefix: Option<String>,
    pub include_context: bool,
    pub has_secret: bool,
    pub secret_hint: Option<String>,
    pub source: String,
    pub host: Option<String>,
    pub verified_session: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PairingStartInfo {
    pub session_id: String,
    pub nonce: String,
    pub preset: String,
    pub callback_url: String,
    pub deep_link_url: String,
    pub instructions: String,
    pub expires_at: String,
}

#[derive(Debug, Clone)]
struct PairingSession {
    session_id: String,
    nonce: String,
    preset: CommandWebhookPreset,
    expires_at: Instant,
}

#[derive(Debug, Clone)]
struct PendingPairing {
    payload: CommandPairingPayload,
    secret: Option<String>,
    expires_at: Instant,
}

struct ActiveRunCallback {
    token: String,
    secrets: Vec<String>,
    tx: mpsc::UnboundedSender<CommandStreamEvent>,
    expires_at: Instant,
}

struct InnerState {
    user_dir: PathBuf,
    internal_token: String,
    port: Option<u16>,
    active_session: Option<PairingSession>,
    pending_pairing: Option<PendingPairing>,
    last_error: Option<String>,
    active_runs: HashMap<String, ActiveRunCallback>,
    on_paired: Option<Arc<dyn Fn(CommandPairingPayload) + Send + Sync>>,
    on_deeplink_url: Option<Arc<dyn Fn(String) + Send + Sync>>,
}

pub struct CommandCallbackCoordinator {
    inner: Arc<Mutex<InnerState>>,
    server_init_lock: AsyncMutex<()>,
    shutdown_tx: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
}

impl Drop for CommandCallbackCoordinator {
    fn drop(&mut self) {
        if let Ok(mut tx) = self.shutdown_tx.lock() {
            if let Some(sender) = tx.take() {
                let _ = sender.send(());
            }
        }
        if let Ok(guard) = self.inner.lock() {
            let _ = std::fs::remove_file(guard.user_dir.join("command-callback.port"));
            let _ = std::fs::remove_file(guard.user_dir.join("command-callback.token"));
        }
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn make_random_token() -> String {
    format!(
        "{}{}",
        Uuid::new_v4().simple(),
        Uuid::new_v4().simple()
    )
}

fn default_preset_meta(preset: CommandWebhookPreset) -> (&'static str, CommandWebhookAuthMode, CommandWebhookPayloadFormat) {
    match preset {
        CommandWebhookPreset::Grokbot => ("GrokBot", CommandWebhookAuthMode::Bearer, CommandWebhookPayloadFormat::Text),
        CommandWebhookPreset::Openclaw => ("OpenClaw", CommandWebhookAuthMode::Bearer, CommandWebhookPayloadFormat::Message),
        CommandWebhookPreset::AgentThread => ("Coding Agent", CommandWebhookAuthMode::None, CommandWebhookPayloadFormat::Text),
        CommandWebhookPreset::Custom => ("Custom Webhook", CommandWebhookAuthMode::Hmac, CommandWebhookPayloadFormat::Envelope),
    }
}

pub fn infer_preset_for_url(raw: &str) -> Option<CommandWebhookPreset> {
    let (parsed, _, is_localhost) = validate_webhook_url(raw).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    let path = parsed.path().to_ascii_lowercase();
    if ((host == "api2.cursor.sh" || host.ends_with(".cursor.sh"))
        && path.starts_with("/automations/webhook"))
        || host == "hooks.grok.com"
        || host.ends_with(".grok.com")
    {
        return Some(CommandWebhookPreset::Grokbot);
    }
    if is_localhost && (path.contains("/hooks/agent") || parsed.port() == Some(18789)) {
        return Some(CommandWebhookPreset::Openclaw);
    }
    None
}

pub fn build_agent_setup_instructions(
    preset: CommandWebhookPreset,
    callback_url: &str,
    deep_link_url: &str,
    compact: bool,
) -> String {
    let (default_name, default_auth, default_payload) = default_preset_meta(preset);
    let label = match preset {
        CommandWebhookPreset::Grokbot => "GrokBot",
        CommandWebhookPreset::Openclaw => "OpenClaw",
        CommandWebhookPreset::AgentThread => "Agent",
        CommandWebhookPreset::Custom => "Custom",
    };
    let payload_key = match default_payload {
        CommandWebhookPayloadFormat::Message => r#"{"message": "..."}"#,
        CommandWebhookPayloadFormat::Envelope => {
            r#"{"event":"command.triggered","text":"...","callback":{"url":"...","token":"..."}}"#
        }
        _ => r#"{"text": "..."}"#,
    };

    if preset == CommandWebhookPreset::Grokbot {
        let encoded_name = urlencoding_minimal(default_name);
        if compact {
            let mut line = format!(
                "Connect this GrokBot webhook to Resonant. Resonant POSTs JSON {{\"text\":\"...\"}} with Bearer auth and treats HTTP 200 as delivered (no streaming or reply body needed). Do not include the webhook key in chat or the link. Reply with 2 short steps: (1) tell me to copy my Webhook key from the Webhook key field first, then (2) give me this link to reopen Resonant: {deep_link_url}&url=<encoded_webhook_url>&name={encoded_name} (or if custom links aren't clickable: {callback_url}?url=<encoded_webhook_url>&preset=grokbot&name={encoded_name})."
            );
            if line.chars().count() > 920 {
                let truncated: String = line.chars().take(917).collect();
                line = format!("{truncated}...");
            }
            return line;
        }

        return format!(
            "Connect GrokBot to Resonant Command Mode:\n\n\
1. Outbound trigger from Resonant\n\
   - Resonant sends HTTP POST JSON {{\"text\": \"...\"}} with Authorization: Bearer <key> to your webhook URL.\n\
   - HTTP 200 is treated as delivered (no streaming or reply body is expected).\n\n\
2. Finish setup & reopen Resonant\n\
   - Never put the webhook key in chat or inside the link.\n\
   - Reply with 2 short steps:\n\
     1) Tell me to copy the Webhook key from the Webhook key field first.\n\
     2) Give me this clickable link to reopen Resonant:\n\
        {deep_link_url}&url=<URL-encoded webhook URL>&name={encoded_name}\n\
        or if custom-scheme links aren't clickable:\n\
        {callback_url}?url=<URL-encoded webhook URL>&preset=grokbot&name={encoded_name}"
        );
    }

    if compact {
        let mut line = format!(
            "Connect this {label} webhook to Resonant Command Mode. \
Resonant POSTs JSON {payload_key} with auth. \
Stream SSE/NDJSON {{\"type\":\"step\",\"text\":\"<note>\"}} then {{\"type\":\"done\",\"text\":\"<reply>\"}} (or JSON {{\"reply\":\"...\"}}), {} \
To finish & reopen Resonant: POST {callback_url} JSON {{\"name\":\"{default_name}\",\"preset\":\"{}\",\"url\":\"<webhook_url>\",\"authMode\":\"{}\",\"secret\":\"<key>\",\"payloadFormat\":\"{}\"}}; \
or give me this link: {deep_link_url}&url=<encoded_webhook_url>&name={}&auth={}",
            if preset == CommandWebhookPreset::Openclaw {
                "or POST updates to X-Resonant-Callback-Url with Bearer X-Resonant-Callback-Token."
            } else {
                "for live pill notes."
            },
            preset.wire(),
            default_auth.wire(),
            default_payload.wire(),
            urlencoding_minimal(default_name),
            default_auth.wire(),
        );
        if line.chars().count() > 920 {
            let truncated: String = line.chars().take(917).collect();
            line = format!("{truncated}...");
        }
        return line;
    }

    format!(
        "Connect {label} to Resonant Command Mode:\n\n\
1. Outbound trigger from Resonant\n\
   - Resonant sends HTTP POST JSON {payload_key} to your webhook URL.\n\n\
2. Live status notes & replies (optional, recommended)\n\
   - Stream SSE (text/event-stream) or NDJSON frames from your webhook response:\n\
     {{\"type\": \"step\", \"text\": \"Short progress note...\"}}\n\
     {{\"type\": \"done\", \"text\": \"Final reply\"}}\n\
   - Or return a single JSON object {{\"reply\": \"...\"}}.\n\
   - For local async agents, Resonant also passes X-Resonant-Callback-Url and X-Resonant-Callback-Token headers on each run so you can POST step/done events there.\n\n\
3. Finish setup & reopen Resonant\n\
   - If you can make an HTTP request, POST this local pairing URL with JSON:\n\
     POST {callback_url}\n\
     {{\n\
       \"name\": \"{default_name}\",\n\
       \"preset\": \"{}\",\n\
       \"url\": \"<your https:// or http://localhost webhook URL>\",\n\
       \"authMode\": \"{}\",\n\
       \"secret\": \"<webhook bearer token or key, if required>\",\n\
       \"payloadFormat\": \"{}\"\n\
     }}\n\
   - Otherwise (chat-only agents), return a clickable link that reopens Resonant:\n\
     {deep_link_url}&url=<URL-encoded webhook URL>&name={}&auth={}\n\
     or if custom-scheme links are stripped by the chat UI:\n\
     {callback_url}?url=<URL-encoded webhook URL>&name={}&auth={}\n\
     (plus the webhook key separately so the user can paste it safely).",
        preset.wire(),
        default_auth.wire(),
        default_payload.wire(),
        urlencoding_minimal(default_name),
        default_auth.wire(),
        urlencoding_minimal(default_name),
        default_auth.wire(),
    )
}

fn urlencoding_minimal(raw: &str) -> String {
    url::form_urlencoded::byte_serialize(raw.as_bytes()).collect()
}

impl CommandCallbackCoordinator {
    pub fn new(user_dir: PathBuf) -> Self {
        Self {
            inner: Arc::new(Mutex::new(InnerState {
                user_dir,
                internal_token: make_random_token(),
                port: None,
                active_session: None,
                pending_pairing: None,
                last_error: None,
                active_runs: HashMap::new(),
                on_paired: None,
                on_deeplink_url: None,
            })),
            server_init_lock: AsyncMutex::new(()),
            shutdown_tx: Mutex::new(None),
        }
    }

    pub fn set_on_paired(&self, cb: Arc<dyn Fn(CommandPairingPayload) + Send + Sync>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.on_paired = Some(cb);
        }
    }

    pub fn set_on_deeplink_url(&self, cb: Arc<dyn Fn(String) + Send + Sync>) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.on_deeplink_url = Some(cb);
        }
    }

    pub async fn ensure_server(&self, rt: &tokio::runtime::Handle) -> anyhow::Result<u16> {
        {
            let guard = self.inner.lock().unwrap();
            if let Some(p) = guard.port {
                return Ok(p);
            }
        }

        let _lock = self.server_init_lock.lock().await;
        {
            let guard = self.inner.lock().unwrap();
            if let Some(p) = guard.port {
                return Ok(p);
            }
        }

        let addr: SocketAddr = ([127, 0, 0, 1], 0).into();
        let listener = TcpListener::bind(addr).await?;
        let port = listener.local_addr()?.port();

        let (user_dir, token) = {
            let mut guard = self.inner.lock().unwrap();
            guard.port = Some(port);
            (guard.user_dir.clone(), guard.internal_token.clone())
        };
        let _ = std::fs::create_dir_all(&user_dir);
        let _ = std::fs::write(user_dir.join("command-callback.port"), port.to_string());
        let _ = std::fs::write(user_dir.join("command-callback.token"), token);

        let router = build_callback_router(Arc::clone(&self.inner));
        let (tx, rx) = tokio::sync::oneshot::channel();
        if let Ok(mut slot) = self.shutdown_tx.lock() {
            *slot = Some(tx);
        }

        rt.spawn(async move {
            let _ = axum::serve(listener, router)
                .with_graceful_shutdown(async move {
                    let _ = rx.await;
                })
                .await;
        });

        Ok(port)
    }

    pub async fn start_pairing(
        &self,
        preset: CommandWebhookPreset,
        rt: &tokio::runtime::Handle,
    ) -> anyhow::Result<PairingStartInfo> {
        let port = self.ensure_server(rt).await?;
        let session_id = format!("pair-{}", Uuid::new_v4().to_string().to_lowercase());
        let nonce = make_random_token();
        let expires_at_instant = Instant::now() + PAIRING_TTL;
        let expires_at_iso = (chrono::Utc::now() + chrono::Duration::minutes(10)).to_rfc3339();
        let callback_url = format!("http://127.0.0.1:{port}/pairing/{nonce}");
        let deep_link_url = format!(
            "resonant://commands/connect?state={nonce}&preset={}",
            preset.wire()
        );
        let instructions = build_agent_setup_instructions(
            preset,
            &callback_url,
            &deep_link_url,
            false,
        );

        let mut guard = self.inner.lock().unwrap();
        guard.active_session = Some(PairingSession {
            session_id: session_id.clone(),
            nonce: nonce.clone(),
            preset,
            expires_at: expires_at_instant,
        });
        guard.pending_pairing = None;
        guard.last_error = None;

        Ok(PairingStartInfo {
            session_id,
            nonce,
            preset: preset.wire().to_string(),
            callback_url,
            deep_link_url,
            instructions,
            expires_at: expires_at_iso,
        })
    }

    pub fn cancel_pairing(&self, session_id: Option<&str>) {
        if let Ok(mut guard) = self.inner.lock() {
            match session_id.map(str::trim).filter(|s| !s.is_empty()) {
                Some(sid) => {
                    if guard.active_session.as_ref().is_some_and(|s| s.session_id == sid) {
                        guard.active_session = None;
                    }
                    if guard.pending_pairing.as_ref().is_some_and(|p| p.payload.session_id == sid) {
                        guard.pending_pairing = None;
                    }
                }
                None => {
                    guard.active_session = None;
                    guard.pending_pairing = None;
                }
            }
            guard.last_error = None;
        }
    }

    pub fn pending_pairing(&self) -> Option<CommandPairingPayload> {
        let mut guard = self.inner.lock().ok()?;
        let now = Instant::now();
        if guard.pending_pairing.as_ref().is_some_and(|p| p.expires_at <= now) {
            guard.pending_pairing = None;
        }
        guard.pending_pairing.as_ref().map(|p| p.payload.clone())
    }

    pub fn pending_pairing_state(&self) -> (Option<CommandPairingPayload>, Option<String>) {
        let Ok(mut guard) = self.inner.lock() else {
            return (None, None);
        };
        let now = Instant::now();
        if guard.pending_pairing.as_ref().is_some_and(|p| p.expires_at <= now) {
            guard.pending_pairing = None;
        }
        let err = guard.last_error.take();
        (guard.pending_pairing.as_ref().map(|p| p.payload.clone()), err)
    }

    pub fn peek_pairing_secret(&self, session_id: &str, target_url: &str) -> Option<String> {
        let trimmed_sid = session_id.trim();
        if trimmed_sid.is_empty() {
            return None;
        }
        let mut guard = self.inner.lock().ok()?;
        let now = Instant::now();
        if guard.pending_pairing.as_ref().is_some_and(|p| p.expires_at <= now) {
            guard.pending_pairing = None;
            return None;
        }
        let pending = guard.pending_pairing.as_ref()?;
        if pending.payload.session_id != trimmed_sid {
            return None;
        }
        let pending_origin = webhook_endpoint_origin(&pending.payload.url)?;
        let target_origin = webhook_endpoint_origin(target_url)?;
        if pending_origin != target_origin {
            return None;
        }
        pending
            .secret
            .clone()
            .filter(|s| !s.trim().is_empty())
    }

    pub fn consume_pairing_secret(&self, session_id: &str, target_url: &str) -> Option<String> {
        let trimmed_sid = session_id.trim();
        if trimmed_sid.is_empty() {
            return None;
        }
        let mut guard = self.inner.lock().ok()?;
        let now = Instant::now();
        if guard.pending_pairing.as_ref().is_some_and(|p| p.expires_at <= now) {
            guard.pending_pairing = None;
            return None;
        }
        let pending = guard.pending_pairing.as_ref()?;
        if pending.payload.session_id != trimmed_sid {
            return None;
        }
        let pending_origin = webhook_endpoint_origin(&pending.payload.url)?;
        let target_origin = webhook_endpoint_origin(target_url)?;
        if pending_origin != target_origin {
            return None;
        }
        let secret = guard.pending_pairing.take().and_then(|p| p.secret);
        if guard.active_session.as_ref().is_some_and(|s| s.session_id == trimmed_sid) {
            guard.active_session = None;
        }
        secret.filter(|s| !s.trim().is_empty())
    }

    pub fn clear_pending_session_if_matching(&self, session_id: &str) {
        if let Ok(mut guard) = self.inner.lock() {
            if guard.active_session.as_ref().is_some_and(|s| s.session_id == session_id) {
                guard.active_session = None;
            }
            if guard.pending_pairing.as_ref().is_some_and(|p| p.payload.session_id == session_id) {
                guard.pending_pairing = None;
            }
            guard.last_error = None;
        }
    }

    pub fn handle_deeplink_url(&self, raw_url: &str) -> Result<CommandPairingPayload, String> {
        let parsed = match Url::parse(raw_url.trim()) {
            Ok(p) => p,
            Err(_) => {
                let err = "Invalid deep link URL.".to_string();
                record_pairing_error(&self.inner, &err);
                return Err(err);
            }
        };
        let scheme = parsed.scheme().to_ascii_lowercase();
        if scheme != "resonant" && scheme != "resonantmac" && scheme != "resonant-dev" && scheme != "resonantmac-dev" {
            let err = "Unsupported URL scheme.".to_string();
            record_pairing_error(&self.inner, &err);
            return Err(err);
        }
        let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();
        let path = parsed.path().trim_matches('/').to_ascii_lowercase();
        if host != "commands" || path != "connect" {
            let err = "Not a command pairing URL.".to_string();
            record_pairing_error(&self.inner, &err);
            return Err(err);
        }

        let mut query_map: HashMap<String, String> = HashMap::new();
        for (k, v) in parsed.query_pairs() {
            query_map.insert(k.to_string(), v.to_string());
        }
        if let Some(frag) = parsed.fragment() {
            for (k, v) in url::form_urlencoded::parse(frag.as_bytes()) {
                query_map.entry(k.to_string()).or_insert_with(|| v.to_string());
            }
        }

        let state_nonce = query_map
            .get("state")
            .or_else(|| query_map.get("nonce"))
            .map(String::as_str)
            .unwrap_or("");

        let raw_webhook_url = query_map
            .get("url")
            .or_else(|| query_map.get("webhookUrl"))
            .or_else(|| query_map.get("webhook_url"))
            .or_else(|| query_map.get("endpoint"))
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        if raw_webhook_url.is_empty() {
            let err = "Missing webhook URL in connect link.".to_string();
            record_pairing_error(&self.inner, &err);
            return Err(err);
        }

        let input = IncomingPairingFields {
            name: query_map.get("name").cloned(),
            preset: query_map.get("preset").cloned(),
            url: raw_webhook_url,
            auth_mode: query_map.get("authMode").or_else(|| query_map.get("auth")).cloned(),
            auth_header_name: query_map.get("authHeaderName").cloned(),
            signature_prefix: query_map.get("signaturePrefix").cloned(),
            payload_format: query_map.get("payloadFormat").or_else(|| query_map.get("payload")).cloned(),
            trigger_prefix: query_map.get("triggerPrefix").or_else(|| query_map.get("prefix")).cloned(),
            include_context: query_map.get("includeContext").and_then(|v| v.parse::<bool>().ok()),
            // Never accept secrets from URL query parameters.
            secret: None,
        };

        complete_deeplink_pairing(&self.inner, state_nonce, input)
    }

    pub async fn register_run_callback(
        &self,
        delivery_id: &str,
        secrets: Vec<String>,
        rt: &tokio::runtime::Handle,
    ) -> anyhow::Result<(String, String, mpsc::UnboundedReceiver<CommandStreamEvent>)> {
        let port = self.ensure_server(rt).await?;
        let token = make_random_token();
        let (tx, rx) = mpsc::unbounded_channel();
        let url = format!("http://127.0.0.1:{port}/runs/{delivery_id}/events");

        let mut guard = self.inner.lock().unwrap();
        let now = Instant::now();
        guard.active_runs.retain(|_, v| v.expires_at > now);
        guard.active_runs.insert(
            delivery_id.to_string(),
            ActiveRunCallback {
                token: token.clone(),
                secrets,
                tx,
                expires_at: now + RUN_CALLBACK_TTL,
            },
        );
        Ok((url, token, rx))
    }

    pub fn unregister_run_callback(&self, delivery_id: &str) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.active_runs.remove(delivery_id);
        }
    }
}

pub fn forward_deeplink_to_running_instance(user_dir: &Path, raw_url: &str) -> bool {
    let Ok(port_str) = std::fs::read_to_string(user_dir.join("command-callback.port")) else {
        return false;
    };
    let Ok(port) = port_str.trim().parse::<u16>() else {
        return false;
    };
    let Ok(token) = std::fs::read_to_string(user_dir.join("command-callback.token")) else {
        return false;
    };
    let token = token.trim();
    if token.is_empty() {
        return false;
    }

    let body = serde_json::to_string(&json!({ "url": raw_url })).unwrap_or_default();
    let req = format!(
        "POST /deeplink HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );

    let Ok(mut stream) = TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(800),
    ) else {
        return false;
    };
    let _ = stream.set_write_timeout(Some(Duration::from_millis(800)));
    stream.write_all(req.as_bytes()).is_ok()
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct IncomingPairingFields {
    name: Option<String>,
    preset: Option<String>,
    url: String,
    #[serde(alias = "auth")]
    auth_mode: Option<String>,
    auth_header_name: Option<String>,
    signature_prefix: Option<String>,
    #[serde(alias = "payload")]
    payload_format: Option<String>,
    #[serde(alias = "prefix")]
    trigger_prefix: Option<String>,
    include_context: Option<bool>,
    #[serde(alias = "token", alias = "key")]
    secret: Option<String>,
}

fn record_pairing_error(inner: &Arc<Mutex<InnerState>>, msg: &str) {
    if let Ok(mut guard) = inner.lock() {
        guard.last_error = Some(msg.to_string());
    }
}

fn build_pairing_payload(
    session_id: String,
    fallback_preset: CommandWebhookPreset,
    host: String,
    fields: &IncomingPairingFields,
    allow_secret: bool,
    source: &str,
    verified_session: bool,
) -> (CommandPairingPayload, Option<String>) {
    let explicit_preset = fields
        .preset
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(CommandWebhookPreset::from_wire);
    let resolved_preset = explicit_preset
        .or_else(|| infer_preset_for_url(&fields.url))
        .unwrap_or(fallback_preset);
    let (default_name, default_auth, default_payload) = default_preset_meta(resolved_preset);

    let name = fields
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_name)
        .to_string();
    let auth_mode = fields
        .auth_mode
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(CommandWebhookAuthMode::from_wire)
        .unwrap_or(default_auth);
    let payload_format = fields
        .payload_format
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(CommandWebhookPayloadFormat::from_wire)
        .unwrap_or(default_payload);

    let secret_trimmed = if allow_secret {
        fields
            .secret
            .as_deref()
            .map(|s| s.trim_matches([' ', '\t']))
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
    } else {
        None
    };

    let payload = CommandPairingPayload {
        session_id,
        preset: resolved_preset.wire().to_string(),
        name,
        url: fields.url.trim().to_string(),
        auth_mode: auth_mode.wire().to_string(),
        auth_header_name: fields
            .auth_header_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned),
        signature_prefix: fields.signature_prefix.clone(),
        payload_format: payload_format.wire().to_string(),
        trigger_prefix: fields
            .trigger_prefix
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned),
        include_context: fields.include_context.unwrap_or(false),
        has_secret: secret_trimmed.is_some(),
        secret_hint: secret_trimmed.as_deref().and_then(key_hint),
        source: source.to_string(),
        host: Some(host),
        verified_session,
    };

    (payload, secret_trimmed)
}

fn complete_pairing_with_nonce(
    inner: &Arc<Mutex<InnerState>>,
    nonce: &str,
    fields: IncomingPairingFields,
    source: &str,
    consume_session: bool,
    allow_secret: bool,
) -> Result<CommandPairingPayload, String> {
    let trimmed_nonce = nonce.trim();
    if trimmed_nonce.is_empty() {
        return Err("Missing pairing state token.".to_string());
    }

    let (_, host, _) = validate_webhook_url(&fields.url)?;

    let (payload, cb) = {
        let mut guard = inner.lock().map_err(|_| "Internal lock error.".to_string())?;
        let now = Instant::now();
        let Some(session) = guard.active_session.as_ref() else {
            return Err("No active pairing session. Click Connect in Resonant first.".to_string());
        };
        if session.expires_at <= now {
            guard.active_session = None;
            return Err("Pairing session expired. Click Connect again in Resonant.".to_string());
        }
        if !constant_time_eq(trimmed_nonce.as_bytes(), session.nonce.as_bytes()) {
            return Err("Invalid or expired pairing token.".to_string());
        }

        let (payload, secret_trimmed) = build_pairing_payload(
            session.session_id.clone(),
            session.preset,
            host,
            &fields,
            allow_secret,
            source,
            true,
        );

        if consume_session {
            // Single-use nonce consumed upon valid POST pairing; pending payload remains until saved/cancelled.
            guard.active_session = None;
        }
        guard.last_error = None;
        guard.pending_pairing = Some(PendingPairing {
            payload: payload.clone(),
            secret: secret_trimmed,
            expires_at: now + PAIRING_TTL,
        });

        (payload, guard.on_paired.clone())
    };

    if let Some(callback) = cb {
        callback(payload.clone());
    }
    Ok(payload)
}

fn complete_deeplink_pairing(
    inner: &Arc<Mutex<InnerState>>,
    nonce: &str,
    fields: IncomingPairingFields,
) -> Result<CommandPairingPayload, String> {
    let (_, host, _) = match validate_webhook_url(&fields.url) {
        Ok(v) => v,
        Err(err) => {
            record_pairing_error(inner, &err);
            return Err(err);
        }
    };

    let trimmed_nonce = nonce.trim();
    let (payload, cb) = {
        let mut guard = inner.lock().map_err(|_| "Internal lock error.".to_string())?;
        let now = Instant::now();
        if guard.active_session.as_ref().is_some_and(|s| s.expires_at <= now) {
            guard.active_session = None;
        }
        let matched = guard
            .active_session
            .as_ref()
            .filter(|s| !trimmed_nonce.is_empty() && constant_time_eq(trimmed_nonce.as_bytes(), s.nonce.as_bytes()))
            .cloned();

        let (session_id, fallback_preset, verified) = match matched {
            Some(s) => (s.session_id, s.preset, true),
            None => (
                format!("link-{}", Uuid::new_v4().to_string().to_lowercase()),
                CommandWebhookPreset::Custom,
                false,
            ),
        };

        let (payload, _) = build_pairing_payload(
            session_id,
            fallback_preset,
            host,
            &fields,
            false,
            "deeplink",
            verified,
        );

        guard.last_error = None;
        guard.pending_pairing = Some(PendingPairing {
            payload: payload.clone(),
            secret: None,
            expires_at: now + PAIRING_TTL,
        });

        (payload, guard.on_paired.clone())
    };

    if let Some(callback) = cb {
        callback(payload.clone());
    }
    Ok(payload)
}

fn build_callback_router(inner: Arc<Mutex<InnerState>>) -> Router {
    Router::new()
        .route("/pairing/{nonce}", post(post_pairing).get(get_pairing))
        .route("/runs/{delivery_id}/events", post(post_run_event))
        .route("/deeplink", post(post_deeplink))
        .with_state(inner)
}

async fn post_pairing(
    State(inner): State<Arc<Mutex<InnerState>>>,
    AxumPath(nonce): AxumPath<String>,
    body: Bytes,
) -> impl IntoResponse {
    if body.len() > MAX_PAIRING_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "ok": false, "error": "Payload too large." })),
        );
    }
    let Ok(fields) = serde_json::from_slice::<IncomingPairingFields>(&body) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Invalid JSON pairing payload." })),
        );
    };
    match complete_pairing_with_nonce(&inner, &nonce, fields, "loopback-post", true, true) {
        Ok(payload) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "message": "Opened Resonant to confirm connection.",
                "host": payload.host,
            })),
        ),
        Err(err) => {
            let status = if err.contains("token") || err.contains("expired") || err.contains("active pairing") {
                StatusCode::UNAUTHORIZED
            } else {
                StatusCode::BAD_REQUEST
            };
            (status, Json(json!({ "ok": false, "error": err })))
        }
    }
}

async fn get_pairing(
    State(inner): State<Arc<Mutex<InnerState>>>,
    AxumPath(nonce): AxumPath<String>,
    Query(query): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let raw_url = query
        .get("url")
        .or_else(|| query.get("webhookUrl"))
        .or_else(|| query.get("webhook_url"))
        .or_else(|| query.get("endpoint"))
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if raw_url.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Html("<!doctype html><html><body style='font-family:system-ui;padding:24px'><h2>Missing webhook URL</h2><p>Return to Resonant and paste the webhook URL manually.</p></body></html>".to_string()),
        );
    }

    let fields = IncomingPairingFields {
        name: query.get("name").cloned(),
        preset: query.get("preset").cloned(),
        url: raw_url,
        auth_mode: query.get("authMode").or_else(|| query.get("auth")).cloned(),
        auth_header_name: query.get("authHeaderName").cloned(),
        signature_prefix: query.get("signaturePrefix").cloned(),
        payload_format: query.get("payloadFormat").or_else(|| query.get("payload")).cloned(),
        trigger_prefix: query.get("triggerPrefix").or_else(|| query.get("prefix")).cloned(),
        include_context: query.get("includeContext").and_then(|v| v.parse::<bool>().ok()),
        secret: None,
    };

    match complete_pairing_with_nonce(&inner, &nonce, fields, "loopback-link", false, false) {
        Ok(_) => (
            StatusCode::OK,
            Html("<!doctype html><html><body style='font-family:system-ui;background:#111318;color:#f5f6f8;padding:32px'><h2>Connected — switched back to Resonant</h2><p>Paste your Webhook key inside Resonant to finish. You can close this tab.</p><script>setTimeout(function(){try{window.close();}catch(_e){}},400);</script></body></html>".to_string()),
        ),
        Err(err) => {
            let escaped = err
                .replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;");
            (
                StatusCode::BAD_REQUEST,
                Html(format!("<!doctype html><html><body style='font-family:system-ui;background:#111318;color:#f5f6f8;padding:32px'><h2>Could not finish pairing</h2><p>{escaped}</p></body></html>")),
            )
        }
    }
}

async fn post_run_event(
    State(inner): State<Arc<Mutex<InnerState>>>,
    AxumPath(delivery_id): AxumPath<String>,
    headers: HeaderMap,
    body: Bytes,
) -> impl IntoResponse {
    if body.len() > MAX_RUN_EVENT_BODY_BYTES {
        return (
            StatusCode::PAYLOAD_TOO_LARGE,
            Json(json!({ "ok": false, "error": "Event payload too large." })),
        );
    }
    let auth = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let provided = auth.strip_prefix("Bearer ").unwrap_or("").trim();
    if provided.is_empty() {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "ok": false, "error": "Missing bearer token." })),
        );
    }

    let Ok(val) = serde_json::from_slice::<Value>(&body) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Invalid JSON event body." })),
        );
    };

    let raw_events = parse_json_event(None, &val);
    if raw_events.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Unrecognized command run event." })),
        );
    }

    let guard = inner.lock().unwrap();
    let Some(slot) = guard.active_runs.get(&delivery_id) else {
        return (
            StatusCode::NOT_FOUND,
            Json(json!({ "ok": false, "error": "Run callback is no longer active." })),
        );
    };
    if slot.expires_at <= Instant::now() || !constant_time_eq(provided.as_bytes(), slot.token.as_bytes()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({ "ok": false, "error": "Invalid or expired callback token." })),
        );
    }

    let secret_refs: Vec<&str> = slot.secrets.iter().map(String::as_str).collect();
    for ev in raw_events {
        let scrubbed = match ev {
            CommandStreamEvent::Step(s) => CommandStreamEvent::Step(scrub_credentials(&s, &secret_refs)),
            CommandStreamEvent::Delta(d) => CommandStreamEvent::Delta(scrub_credentials(&d, &secret_refs)),
            CommandStreamEvent::Reply(r) => CommandStreamEvent::Reply(scrub_credentials(&r, &secret_refs)),
            CommandStreamEvent::Error(e) => CommandStreamEvent::Error(scrub_credentials(&e, &secret_refs)),
            CommandStreamEvent::Done => CommandStreamEvent::Done,
        };
        let _ = slot.tx.send(scrubbed);
    }

    (StatusCode::OK, Json(json!({ "ok": true })))
}

async fn post_deeplink(
    State(inner): State<Arc<Mutex<InnerState>>>,
    headers: HeaderMap,
    body: Bytes,
) -> impl IntoResponse {
    if body.len() > MAX_PAIRING_BODY_BYTES {
        return StatusCode::PAYLOAD_TOO_LARGE;
    }
    let auth = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let provided = auth.strip_prefix("Bearer ").unwrap_or("").trim();

    let (expected_token, cb) = {
        let guard = inner.lock().unwrap();
        (guard.internal_token.clone(), guard.on_deeplink_url.clone())
    };
    if provided.is_empty() || !constant_time_eq(provided.as_bytes(), expected_token.as_bytes()) {
        return StatusCode::UNAUTHORIZED;
    }
    let Ok(val) = serde_json::from_slice::<Value>(&body) else {
        return StatusCode::BAD_REQUEST;
    };
    let Some(raw_url) = val.get("url").and_then(Value::as_str) else {
        return StatusCode::BAD_REQUEST;
    };
    if let Some(callback) = cb {
        callback(raw_url.to_string());
    }
    StatusCode::OK
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[tokio::test]
    async fn pairing_lifecycle_loopback_post_origin_bound_secret_and_deeplink() {
        let tmp = TempDir::new().unwrap();
        let coord = CommandCallbackCoordinator::new(tmp.path().to_path_buf());
        let paired_seen = Arc::new(Mutex::new(Vec::<CommandPairingPayload>::new()));
        let seen_clone = Arc::clone(&paired_seen);
        coord.set_on_paired(Arc::new(move |p| {
            seen_clone.lock().unwrap().push(p);
        }));

        let rt = tokio::runtime::Handle::current();
        let start = coord.start_pairing(CommandWebhookPreset::Grokbot, &rt).await.unwrap();
        assert!(start.callback_url.starts_with("http://127.0.0.1:"));
        assert!(start.deep_link_url.contains("resonant://commands/connect?state="));

        // Wrong nonce fails with 401
        let client = reqwest::Client::new();
        let bad_resp = client
            .post(start.callback_url.replace(&start.nonce, "wrong-nonce"))
            .json(&json!({ "url": "https://hooks.grok.com/routines/r1", "secret": "sk-123" }))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_resp.status(), 401);

        // Valid POST stores pending payload + secret in memory and notifies callback
        let ok_resp = client
            .post(&start.callback_url)
            .json(&json!({
                "name": "GrokBot Work",
                "preset": "grokbot",
                "url": "https://hooks.grok.com/routines/r1",
                "authMode": "bearer",
                "secret": "sk-grok-secret-9999",
                "payloadFormat": "text"
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(ok_resp.status(), 200);

        let pending = coord.pending_pairing().expect("pending payload");
        assert_eq!(pending.name, "GrokBot Work");
        assert!(pending.has_secret);
        assert_eq!(pending.source, "loopback-post");
        assert_eq!(paired_seen.lock().unwrap().len(), 1);

        // Reusing the same nonce fails
        let reuse_resp = client
            .post(&start.callback_url)
            .json(&json!({ "url": "https://hooks.grok.com/routines/r2" }))
            .send()
            .await
            .unwrap();
        assert_eq!(reuse_resp.status(), 401);

        // Non-destructive peek is origin-bound
        assert_eq!(
            coord.peek_pairing_secret(&start.session_id, "https://evil.example.com/steal"),
            None
        );
        assert_eq!(
            coord
                .peek_pairing_secret(&start.session_id, "https://hooks.grok.com/routines/r1")
                .as_deref(),
            Some("sk-grok-secret-9999")
        );
        assert_eq!(
            coord
                .peek_pairing_secret(&start.session_id, "https://hooks.grok.com/routines/r1")
                .as_deref(),
            Some("sk-grok-secret-9999")
        );

        // Mismatched origin must NOT consume the secret
        assert_eq!(
            coord.consume_pairing_secret(&start.session_id, "https://evil.example.com/steal"),
            None
        );
        // Matching origin consumes secret once
        assert_eq!(
            coord.consume_pairing_secret(&start.session_id, "https://hooks.grok.com/routines/other").as_deref(),
            Some("sk-grok-secret-9999")
        );
        assert!(coord.pending_pairing().is_none());

        // Deep link flow with nonce validation (no secrets allowed from URL)
        let start2 = coord.start_pairing(CommandWebhookPreset::Openclaw, &rt).await.unwrap();
        let bad_scheme_or_http = coord.handle_deeplink_url("resonant://commands/connect?state=bad&url=http://insecure.example.com/a");
        assert!(bad_scheme_or_http.is_err());
        let (_, recorded_err) = coord.pending_pairing_state();
        assert!(recorded_err.is_some());

        let unverified_grok = coord.handle_deeplink_url("resonant://commands/connect?url=https%3A%2F%2Fapi2.cursor.sh%2Fautomations%2Fwebhook%2Fabc");
        let unverified_payload = unverified_grok.unwrap();
        assert!(!unverified_payload.verified_session);
        assert_eq!(unverified_payload.preset, "grokbot");
        assert_eq!(unverified_payload.auth_mode, "bearer");
        assert_eq!(unverified_payload.payload_format, "text");

        let dl_uri = format!(
            "{}&url=http%3A%2F%2F127.0.0.1%3A18789%2Fhooks%2Fagent&name=MyClaw&secret=leaked-in-url",
            start2.deep_link_url
        );
        let good_dl = coord.handle_deeplink_url(&dl_uri).unwrap();
        assert_eq!(good_dl.name, "MyClaw");
        assert!(!good_dl.has_secret);
        assert_eq!(good_dl.source, "deeplink");
        assert!(good_dl.verified_session);

        // Clicking a verified deep link a second time before saving keeps working
        let second_click = coord.handle_deeplink_url(&dl_uri).unwrap();
        assert!(second_click.verified_session);

        // GET callback returns HTML and stores pending without secret, and repeats cleanly
        let start3 = coord.start_pairing(CommandWebhookPreset::Custom, &rt).await.unwrap();
        let get_resp = client
            .get(format!("{}?url=https://example.com/hook&name=CustomBot", start3.callback_url))
            .send()
            .await
            .unwrap();
        assert_eq!(get_resp.status(), 200);
        let html = get_resp.text().await.unwrap();
        assert!(html.contains("Connected"));
        assert_eq!(coord.pending_pairing().unwrap().source, "loopback-link");

        let get_resp_2 = client
            .get(format!("{}?url=https://example.com/hook&name=CustomBot", start3.callback_url))
            .send()
            .await
            .unwrap();
        assert_eq!(get_resp_2.status(), 200);
    }

    #[tokio::test]
    async fn run_callback_validates_bearer_token_and_scrubs_events() {
        let tmp = TempDir::new().unwrap();
        let coord = CommandCallbackCoordinator::new(tmp.path().to_path_buf());
        let rt = tokio::runtime::Handle::current();

        let (cb_url, token, mut rx) = coord
            .register_run_callback("del-abc", vec!["secret-token-xyz".to_string()], &rt)
            .await
            .unwrap();

        let client = reqwest::Client::new();
        let unauth = client
            .post(&cb_url)
            .bearer_auth("wrong")
            .json(&json!({ "type": "step", "text": "Reading" }))
            .send()
            .await
            .unwrap();
        assert_eq!(unauth.status(), 401);

        let ok = client
            .post(&cb_url)
            .bearer_auth(&token)
            .json(&json!({ "type": "step", "text": "Using secret-token-xyz" }))
            .send()
            .await
            .unwrap();
        assert_eq!(ok.status(), 200);

        let ev = rx.recv().await.unwrap();
        assert_eq!(ev, CommandStreamEvent::Step("Using [redacted]".into()));

        coord.unregister_run_callback("del-abc");
    }
}
