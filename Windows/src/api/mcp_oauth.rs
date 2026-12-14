use crate::paths::atomic_write;
use axum::http::StatusCode;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use chrono::Utc;
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use url::Url;
use uuid::Uuid;

type HmacSha256 = Hmac<Sha256>;

const CROCKFORD_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const AUTH_CODE_TTL: Duration = Duration::from_secs(5 * 60);
const AUTH_FORM_TTL_SECS: i64 = 10 * 60;
const PAIRING_RATE_WINDOW: Duration = Duration::from_secs(60);
const PAIRING_MAX_FAILS: usize = 5;
const MAX_PENDING_CODES: usize = 64;
const MAX_REDIRECT_URIS: usize = 10;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MCPOAuthClientRecord {
    pub id: String,
    pub name: String,
    pub token_hash: String,
    pub created_at: String,
    #[serde(default)]
    pub last_used_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MCPOAuthClientPublic {
    pub id: String,
    pub name: String,
    pub created_at: String,
    pub last_used_at: Option<String>,
}

impl From<&MCPOAuthClientRecord> for MCPOAuthClientPublic {
    fn from(r: &MCPOAuthClientRecord) -> Self {
        Self {
            id: r.id.clone(),
            name: r.name.clone(),
            created_at: r.created_at.clone(),
            last_used_at: r.last_used_at.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct MCPAuthFileState {
    bearer_token: String,
    signing_secret: String,
    #[serde(default)]
    oauth_clients: Vec<MCPOAuthClientRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StatelessClientPayload {
    v: u32,
    n: String,
    r: Vec<String>,
    iat: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SignedAuthorizePayload {
    cid: String,
    name: String,
    ru: String,
    st: Option<String>,
    cc: String,
    iat: i64,
}

#[derive(Debug, Clone)]
struct PendingAuthCode {
    client_id: String,
    client_name: String,
    redirect_uri: String,
    code_challenge: String,
    expires_at: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OAuthAuthorizeResponse {
    Html { status: StatusCode, html: String },
    Redirect { location: String },
    BadRequest { status: StatusCode, error: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AuthVerifyResult {
    pub authorized: bool,
    pub client_updated: bool,
}

struct EphemeralState {
    pairing_code: String,
    pending_codes: HashMap<String, PendingAuthCode>,
    failed_pairing_attempts: Vec<Instant>,
}

pub struct MCPAuthManager {
    file_path: PathBuf,
    persisted: Mutex<MCPAuthFileState>,
    ephemeral: Mutex<EphemeralState>,
}

impl MCPAuthManager {
    pub fn new(dot_resonant_dir: &Path) -> anyhow::Result<Self> {
        let file_path = dot_resonant_dir.join("mcp-auth.json");
        let persisted = load_or_create_auth_state(&file_path)?;
        Ok(Self {
            file_path,
            persisted: Mutex::new(persisted),
            ephemeral: Mutex::new(EphemeralState {
                pairing_code: generate_pairing_code(),
                pending_codes: HashMap::new(),
                failed_pairing_attempts: Vec::new(),
            }),
        })
    }

    pub fn bearer_token(&self) -> String {
        self.persisted
            .lock()
            .map(|g| g.bearer_token.clone())
            .unwrap_or_default()
    }

    pub fn pairing_code(&self) -> String {
        self.ephemeral
            .lock()
            .map(|g| g.pairing_code.clone())
            .unwrap_or_default()
    }

    pub fn oauth_clients_public(&self) -> Vec<MCPOAuthClientPublic> {
        self.persisted
            .lock()
            .map(|g| g.oauth_clients.iter().map(MCPOAuthClientPublic::from).collect())
            .unwrap_or_default()
    }

    pub fn rotate_bearer_token(&self) -> anyhow::Result<String> {
        let mut guard = self
            .persisted
            .lock()
            .map_err(|_| anyhow::anyhow!("MCP auth lock poisoned"))?;
        guard.bearer_token = generate_bearer_token();
        save_auth_state(&self.file_path, &guard)?;
        Ok(guard.bearer_token.clone())
    }

    pub fn rotate_pairing_code(&self) -> String {
        if let Ok(mut guard) = self.ephemeral.lock() {
            guard.pairing_code = generate_pairing_code();
            guard.failed_pairing_attempts.clear();
            return guard.pairing_code.clone();
        }
        String::new()
    }

    pub fn revoke_client(&self, id: Option<&str>, all: bool) -> anyhow::Result<bool> {
        let mut guard = self
            .persisted
            .lock()
            .map_err(|_| anyhow::anyhow!("MCP auth lock poisoned"))?;
        let before = guard.oauth_clients.len();
        if all {
            guard.oauth_clients.clear();
        } else if let Some(target_id) = id.map(str::trim).filter(|s| !s.is_empty()) {
            guard.oauth_clients.retain(|c| c.id != target_id);
        }
        let changed = guard.oauth_clients.len() != before;
        if changed {
            save_auth_state(&self.file_path, &guard)?;
        }
        Ok(changed)
    }

    pub fn verify_secret_path_token(&self, presented: &str) -> bool {
        let trimmed = presented.trim();
        if trimmed.is_empty() {
            return false;
        }
        let Ok(guard) = self.persisted.lock() else {
            return false;
        };
        constant_time_eq(trimmed.as_bytes(), guard.bearer_token.as_bytes())
    }

    pub fn verify_bearer_or_oauth_token(&self, presented: &str) -> AuthVerifyResult {
        let trimmed = presented.trim();
        if trimmed.is_empty() {
            return AuthVerifyResult {
                authorized: false,
                client_updated: false,
            };
        }
        let Ok(mut guard) = self.persisted.lock() else {
            return AuthVerifyResult {
                authorized: false,
                client_updated: false,
            };
        };
        if constant_time_eq(trimmed.as_bytes(), guard.bearer_token.as_bytes()) {
            return AuthVerifyResult {
                authorized: true,
                client_updated: false,
            };
        }

        let presented_hash = sha256_hex(trimmed.as_bytes());
        let mut matched_idx = None;
        for (idx, client) in guard.oauth_clients.iter().enumerate() {
            if constant_time_eq(presented_hash.as_bytes(), client.token_hash.as_bytes()) {
                matched_idx = Some(idx);
            }
        }
        if let Some(idx) = matched_idx {
            let now_iso = Utc::now().to_rfc3339();
            let should_persist = guard.oauth_clients[idx].last_used_at.is_none();
            guard.oauth_clients[idx].last_used_at = Some(now_iso);
            if should_persist {
                let _ = save_auth_state(&self.file_path, &guard);
            }
            return AuthVerifyResult {
                authorized: true,
                client_updated: should_persist,
            };
        }

        AuthVerifyResult {
            authorized: false,
            client_updated: false,
        }
    }

    pub fn handle_register(&self, body: &[u8]) -> (StatusCode, Value) {
        let Ok(parsed) = serde_json::from_slice::<Value>(body) else {
            return oauth_error(StatusCode::BAD_REQUEST, "invalid_client_metadata", "Invalid JSON body.");
        };
        let Some(obj) = parsed.as_object() else {
            return oauth_error(StatusCode::BAD_REQUEST, "invalid_client_metadata", "Expected JSON object.");
        };

        let Some(raw_uris) = obj.get("redirect_uris").and_then(Value::as_array) else {
            return oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_redirect_uri",
                "redirect_uris must be a non-empty array.",
            );
        };
        if raw_uris.is_empty() || raw_uris.len() > MAX_REDIRECT_URIS {
            return oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_redirect_uri",
                "redirect_uris must contain between 1 and 10 URIs.",
            );
        }

        let mut redirect_uris = Vec::with_capacity(raw_uris.len());
        for entry in raw_uris {
            let Some(uri_str) = entry.as_str() else {
                return oauth_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_redirect_uri",
                    "Every redirect_uri must be a string.",
                );
            };
            if !is_valid_oauth_redirect_uri(uri_str) {
                return oauth_error(
                    StatusCode::BAD_REQUEST,
                    "invalid_redirect_uri",
                    "redirect_uris must use https:// or loopback http:// without credentials or fragments.",
                );
            }
            redirect_uris.push(uri_str.to_string());
        }

        let client_name = sanitize_client_name(
            obj.get("client_name")
                .and_then(Value::as_str)
                .unwrap_or("MCP Client"),
        );

        let payload = StatelessClientPayload {
            v: 1,
            n: client_name.clone(),
            r: redirect_uris.clone(),
            iat: current_unix_secs(),
        };

        let Ok(guard) = self.persisted.lock() else {
            return oauth_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "Auth state unavailable.");
        };
        let Some(client_id) = sign_stateless_client(&payload, &guard.signing_secret) else {
            return oauth_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "Failed to sign client_id.");
        };

        (
            StatusCode::CREATED,
            json!({
                "client_id": client_id,
                "client_name": client_name,
                "redirect_uris": redirect_uris,
                "grant_types": ["authorization_code"],
                "response_types": ["code"],
                "token_endpoint_auth_method": "none",
                "scope": "mcp"
            }),
        )
    }

    pub fn handle_authorize_get(&self, query: &HashMap<String, String>) -> OAuthAuthorizeResponse {
        let client_id = query.get("client_id").map(String::as_str).unwrap_or("");
        let redirect_uri = query.get("redirect_uri").map(String::as_str).unwrap_or("");
        let response_type = query.get("response_type").map(String::as_str).unwrap_or("");
        let code_challenge = query.get("code_challenge").map(String::as_str).unwrap_or("");
        let code_challenge_method = query
            .get("code_challenge_method")
            .map(String::as_str)
            .unwrap_or("");
        let state = query.get("state").cloned().filter(|s| !s.is_empty());

        let Some(client) = self.verify_stateless_client_id(client_id) else {
            return OAuthAuthorizeResponse::BadRequest {
                status: StatusCode::BAD_REQUEST,
                error: "Invalid or unknown client_id.".to_string(),
            };
        };
        if !client.r.iter().any(|u| u == redirect_uri) || !is_valid_oauth_redirect_uri(redirect_uri) {
            return OAuthAuthorizeResponse::BadRequest {
                status: StatusCode::BAD_REQUEST,
                error: "redirect_uri does not match registered client redirect_uris.".to_string(),
            };
        }
        if response_type != "code" {
            return redirect_with_error(
                redirect_uri,
                "unsupported_response_type",
                "Only response_type=code is supported.",
                state.as_deref(),
            );
        }
        if code_challenge.is_empty() || code_challenge_method != "S256" {
            return redirect_with_error(
                redirect_uri,
                "invalid_request",
                "PKCE S256 code_challenge is required.",
                state.as_deref(),
            );
        }

        let auth_payload = SignedAuthorizePayload {
            cid: client_id.to_string(),
            name: client.n.clone(),
            ru: redirect_uri.to_string(),
            st: state,
            cc: code_challenge.to_string(),
            iat: current_unix_secs(),
        };

        let signed_req = {
            let Ok(guard) = self.persisted.lock() else {
                return OAuthAuthorizeResponse::BadRequest {
                    status: StatusCode::INTERNAL_SERVER_ERROR,
                    error: "Auth state unavailable.".to_string(),
                };
            };
            let Some(signed) = sign_json_token(&auth_payload, &guard.signing_secret) else {
                return OAuthAuthorizeResponse::BadRequest {
                    status: StatusCode::INTERNAL_SERVER_ERROR,
                    error: "Failed to prepare authorization request.".to_string(),
                };
            };
            signed
        };

        OAuthAuthorizeResponse::Html {
            status: StatusCode::OK,
            html: render_consent_html(&client.n, redirect_uri, &signed_req, None),
        }
    }

    pub fn handle_authorize_post(&self, body: &[u8]) -> OAuthAuthorizeResponse {
        let form: HashMap<String, String> = url::form_urlencoded::parse(body)
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        let signed_req = form.get("auth_req").map(String::as_str).unwrap_or("");
        let decision = form.get("decision").map(String::as_str).unwrap_or("approve");
        let submitted_code = form.get("pairing_code").map(String::as_str).unwrap_or("");

        let signing_secret = match self.persisted.lock() {
            Ok(g) => g.signing_secret.clone(),
            Err(_) => {
                return OAuthAuthorizeResponse::BadRequest {
                    status: StatusCode::INTERNAL_SERVER_ERROR,
                    error: "Auth state unavailable.".to_string(),
                };
            }
        };

        let Some(auth_payload) = verify_json_token::<SignedAuthorizePayload>(signed_req, &signing_secret) else {
            return OAuthAuthorizeResponse::BadRequest {
                status: StatusCode::BAD_REQUEST,
                error: "Invalid authorization request signature.".to_string(),
            };
        };

        let age = current_unix_secs() - auth_payload.iat;
        if age < -60 || age > AUTH_FORM_TTL_SECS {
            return OAuthAuthorizeResponse::BadRequest {
                status: StatusCode::BAD_REQUEST,
                error: "Authorization request expired. Please start sign-in again.".to_string(),
            };
        }

        if self.verify_stateless_client_id(&auth_payload.cid).is_none()
            || !is_valid_oauth_redirect_uri(&auth_payload.ru)
        {
            return OAuthAuthorizeResponse::BadRequest {
                status: StatusCode::BAD_REQUEST,
                error: "Invalid client or redirect_uri.".to_string(),
            };
        }

        if decision == "deny" {
            return redirect_with_error(
                &auth_payload.ru,
                "access_denied",
                "Authorization was denied by the user.",
                auth_payload.st.as_deref(),
            );
        }

        let mut eph = match self.ephemeral.lock() {
            Ok(g) => g,
            Err(_) => {
                return OAuthAuthorizeResponse::BadRequest {
                    status: StatusCode::INTERNAL_SERVER_ERROR,
                    error: "Auth state unavailable.".to_string(),
                };
            }
        };

        let now = Instant::now();
        eph.failed_pairing_attempts
            .retain(|t| now.saturating_duration_since(*t) < PAIRING_RATE_WINDOW);
        if eph.failed_pairing_attempts.len() >= PAIRING_MAX_FAILS {
            return OAuthAuthorizeResponse::Html {
                status: StatusCode::TOO_MANY_REQUESTS,
                html: render_consent_html(
                    &auth_payload.name,
                    &auth_payload.ru,
                    signed_req,
                    Some("Too many incorrect pairing attempts. Wait a minute or rotate the pairing code in Resonant."),
                ),
            };
        }

        let normalized_expected = normalize_pairing_code(&eph.pairing_code);
        let normalized_submitted = normalize_pairing_code(submitted_code);
        if normalized_submitted.is_empty()
            || !constant_time_eq(normalized_submitted.as_bytes(), normalized_expected.as_bytes())
        {
            eph.failed_pairing_attempts.push(now);
            return OAuthAuthorizeResponse::Html {
                status: StatusCode::FORBIDDEN,
                html: render_consent_html(
                    &auth_payload.name,
                    &auth_payload.ru,
                    signed_req,
                    Some("Incorrect pairing code. Copy the current code from Resonant → Settings → Connect AI apps."),
                ),
            };
        }

        eph.failed_pairing_attempts.clear();
        eph.pending_codes.retain(|_, v| v.expires_at > now);
        if eph.pending_codes.len() >= MAX_PENDING_CODES {
            if let Some(oldest_key) = eph
                .pending_codes
                .iter()
                .min_by_key(|(_, v)| v.expires_at)
                .map(|(k, _)| k.clone())
            {
                eph.pending_codes.remove(&oldest_key);
            }
        }

        let raw_code = generate_random_hex_256();
        let code_hash = sha256_hex(raw_code.as_bytes());
        eph.pending_codes.insert(
            code_hash,
            PendingAuthCode {
                client_id: auth_payload.cid,
                client_name: auth_payload.name,
                redirect_uri: auth_payload.ru.clone(),
                code_challenge: auth_payload.cc,
                expires_at: now + AUTH_CODE_TTL,
            },
        );

        redirect_with_code(&auth_payload.ru, &raw_code, auth_payload.st.as_deref())
    }

    pub fn handle_token(
        &self,
        content_type: Option<&str>,
        body: &[u8],
    ) -> (StatusCode, Value, Option<MCPOAuthClientPublic>) {
        let params = match parse_token_params(content_type, body) {
            Ok(p) => p,
            Err(msg) => {
                let (st, val) = oauth_error(StatusCode::BAD_REQUEST, "invalid_request", msg);
                return (st, val, None);
            }
        };

        let grant_type = params.get("grant_type").map(String::as_str).unwrap_or("");
        if grant_type != "authorization_code" {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "unsupported_grant_type",
                "Only authorization_code grant_type is supported.",
            );
            return (st, val, None);
        }

        let code = params.get("code").map(String::as_str).unwrap_or("");
        let client_id = params.get("client_id").map(String::as_str).unwrap_or("");
        let redirect_uri = params.get("redirect_uri").map(String::as_str).unwrap_or("");
        let code_verifier = params.get("code_verifier").map(String::as_str).unwrap_or("");

        if code.is_empty() || client_id.is_empty() || redirect_uri.is_empty() || code_verifier.is_empty() {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_request",
                "code, client_id, redirect_uri, and code_verifier are required.",
            );
            return (st, val, None);
        }

        if !is_valid_pkce_verifier(code_verifier) {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_grant",
                "Invalid PKCE code_verifier format.",
            );
            return (st, val, None);
        }

        if self.verify_stateless_client_id(client_id).is_none() {
            let (st, val) = oauth_error(StatusCode::UNAUTHORIZED, "invalid_client", "Invalid client_id.");
            return (st, val, None);
        }

        let code_hash = sha256_hex(code.as_bytes());
        let pending = {
            let Ok(mut eph) = self.ephemeral.lock() else {
                let (st, val) = oauth_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "Auth lock unavailable.");
                return (st, val, None);
            };
            let now = Instant::now();
            eph.pending_codes.retain(|_, v| v.expires_at > now);
            eph.pending_codes.remove(&code_hash)
        };

        let Some(entry) = pending else {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_grant",
                "Authorization code is invalid or expired.",
            );
            return (st, val, None);
        };

        if entry.client_id != client_id || entry.redirect_uri != redirect_uri {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_grant",
                "client_id or redirect_uri mismatch.",
            );
            return (st, val, None);
        }

        let computed_challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(code_verifier.as_bytes()));
        if !constant_time_eq(computed_challenge.as_bytes(), entry.code_challenge.as_bytes()) {
            let (st, val) = oauth_error(
                StatusCode::BAD_REQUEST,
                "invalid_grant",
                "PKCE code_verifier verification failed.",
            );
            return (st, val, None);
        }

        let access_token = format!("rmcp_oauth_{}", generate_random_hex_256());
        let token_hash = sha256_hex(access_token.as_bytes());
        let record = MCPOAuthClientRecord {
            id: format!("cli_{}", Uuid::new_v4().simple()),
            name: entry.client_name,
            token_hash,
            created_at: Utc::now().to_rfc3339(),
            last_used_at: None,
        };
        let public_record = MCPOAuthClientPublic::from(&record);

        let Ok(mut guard) = self.persisted.lock() else {
            let (st, val) = oauth_error(StatusCode::INTERNAL_SERVER_ERROR, "server_error", "Auth state unavailable.");
            return (st, val, None);
        };
        guard.oauth_clients.push(record);
        if let Err(err) = save_auth_state(&self.file_path, &guard) {
            let (st, val) = oauth_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "server_error",
                &format!("Failed to persist client: {err}"),
            );
            return (st, val, None);
        }

        (
            StatusCode::OK,
            json!({
                "access_token": access_token,
                "token_type": "Bearer",
                "scope": "mcp"
            }),
            Some(public_record),
        )
    }

    fn verify_stateless_client_id(&self, client_id: &str) -> Option<StatelessClientPayload> {
        let rest = client_id.strip_prefix("rc_")?;
        let signing_secret = self.persisted.lock().ok()?.signing_secret.clone();
        let payload: StatelessClientPayload = verify_json_token(rest, &signing_secret)?;
        if payload.v != 1 || payload.r.is_empty() {
            return None;
        }
        Some(payload)
    }
}

fn load_or_create_auth_state(file_path: &Path) -> anyhow::Result<MCPAuthFileState> {
    if let Ok(raw) = std::fs::read_to_string(file_path) {
        if let Ok(mut parsed) = serde_json::from_str::<MCPAuthFileState>(&raw) {
            let mut dirty = false;
            if parsed.bearer_token.trim().is_empty() {
                parsed.bearer_token = generate_bearer_token();
                dirty = true;
            }
            if parsed.signing_secret.trim().is_empty() {
                parsed.signing_secret = generate_random_hex_256();
                dirty = true;
            }
            if dirty {
                save_auth_state(file_path, &parsed)?;
            }
            return Ok(parsed);
        }
    }

    let state = MCPAuthFileState {
        bearer_token: generate_bearer_token(),
        signing_secret: generate_random_hex_256(),
        oauth_clients: Vec::new(),
    };
    save_auth_state(file_path, &state)?;
    Ok(state)
}

fn save_auth_state(file_path: &Path, state: &MCPAuthFileState) -> anyhow::Result<()> {
    let bytes = serde_json::to_vec_pretty(state)?;
    atomic_write(file_path, &bytes)?;
    Ok(())
}

fn generate_random_bytes_32() -> [u8; 32] {
    let mut hasher = Sha256::new();
    for _ in 0..4 {
        hasher.update(Uuid::new_v4().as_bytes());
    }
    hasher.finalize().into()
}

fn generate_random_hex_256() -> String {
    hex::encode(generate_random_bytes_32())
}

fn generate_bearer_token() -> String {
    format!("rmcp_{}", generate_random_hex_256())
}

fn generate_pairing_code() -> String {
    let bytes = generate_random_bytes_32();
    let mut chars = [b'0'; 8];
    for (i, slot) in chars.iter_mut().enumerate() {
        let idx = (bytes[i] as usize) % 32;
        *slot = CROCKFORD_ALPHABET[idx];
    }
    let left = std::str::from_utf8(&chars[..4]).unwrap_or("0000");
    let right = std::str::from_utf8(&chars[4..]).unwrap_or("0000");
    format!("{left}-{right}")
}

fn normalize_pairing_code(raw: &str) -> String {
    raw.chars()
        .filter(|c| !matches!(c, '-' | ' ' | '\t' | '\r' | '\n'))
        .map(|c| c.to_ascii_uppercase())
        .collect()
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

fn current_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn hmac_sign(data: &[u8], secret: &str) -> Option<String> {
    let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).ok()?;
    mac.update(data);
    Some(URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes()))
}

fn sign_json_token<T: Serialize>(value: &T, secret: &str) -> Option<String> {
    let json_bytes = serde_json::to_vec(value).ok()?;
    let payload_b64 = URL_SAFE_NO_PAD.encode(&json_bytes);
    let sig_b64 = hmac_sign(payload_b64.as_bytes(), secret)?;
    Some(format!("{payload_b64}.{sig_b64}"))
}

fn verify_json_token<T: for<'de> Deserialize<'de>>(token: &str, secret: &str) -> Option<T> {
    let (payload_b64, sig_b64) = token.split_once('.')?;
    let expected_sig = hmac_sign(payload_b64.as_bytes(), secret)?;
    if !constant_time_eq(sig_b64.as_bytes(), expected_sig.as_bytes()) {
        return None;
    }
    let payload_bytes = URL_SAFE_NO_PAD.decode(payload_b64.as_bytes()).ok()?;
    serde_json::from_slice(&payload_bytes).ok()
}

fn sign_stateless_client(payload: &StatelessClientPayload, secret: &str) -> Option<String> {
    sign_json_token(payload, secret).map(|s| format!("rc_{s}"))
}

pub fn is_valid_oauth_redirect_uri(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed != raw {
        return false;
    }
    let Ok(parsed) = Url::parse(trimmed) else {
        return false;
    };
    if parsed.fragment().is_some() || !parsed.username().is_empty() || parsed.password().is_some() {
        return false;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    match parsed.scheme() {
        "https" => !host.is_empty(),
        "http" => matches!(host, "localhost" | "127.0.0.1" | "::1" | "[::1]"),
        _ => false,
    }
}

fn sanitize_client_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .chars()
        .take(120)
        .collect();
    if cleaned.is_empty() {
        "MCP Client".to_string()
    } else {
        cleaned
    }
}

fn is_valid_pkce_verifier(verifier: &str) -> bool {
    let len = verifier.len();
    if !(43..=128).contains(&len) {
        return false;
    }
    verifier
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~'))
}

fn parse_token_params(content_type: Option<&str>, body: &[u8]) -> Result<HashMap<String, String>, &'static str> {
    let is_json = content_type
        .map(|ct| ct.to_ascii_lowercase().contains("application/json"))
        .unwrap_or_else(|| body.iter().copied().find(|b| !b.is_ascii_whitespace()) == Some(b'{'));
    if is_json {
        let Ok(val) = serde_json::from_slice::<Value>(body) else {
            return Err("Invalid JSON token request body.");
        };
        let Some(obj) = val.as_object() else {
            return Err("Expected JSON object in token request.");
        };
        let mut out = HashMap::new();
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                out.insert(k.clone(), s.to_string());
            }
        }
        return Ok(out);
    }

    Ok(url::form_urlencoded::parse(body)
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect())
}

fn redirect_with_code(redirect_uri: &str, code: &str, state: Option<&str>) -> OAuthAuthorizeResponse {
    let Ok(mut url) = Url::parse(redirect_uri) else {
        return OAuthAuthorizeResponse::BadRequest {
            status: StatusCode::BAD_REQUEST,
            error: "Invalid redirect_uri.".to_string(),
        };
    };
    {
        let mut qp = url.query_pairs_mut();
        qp.append_pair("code", code);
        if let Some(s) = state.filter(|s| !s.is_empty()) {
            qp.append_pair("state", s);
        }
    }
    OAuthAuthorizeResponse::Redirect {
        location: url.to_string(),
    }
}

fn redirect_with_error(
    redirect_uri: &str,
    error: &str,
    description: &str,
    state: Option<&str>,
) -> OAuthAuthorizeResponse {
    let Ok(mut url) = Url::parse(redirect_uri) else {
        return OAuthAuthorizeResponse::BadRequest {
            status: StatusCode::BAD_REQUEST,
            error: description.to_string(),
        };
    };
    {
        let mut qp = url.query_pairs_mut();
        qp.append_pair("error", error);
        qp.append_pair("error_description", description);
        if let Some(s) = state.filter(|s| !s.is_empty()) {
            qp.append_pair("state", s);
        }
    }
    OAuthAuthorizeResponse::Redirect {
        location: url.to_string(),
    }
}

fn oauth_error(status: StatusCode, error: &str, description: &str) -> (StatusCode, Value) {
    (
        status,
        json!({
            "error": error,
            "error_description": description,
        }),
    )
}

fn escape_html(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

fn render_consent_html(
    client_name: &str,
    redirect_uri: &str,
    signed_req: &str,
    error_message: Option<&str>,
) -> String {
    let escaped_name = escape_html(client_name);
    let redirect_host = Url::parse(redirect_uri)
        .ok()
        .and_then(|u| u.host_str().map(str::to_string))
        .unwrap_or_else(|| redirect_uri.to_string());
    let escaped_host = escape_html(&redirect_host);
    let escaped_req = escape_html(signed_req);
    let error_html = match error_message {
        Some(msg) => format!("<div class=\"err\" role=\"alert\">{}</div>", escape_html(msg)),
        None => String::new(),
    };

    format!(
        r#"<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Authorize Resonant MCP</title>
<style>
  :root {{ color-scheme: light dark; --bg:#fafafa; --card:#fff; --ink:#111; --muted:#666; --line:#e5e5e5; --btn:#111; --btn-ink:#fff; --err:#b91c1c; --err-bg:#fef2f2; }}
  @media (prefers-color-scheme: dark) {{
    :root {{ --bg:#0a0a0a; --card:#141414; --ink:#f5f5f5; --muted:#a1a1a1; --line:#262626; --btn:#f5f5f5; --btn-ink:#0a0a0a; --err:#f87171; --err-bg:#2a1215; }}
  }}
  * {{ box-sizing: border-box; }}
  body {{ margin:0; min-height:100vh; display:grid; place-items:center; padding:20px; background:var(--bg); color:var(--ink); font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Inter,sans-serif; }}
  .card {{ width:100%; max-width:410px; background:var(--card); border:1px solid var(--line); border-radius:14px; padding:24px; }}
  h1 {{ margin:0 0 8px; font-size:18px; font-weight:600; letter-spacing:-0.01em; }}
  p {{ margin:0 0 16px; color:var(--muted); font-size:13.5px; }}
  strong {{ color:var(--ink); font-weight:600; }}
  .err {{ margin:0 0 14px; padding:10px 12px; border-radius:8px; border:1px solid var(--err); background:var(--err-bg); color:var(--err); font-size:13px; }}
  label {{ display:block; margin-bottom:6px; font-size:12.5px; font-weight:500; color:var(--ink); }}
  input[type=text] {{ width:100%; padding:10px 12px; border-radius:9px; border:1px solid var(--line); background:var(--bg); color:var(--ink); font:15px/1.4 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace; letter-spacing:0.08em; text-transform:uppercase; }}
  input[type=text]:focus {{ outline:2px solid var(--ink); outline-offset:1px; }}
  .row {{ display:flex; gap:10px; margin-top:16px; }}
  button {{ flex:1; padding:10px 14px; border-radius:9px; border:1px solid var(--line); font:500 13.5px/1.2 inherit; cursor:pointer; }}
  button.primary {{ background:var(--btn); color:var(--btn-ink); border-color:var(--btn); }}
  button.ghost {{ background:transparent; color:var(--ink); }}
  .meta {{ margin-top:14px; font-size:12px; color:var(--muted); }}
</style>
</head>
<body>
  <main class="card">
    <h1>Connect to Resonant</h1>
    <p><strong>{escaped_name}</strong> wants read &amp; search access to your Resonant workspace over MCP (callback: <code>{escaped_host}</code>).</p>
    {error_html}
    <form method="post" action="/oauth/mcp/authorize">
      <input type="hidden" name="auth_req" value="{escaped_req}" />
      <label for="pairing_code">Pairing code (from Resonant desktop)</label>
      <input id="pairing_code" name="pairing_code" type="text" placeholder="XXXX-XXXX" autocomplete="one-time-code" required autofocus />
      <div class="row">
        <button class="ghost" type="submit" name="decision" value="deny" formnovalidate>Deny</button>
        <button class="primary" type="submit" name="decision" value="approve">Authorize</button>
      </div>
    </form>
    <p class="meta">Scope: workspace search &amp; tools only. Revoke anytime in Resonant.</p>
  </main>
</body>
</html>"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn oauth_dcr_pkce_pairing_and_revocation_flow() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = MCPAuthManager::new(dir.path()).unwrap();

        let pairing = mgr.pairing_code();
        assert_eq!(pairing.len(), 9);
        assert_eq!(pairing.chars().nth(4), Some('-'));

        let bearer = mgr.bearer_token();
        assert!(bearer.starts_with("rmcp_"));
        assert!(mgr.verify_bearer_or_oauth_token(&bearer).authorized);
        assert!(!mgr.verify_bearer_or_oauth_token("wrong").authorized);

        // DCR requires valid redirect URIs
        let (bad_st, _) = mgr.handle_register(br#"{"client_name":"Bad","redirect_uris":["http://evil.example/cb"]}"#);
        assert_eq!(bad_st, StatusCode::BAD_REQUEST);

        let (reg_st, reg_val) = mgr.handle_register(
            br#"{"client_name":"Claude.ai","redirect_uris":["https://claude.ai/api/mcp/auth_callback"]}"#,
        );
        assert_eq!(reg_st, StatusCode::CREATED);
        let client_id = reg_val["client_id"].as_str().unwrap().to_string();
        assert!(client_id.starts_with("rc_"));

        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));

        let mut query = HashMap::new();
        query.insert("client_id".into(), client_id.clone());
        query.insert(
            "redirect_uri".into(),
            "https://claude.ai/api/mcp/auth_callback".into(),
        );
        query.insert("response_type".into(), "code".into());
        query.insert("code_challenge".into(), challenge);
        query.insert("code_challenge_method".into(), "S256".into());
        query.insert("state".into(), "xyz123".into());

        let OAuthAuthorizeResponse::Html { status, html } = mgr.handle_authorize_get(&query) else {
            panic!("expected consent HTML");
        };
        assert_eq!(status, StatusCode::OK);
        assert!(html.contains("Claude.ai"));

        // Extract auth_req value from hidden input
        let marker = "name=\"auth_req\" value=\"";
        let start = html.find(marker).unwrap() + marker.len();
        let end = html[start..].find('"').unwrap() + start;
        let auth_req = &html[start..end];

        // Wrong pairing code returns 403
        let bad_form = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("auth_req", auth_req)
            .append_pair("pairing_code", "ZZZZ-ZZZZ")
            .append_pair("decision", "approve")
            .finish();
        let OAuthAuthorizeResponse::Html { status: bad_post_st, .. } =
            mgr.handle_authorize_post(bad_form.as_bytes())
        else {
            panic!("expected error html");
        };
        assert_eq!(bad_post_st, StatusCode::FORBIDDEN);

        // Correct pairing code (lowercase without dash) issues redirect with code
        let compact_pairing = pairing.replace('-', "").to_ascii_lowercase();
        let good_form = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("auth_req", auth_req)
            .append_pair("pairing_code", &compact_pairing)
            .append_pair("decision", "approve")
            .finish();
        let OAuthAuthorizeResponse::Redirect { location } =
            mgr.handle_authorize_post(good_form.as_bytes())
        else {
            panic!("expected redirect");
        };
        let parsed = Url::parse(&location).unwrap();
        let params: HashMap<String, String> = parsed.query_pairs().into_owned().collect();
        assert_eq!(params.get("state").map(String::as_str), Some("xyz123"));
        let code = params.get("code").unwrap().clone();

        // Wrong PKCE verifier fails without issuing token
        let wrong_token_body = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("grant_type", "authorization_code")
            .append_pair("code", &code)
            .append_pair("client_id", &client_id)
            .append_pair("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
            .append_pair("code_verifier", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
            .finish();
        let (pkce_st, _, _) =
            mgr.handle_token(Some("application/x-www-form-urlencoded"), wrong_token_body.as_bytes());
        assert_eq!(pkce_st, StatusCode::BAD_REQUEST);

        // Replay of consumed code also fails
        let good_token_body = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("grant_type", "authorization_code")
            .append_pair("code", &code)
            .append_pair("client_id", &client_id)
            .append_pair("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
            .append_pair("code_verifier", verifier)
            .finish();
        let (replay_st, _, _) =
            mgr.handle_token(Some("application/x-www-form-urlencoded"), good_token_body.as_bytes());
        assert_eq!(replay_st, StatusCode::BAD_REQUEST);

        // Fresh approval + valid PKCE verifier succeeds
        let OAuthAuthorizeResponse::Redirect { location: loc2 } =
            mgr.handle_authorize_post(good_form.as_bytes())
        else {
            panic!("expected redirect 2");
        };
        let code2 = Url::parse(&loc2)
            .unwrap()
            .query_pairs()
            .find(|(k, _)| k == "code")
            .unwrap()
            .1
            .into_owned();
        let token_body2 = url::form_urlencoded::Serializer::new(String::new())
            .append_pair("grant_type", "authorization_code")
            .append_pair("code", &code2)
            .append_pair("client_id", &client_id)
            .append_pair("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
            .append_pair("code_verifier", verifier)
            .finish();
        let (ok_st, token_val, created_client) =
            mgr.handle_token(Some("application/x-www-form-urlencoded"), token_body2.as_bytes());
        assert_eq!(ok_st, StatusCode::OK);
        assert!(created_client.is_some());
        let access_token = token_val["access_token"].as_str().unwrap().to_string();
        assert!(access_token.starts_with("rmcp_oauth_"));
        assert!(mgr.verify_bearer_or_oauth_token(&access_token).authorized);

        // Reloading from disk preserves hashed client and verifies token
        let reloaded = MCPAuthManager::new(dir.path()).unwrap();
        assert!(reloaded.verify_bearer_or_oauth_token(&access_token).authorized);
        assert_eq!(reloaded.oauth_clients_public().len(), 1);
        let raw_file = std::fs::read_to_string(dir.path().join("mcp-auth.json")).unwrap();
        assert!(!raw_file.contains(&access_token));

        // Revoking removes access
        let cid = reloaded.oauth_clients_public()[0].id.clone();
        assert!(reloaded.revoke_client(Some(&cid), false).unwrap());
        assert!(!reloaded.verify_bearer_or_oauth_token(&access_token).authorized);
    }
}
