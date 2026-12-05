pub mod pairing;
pub mod stream;

use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::time::{Duration, Instant};

use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::Sha256;
use tracing::{info, warn};
use uuid::Uuid;

use crate::settings::{AICommandFolderBinding, key_hint};
use stream::{
    normalize_step_note, parse_single_response, scrub_credentials, CommandStreamEvent,
    CommandStreamParser, CommandStreamSummary, SingleResponseOutcome,
};

type HmacSha256 = Hmac<Sha256>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "kebab-case")]
pub enum CommandWebhookPreset {
    Grokbot,
    Openclaw,
    AgentThread,
    #[default]
    Custom,
}

impl CommandWebhookPreset {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Grokbot => "grokbot",
            Self::Openclaw => "openclaw",
            Self::AgentThread => "agent-thread",
            Self::Custom => "custom",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "grokbot" => Self::Grokbot,
            "openclaw" => Self::Openclaw,
            "agent-thread" => Self::AgentThread,
            _ => Self::Custom,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum CommandWebhookAuthMode {
    None,
    #[default]
    Bearer,
    Header,
    Hmac,
}

impl CommandWebhookAuthMode {
    pub fn wire(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Bearer => "bearer",
            Self::Header => "header",
            Self::Hmac => "hmac",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "none" => Self::None,
            "header" => Self::Header,
            "hmac" => Self::Hmac,
            _ => Self::Bearer,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum CommandWebhookPayloadFormat {
    #[default]
    Text,
    Message,
    Prompt,
    Content,
    Envelope,
}

impl CommandWebhookPayloadFormat {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::Message => "message",
            Self::Prompt => "prompt",
            Self::Content => "content",
            Self::Envelope => "envelope",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "message" => Self::Message,
            "prompt" => Self::Prompt,
            "content" => Self::Content,
            "envelope" => Self::Envelope,
            _ => Self::Text,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CommandWebhookDestination {
    pub id: String,
    pub name: String,
    pub preset: CommandWebhookPreset,
    pub url: String,
    pub auth_mode: CommandWebhookAuthMode,
    pub auth_header_name: Option<String>,
    pub signature_prefix: Option<String>,
    pub payload_format: CommandWebhookPayloadFormat,
    pub trigger_prefix: Option<String>,
    pub include_context: bool,
    pub extra_header_names: Vec<String>,
    pub enabled: bool,
}

impl Default for CommandWebhookDestination {
    fn default() -> Self {
        Self {
            id: make_webhook_id(),
            name: String::new(),
            preset: CommandWebhookPreset::Custom,
            url: String::new(),
            auth_mode: CommandWebhookAuthMode::Bearer,
            auth_header_name: None,
            signature_prefix: None,
            payload_format: CommandWebhookPayloadFormat::Text,
            trigger_prefix: None,
            include_context: false,
            extra_header_names: Vec::new(),
            enabled: true,
        }
    }
}

impl CommandWebhookDestination {
    pub fn host(&self) -> Option<String> {
        validate_webhook_url(&self.url).ok().map(|(_, host, _)| host)
    }

    pub fn resolved_auth_header_name(&self) -> &str {
        self.auth_header_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("X-API-Key")
    }

    pub fn resolved_signature_header_name(&self) -> &str {
        self.auth_header_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("X-Resonant-Signature")
    }

    pub fn resolved_signature_prefix(&self) -> &str {
        self.signature_prefix.as_deref().unwrap_or("sha256=")
    }

    pub fn to_dto(
        &self,
        secret: Option<&str>,
        stored_header_names: Option<Vec<String>>,
    ) -> CommandWebhookDTO {
        let hint = secret.and_then(key_hint);
        let mut header_names = match stored_header_names {
            Some(names) if !names.is_empty() => names,
            _ => self.extra_header_names.clone(),
        };
        header_names.sort();
        CommandWebhookDTO {
            id: self.id.clone(),
            name: self.name.clone(),
            preset: self.preset.wire().to_string(),
            url: self.url.clone(),
            host: self.host(),
            auth_mode: self.auth_mode.wire().to_string(),
            auth_header_name: self.auth_header_name.clone(),
            signature_prefix: self.signature_prefix.clone(),
            payload_format: self.payload_format.wire().to_string(),
            trigger_prefix: self.trigger_prefix.clone(),
            include_context: self.include_context,
            extra_header_names: header_names,
            enabled: self.enabled,
            has_secret: hint.is_some(),
            secret_hint: hint,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandWebhookDTO {
    pub id: String,
    pub name: String,
    pub preset: String,
    pub url: String,
    pub host: Option<String>,
    pub auth_mode: String,
    pub auth_header_name: Option<String>,
    pub signature_prefix: Option<String>,
    pub payload_format: String,
    pub trigger_prefix: Option<String>,
    pub include_context: bool,
    pub extra_header_names: Vec<String>,
    pub enabled: bool,
    pub has_secret: bool,
    pub secret_hint: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SaveCommandWebhookParams {
    pub id: Option<String>,
    pub name: String,
    pub preset: Option<String>,
    pub url: String,
    pub auth_mode: Option<String>,
    pub auth_header_name: Option<String>,
    pub signature_prefix: Option<String>,
    pub payload_format: Option<String>,
    pub trigger_prefix: Option<String>,
    pub include_context: Option<bool>,
    pub extra_headers: Option<HashMap<String, String>>,
    pub keep_extra_header_names: Option<Vec<String>>,
    pub enabled: Option<bool>,
    pub secret: Option<String>,
    pub clear_secret: Option<bool>,
    pub set_as_default: Option<bool>,
    #[serde(default)]
    pub pairing_session_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CommandWebhookTestResult {
    pub ok: bool,
    pub status_code: Option<u16>,
    pub latency_ms: u64,
    pub message: String,
    pub response_preview: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct CommandExecutionContext {
    pub folder_path: Option<String>,
    pub app_name: Option<String>,
    pub bundle_id: Option<String>,
    pub window_title: Option<String>,
    pub selected_text: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CommandLaunchOutcome {
    pub opened: bool,
    pub client_id: String,
    pub client_name: String,
    pub method: String,
    pub copied_to_clipboard: bool,
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub steps: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_id: Option<String>,
    #[serde(skip)]
    pub delivered_prompt: bool,
}

#[derive(Debug, Clone)]
pub struct ResolvedCommandRoute<'a> {
    pub bot_id: String,
    pub folder_path: Option<String>,
    pub effective_prompt: String,
    pub matched_webhook: Option<&'a CommandWebhookDestination>,
}

pub fn make_webhook_id() -> String {
    format!("webhook-{}", Uuid::new_v4().to_string().to_lowercase())
}

pub fn is_valid_webhook_id(raw: &str) -> bool {
    let trimmed = raw.trim();
    trimmed.starts_with("webhook-")
        && trimmed.len() > "webhook-".len()
        && trimmed.len() <= 96
        && !trimmed.contains("..")
        && trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

pub fn command_webhook_secret_name(id: &str) -> String {
    format!("commandWebhookSecret_{}", id.trim())
}

pub fn command_webhook_headers_secret_name(id: &str) -> String {
    format!("commandWebhookHeaders_{}", id.trim())
}

pub fn is_loopback_host(host: &str) -> bool {
    let clean = host.trim().trim_start_matches('[').trim_end_matches(']');
    clean.eq_ignore_ascii_case("localhost")
        || clean.parse::<IpAddr>().is_ok_and(|ip| match ip {
            IpAddr::V4(v4) => v4 == Ipv4Addr::LOCALHOST,
            IpAddr::V6(v6) => v6 == Ipv6Addr::LOCALHOST,
        })
}

pub fn webhook_endpoint_origin(raw: &str) -> Option<String> {
    let (parsed, _, _) = validate_webhook_url(raw).ok()?;
    let scheme = parsed.scheme().to_ascii_lowercase();
    let port = parsed
        .port()
        .unwrap_or_else(|| if scheme == "https" { 443 } else { 80 });
    let host = parsed.host_str()?.to_ascii_lowercase();
    let bare = host.trim_start_matches('[').trim_end_matches(']');
    let formatted_host = if bare.contains(':') {
        format!("[{bare}]")
    } else {
        bare.to_string()
    };
    Some(format!("{scheme}://{formatted_host}:{port}"))
}

pub fn validate_webhook_url(raw: &str) -> Result<(url::Url, String, bool), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("Enter a webhook URL.".to_string());
    }
    let parsed = url::Url::parse(trimmed)
        .map_err(|_| "Webhook URL must use https:// (or http://localhost).".to_string())?;
    let Some(host_raw) = parsed.host_str() else {
        return Err("Webhook URL must include a host.".to_string());
    };
    if host_raw.is_empty() {
        return Err("Webhook URL must include a host.".to_string());
    }
    let is_local = is_loopback_host(host_raw);
    match parsed.scheme() {
        "https" => {}
        "http" if is_local => {}
        _ => {
            return Err("Webhook URL must use https:// (or http://localhost).".to_string());
        }
    }
    let formatted_host = match parsed.port() {
        Some(port) => format!("{host_raw}:{port}"),
        None => host_raw.to_string(),
    };
    Ok((parsed, formatted_host, is_local))
}

fn strip_prefix_ignore_case<'a>(haystack: &'a str, prefix: &str) -> Option<&'a str> {
    let mut h_chars = haystack.char_indices();
    let mut p_chars = prefix.chars();
    loop {
        match p_chars.next() {
            None => {
                let byte_idx = h_chars.next().map(|(i, _)| i).unwrap_or(haystack.len());
                return Some(&haystack[byte_idx..]);
            }
            Some(pc) => {
                let (_, hc) = h_chars.next()?;
                if hc.to_lowercase().ne(pc.to_lowercase()) {
                    return None;
                }
            }
        }
    }
}

pub fn match_spoken_prefix<'a>(
    prompt: &str,
    webhooks: &'a [CommandWebhookDestination],
) -> Option<(&'a CommandWebhookDestination, String)> {
    let trimmed_prompt = prompt.trim();
    if trimmed_prompt.is_empty() {
        return None;
    }

    let mut candidates: Vec<(&CommandWebhookDestination, &str)> = webhooks
        .iter()
        .filter(|w| w.enabled && is_valid_webhook_id(&w.id))
        .filter_map(|w| {
            let prefix = w.trigger_prefix.as_deref()?.trim();
            if prefix.is_empty() {
                None
            } else {
                Some((w, prefix))
            }
        })
        .collect();
    candidates.sort_by(|a, b| b.1.chars().count().cmp(&a.1.chars().count()));

    for (webhook, prefix) in candidates {
        let Some(mut rest) = strip_prefix_ignore_case(trimmed_prompt, prefix) else {
            continue;
        };
        let mut chars = rest.chars();
        let Some(first) = chars.next() else {
            continue;
        };
        let starts_with_space = first.is_whitespace();
        let starts_with_punct = matches!(first, ',' | ':' | '-');
        let starts_with_period_space =
            first == '.' && chars.next().is_some_and(|c| c.is_whitespace());

        if !starts_with_space && !starts_with_punct && !starts_with_period_space {
            continue;
        }

        rest = rest.trim_start();
        if let Some(ch) = rest.chars().next() {
            if matches!(ch, ',' | ':' | '-') {
                rest = rest[ch.len_utf8()..].trim_start();
            } else if ch == '.' && rest[1..].chars().next().is_some_and(|c| c.is_whitespace()) {
                rest = rest[1..].trim_start();
            }
        }

        let stripped = rest.trim();
        if stripped.is_empty() {
            continue;
        }
        return Some((webhook, stripped.to_string()));
    }
    None
}

fn is_windows_style_path(path: &str) -> bool {
    let b = path.as_bytes();
    (b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':')
        || path.starts_with("\\\\")
        || path.contains('\\')
}

pub fn normalize_command_folder(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let bytes = trimmed.as_bytes();
    if bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && trimmed[2..].chars().all(|c| c == '/' || c == '\\')
    {
        return trimmed[..3].to_string();
    }
    let mut s = trimmed.to_string();
    while s.len() > 1 && (s.ends_with('/') || s.ends_with('\\')) {
        s.pop();
    }
    s
}

fn canonical_folder_for_match(raw: &str) -> String {
    let norm = normalize_command_folder(raw);
    if norm.is_empty() {
        return String::new();
    }
    if is_windows_style_path(&norm) {
        let mut w = norm.replace('\\', "/");
        let wb = w.as_bytes();
        if wb.len() == 2 && wb[0].is_ascii_alphabetic() && wb[1] == b':' {
            w.push('/');
        }
        return w.to_ascii_lowercase();
    }
    norm
}

pub fn folder_matches_binding(folder: &str, binding_path: &str) -> bool {
    let f = canonical_folder_for_match(folder);
    let b = canonical_folder_for_match(binding_path);
    if f.is_empty() || b.is_empty() {
        return false;
    }
    if f == b {
        return true;
    }
    if b == "/" {
        return f.starts_with('/');
    }
    let bytes = b.as_bytes();
    if bytes.len() == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'/' {
        return f.starts_with(&b);
    }
    f.starts_with(&format!("{b}/"))
}

pub fn resolve_command_route<'a>(
    prompt: &str,
    explicit_bot_id: Option<&str>,
    explicit_folder_path: Option<&str>,
    default_folder: &str,
    bindings: &[AICommandFolderBinding],
    default_bot_id: &str,
    webhooks: &'a [CommandWebhookDestination],
) -> ResolvedCommandRoute<'a> {
    let trimmed_prompt = prompt.trim().to_string();
    let explicit_folder = explicit_folder_path
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let default_folder_opt = {
        let t = default_folder.trim();
        if t.is_empty() {
            None
        } else {
            Some(t.to_string())
        }
    };
    let active_folder = explicit_folder.or(default_folder_opt);

    if let Some(bot) = explicit_bot_id.map(str::trim).filter(|s| !s.is_empty()) {
        return ResolvedCommandRoute {
            bot_id: bot.to_string(),
            folder_path: active_folder,
            effective_prompt: trimmed_prompt,
            matched_webhook: webhooks
                .iter()
                .find(|w| is_valid_webhook_id(&w.id) && w.id == bot),
        };
    }

    if let Some((webhook, stripped)) = match_spoken_prefix(&trimmed_prompt, webhooks) {
        return ResolvedCommandRoute {
            bot_id: webhook.id.clone(),
            folder_path: active_folder,
            effective_prompt: stripped,
            matched_webhook: Some(webhook),
        };
    }

    if let Some(ref folder) = active_folder {
        let mut best: Option<(&AICommandFolderBinding, usize)> = None;
        for b in bindings {
            let bid = b.bot_id.trim();
            if bid.is_empty() || !folder_matches_binding(folder, &b.folder_path) {
                continue;
            }
            let norm_len = canonical_folder_for_match(&b.folder_path).len();
            if best.is_none_or(|(_, len)| norm_len > len) {
                best = Some((b, norm_len));
            }
        }
        if let Some((binding, _)) = best {
            let bot = binding.bot_id.trim().to_string();
            return ResolvedCommandRoute {
                matched_webhook: webhooks
                    .iter()
                    .find(|w| is_valid_webhook_id(&w.id) && w.id == bot),
                bot_id: bot,
                folder_path: active_folder,
                effective_prompt: trimmed_prompt,
            };
        }
    }

    let fallback = default_bot_id.trim();
    let bot_id = if fallback.is_empty() {
        "claude-code".to_string()
    } else {
        fallback.to_string()
    };
    ResolvedCommandRoute {
        matched_webhook: webhooks
            .iter()
            .find(|w| is_valid_webhook_id(&w.id) && w.id == bot_id),
        bot_id,
        folder_path: active_folder,
        effective_prompt: trimmed_prompt,
    }
}

pub fn merged_extra_headers(
    previous: &HashMap<String, String>,
    keep_names: Option<&[String]>,
    supplied: Option<&HashMap<String, String>>,
) -> HashMap<String, String> {
    let mut merged: HashMap<String, String> = HashMap::new();
    if let Some(keep) = keep_names {
        for raw_keep in keep {
            let trimmed_keep = raw_keep.trim_matches([' ', '\t']);
            if trimmed_keep.is_empty() {
                continue;
            }
            if let Some(val) = previous.get(trimmed_keep).or_else(|| {
                previous
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case(trimmed_keep))
                    .map(|(_, v)| v)
            }) {
                let old_keys: Vec<String> = merged
                    .keys()
                    .filter(|k| k.eq_ignore_ascii_case(trimmed_keep))
                    .cloned()
                    .collect();
                for k in old_keys {
                    merged.remove(&k);
                }
                merged.insert(trimmed_keep.to_string(), val.clone());
            }
        }
    }
    if let Some(extra) = supplied {
        for (raw_k, raw_v) in extra {
            let k = raw_k.trim_matches([' ', '\t']);
            let v = raw_v.trim_matches([' ', '\t']);
            if !k.is_empty() && !v.is_empty() {
                let old_keys: Vec<String> = merged
                    .keys()
                    .filter(|existing_k| existing_k.eq_ignore_ascii_case(k))
                    .cloned()
                    .collect();
                for ok in old_keys {
                    merged.remove(&ok);
                }
                merged.insert(k.to_string(), v.to_string());
            }
        }
    }
    merged
}

pub fn make_destination_from_save(
    id: String,
    params: &SaveCommandWebhookParams,
    name: String,
    mut extra_header_names: Vec<String>,
) -> CommandWebhookDestination {
    extra_header_names.sort();
    CommandWebhookDestination {
        id,
        name,
        preset: params
            .preset
            .as_deref()
            .map(CommandWebhookPreset::from_wire)
            .unwrap_or(CommandWebhookPreset::Custom),
        url: params.url.trim().to_string(),
        auth_mode: params
            .auth_mode
            .as_deref()
            .map(CommandWebhookAuthMode::from_wire)
            .unwrap_or(CommandWebhookAuthMode::Bearer),
        auth_header_name: params
            .auth_header_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        signature_prefix: params.signature_prefix.clone(),
        payload_format: params
            .payload_format
            .as_deref()
            .map(CommandWebhookPayloadFormat::from_wire)
            .unwrap_or(CommandWebhookPayloadFormat::Text),
        trigger_prefix: params
            .trigger_prefix
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        include_context: params.include_context.unwrap_or(false),
        extra_header_names,
        enabled: params.enabled.unwrap_or(true),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedHeaderConfig {
    pub cleaned_secret: String,
    pub auth_header_name: Option<String>,
    pub signature_prefix: String,
    pub cleaned_extra_headers: Vec<(String, String)>,
}

pub struct CommandWebhookSender {
    http: Result<reqwest::Client, String>,
    stream_http: Result<reqwest::Client, String>,
}

impl Default for CommandWebhookSender {
    fn default() -> Self {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(10))
            .build()
            .map_err(|err| format!("Could not initialize webhook HTTP client ({err})."));
        let stream_http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .build()
            .map_err(|err| format!("Could not initialize streaming webhook HTTP client ({err})."));
        Self { http, stream_http }
    }
}

impl CommandWebhookSender {
    pub fn build_body(
        prompt: &str,
        delivery_id: &str,
        timestamp_iso: &str,
        format: CommandWebhookPayloadFormat,
        include_context: bool,
        context: Option<&CommandExecutionContext>,
        destination_name: &str,
    ) -> Value {
        let mut root = Map::new();
        match format {
            CommandWebhookPayloadFormat::Text => {
                root.insert("text".into(), Value::String(prompt.to_string()));
            }
            CommandWebhookPayloadFormat::Message => {
                root.insert("message".into(), Value::String(prompt.to_string()));
            }
            CommandWebhookPayloadFormat::Prompt => {
                root.insert("prompt".into(), Value::String(prompt.to_string()));
            }
            CommandWebhookPayloadFormat::Content => {
                root.insert("content".into(), Value::String(prompt.to_string()));
            }
            CommandWebhookPayloadFormat::Envelope => {
                root.insert("event".into(), Value::String("command.triggered".into()));
                root.insert("deliveryId".into(), Value::String(delivery_id.to_string()));
                root.insert("timestamp".into(), Value::String(timestamp_iso.to_string()));
                root.insert("source".into(), Value::String("resonant".into()));
                root.insert("target".into(), Value::String(destination_name.to_string()));
                root.insert("text".into(), Value::String(prompt.to_string()));
            }
        }

        if include_context {
            if let Some(ctx) = context {
                let mut c = Map::new();
                if let Some(folder) = ctx.folder_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    c.insert("folder".into(), Value::String(folder.to_string()));
                }
                if let Some(app) = ctx.app_name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    c.insert("appName".into(), Value::String(app.to_string()));
                }
                if let Some(bundle) = ctx.bundle_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    c.insert("bundleId".into(), Value::String(bundle.to_string()));
                }
                if let Some(title) = ctx.window_title.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    let clipped: String = title.chars().take(200).collect();
                    c.insert("windowTitle".into(), Value::String(clipped));
                }
                if let Some(sel) = ctx.selected_text.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    let clipped: String = sel.chars().take(2000).collect();
                    c.insert("selectedText".into(), Value::String(clipped));
                }
                if !c.is_empty() {
                    root.insert("context".into(), Value::Object(c));
                }
            }
        }

        Value::Object(root)
    }

    pub fn sign_hmac(timestamp: &str, body_bytes: &[u8], secret: &str) -> String {
        let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).expect("HMAC accepts any key");
        mac.update(timestamp.as_bytes());
        mac.update(b".");
        mac.update(body_bytes);
        hex::encode(mac.finalize().into_bytes())
    }

    pub fn validate_headers_and_auth(
        destination: &CommandWebhookDestination,
        secret: Option<&str>,
        extra_headers: &HashMap<String, String>,
        require_secret: bool,
    ) -> Result<ValidatedHeaderConfig, String> {
        let raw_secret = secret.unwrap_or("");
        if contains_disallowed_header_bytes(raw_secret) {
            return Err("Webhook key contains invalid control characters.".to_string());
        }
        let cleaned_secret = raw_secret.trim_matches([' ', '\t']).to_string();
        if require_secret
            && destination.auth_mode != CommandWebhookAuthMode::None
            && cleaned_secret.is_empty()
        {
            return Err(format!(
                "Missing webhook key or secret for {}.",
                destination.name
            ));
        }

        let (auth_header_name, signature_prefix) = match destination.auth_mode {
            CommandWebhookAuthMode::None => (None, String::new()),
            CommandWebhookAuthMode::Bearer => (Some("Authorization".to_string()), String::new()),
            CommandWebhookAuthMode::Header => {
                let hdr = destination
                    .resolved_auth_header_name()
                    .trim_matches([' ', '\t']);
                if !is_valid_header_token(hdr) {
                    return Err(format!("Authentication header name '{hdr}' is invalid."));
                }
                if is_reserved_header(hdr) {
                    return Err(format!(
                        "Authentication header '{hdr}' cannot use a reserved header name."
                    ));
                }
                (Some(hdr.to_string()), String::new())
            }
            CommandWebhookAuthMode::Hmac => {
                let hdr = destination
                    .resolved_signature_header_name()
                    .trim_matches([' ', '\t']);
                if !is_valid_header_token(hdr) {
                    return Err(format!("Signature header name '{hdr}' is invalid."));
                }
                if is_reserved_header(hdr) {
                    return Err(format!(
                        "Signature header '{hdr}' cannot use a reserved header name."
                    ));
                }
                let raw_prefix = destination.resolved_signature_prefix();
                if contains_disallowed_header_bytes(raw_prefix) {
                    return Err(
                        "Signature prefix contains invalid control characters.".to_string()
                    );
                }
                (Some(hdr.to_string()), raw_prefix.to_string())
            }
        };

        let mut sorted_extra: Vec<(&String, &String)> = extra_headers.iter().collect();
        sorted_extra.sort_by(|a, b| a.0.cmp(b.0));

        let mut cleaned_extra = Vec::new();
        let mut seen_lower = HashSet::new();
        let auth_lower = auth_header_name.as_deref().map(|h| h.to_ascii_lowercase());

        for (raw_k, raw_v) in sorted_extra {
            let k = raw_k.trim_matches([' ', '\t']);
            if !is_valid_header_token(k) {
                return Err(format!("Invalid custom header name '{k}'."));
            }
            let lower_k = k.to_ascii_lowercase();
            if is_reserved_header(&lower_k) {
                return Err(format!("Custom header '{k}' is reserved."));
            }
            if auth_lower.as_deref() == Some(lower_k.as_str()) {
                return Err(format!(
                    "Custom header '{k}' conflicts with authentication header."
                ));
            }
            if !seen_lower.insert(lower_k) {
                return Err(format!("Duplicate custom header '{k}'."));
            }
            if contains_disallowed_header_bytes(raw_v) {
                return Err(format!(
                    "Custom header '{k}' contains invalid control characters."
                ));
            }
            let v = raw_v.trim_matches([' ', '\t']);
            if v.is_empty() {
                return Err(format!("Custom header '{k}' cannot be empty."));
            }
            cleaned_extra.push((k.to_string(), v.to_string()));
        }

        Ok(ValidatedHeaderConfig {
            cleaned_secret,
            auth_header_name,
            signature_prefix,
            cleaned_extra_headers: cleaned_extra,
        })
    }

    pub async fn send(
        &self,
        destination: &CommandWebhookDestination,
        prompt: &str,
        secret: Option<&str>,
        extra_headers: &HashMap<String, String>,
        hipaa_mode: bool,
        context: Option<&CommandExecutionContext>,
    ) -> CommandWebhookTestResult {
        let started = Instant::now();
        let http = match &self.http {
            Ok(client) => client,
            Err(err) => {
                return CommandWebhookTestResult {
                    ok: false,
                    status_code: None,
                    latency_ms: 0,
                    message: err.clone(),
                    response_preview: None,
                };
            }
        };

        let trimmed_prompt = prompt.trim();
        if trimmed_prompt.is_empty() {
            return CommandWebhookTestResult {
                ok: false,
                status_code: None,
                latency_ms: 0,
                message: "No command text provided.".to_string(),
                response_preview: None,
            };
        }

        let (parsed_url, host, is_localhost) = match validate_webhook_url(&destination.url) {
            Ok(v) => v,
            Err(err) => {
                return CommandWebhookTestResult {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: err,
                    response_preview: None,
                };
            }
        };

        if hipaa_mode && !is_localhost {
            return CommandWebhookTestResult {
                ok: false,
                status_code: None,
                latency_ms: started.elapsed().as_millis() as u64,
                message: "Remote command webhooks are blocked while HIPAA Mode is enabled.".to_string(),
                response_preview: None,
            };
        }

        let validated_headers = match Self::validate_headers_and_auth(
            destination,
            secret,
            extra_headers,
            true,
        ) {
            Ok(cfg) => cfg,
            Err(msg) => {
                return CommandWebhookTestResult {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: msg,
                    response_preview: None,
                };
            }
        };

        let delivery_id = Uuid::new_v4().to_string();
        let now = chrono::Utc::now();
        let timestamp_iso = now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        let unix_ts = now.timestamp().to_string();

        let body_value = Self::build_body(
            trimmed_prompt,
            &delivery_id,
            &timestamp_iso,
            destination.payload_format,
            destination.include_context && !hipaa_mode,
            context,
            &destination.name,
        );
        let body_bytes = serde_json::to_vec(&body_value).unwrap_or_default();

        let mut req = http
            .post(parsed_url)
            .header("Content-Type", "application/json")
            .header("User-Agent", "Resonant/1.0")
            .header("X-Resonant-Delivery", &delivery_id)
            .header("X-Resonant-Event", "command.triggered");

        for (k, v) in &validated_headers.cleaned_extra_headers {
            req = req.header(k.as_str(), v.as_str());
        }

        match destination.auth_mode {
            CommandWebhookAuthMode::None => {}
            CommandWebhookAuthMode::Bearer => {
                req = req.header(
                    "Authorization",
                    format!("Bearer {}", validated_headers.cleaned_secret),
                );
            }
            CommandWebhookAuthMode::Header => {
                if let Some(ref header_name) = validated_headers.auth_header_name {
                    req = req.header(
                        header_name.as_str(),
                        validated_headers.cleaned_secret.as_str(),
                    );
                }
            }
            CommandWebhookAuthMode::Hmac => {
                if let Some(ref header_name) = validated_headers.auth_header_name {
                    let digest = Self::sign_hmac(
                        &unix_ts,
                        &body_bytes,
                        &validated_headers.cleaned_secret,
                    );
                    req = req
                        .header("X-Resonant-Timestamp", &unix_ts)
                        .header(
                            header_name.as_str(),
                            format!("{}{digest}", validated_headers.signature_prefix),
                        );
                }
            }
        }

        match req.body(body_bytes).send().await {
            Ok(mut resp) => {
                let status = resp.status().as_u16();
                let ok = resp.status().is_success();
                let latency_ms = started.elapsed().as_millis() as u64;
                let has_credentials = destination.auth_mode != CommandWebhookAuthMode::None
                    || !validated_headers.cleaned_extra_headers.is_empty();
                let preview = if has_credentials {
                    drop(resp);
                    None
                } else {
                    read_bounded_response_preview(&mut resp).await
                };
                info!(host = %host, status, latency_ms, "Command webhook response");
                let message = if ok {
                    format!("HTTP {status} · {host}")
                } else {
                    failure_message(status)
                };
                CommandWebhookTestResult {
                    ok,
                    status_code: Some(status),
                    latency_ms,
                    message,
                    response_preview: preview,
                }
            }
            Err(err) => {
                let latency_ms = started.elapsed().as_millis() as u64;
                warn!(host = %host, timed_out = err.is_timeout(), "Command webhook request failed");
                let message = if err.is_timeout() {
                    "Webhook timed out after 10s.".to_string()
                } else if err.is_connect() {
                    format!("Could not reach {host}.")
                } else {
                    format!("Webhook request failed ({err}).")
                };
                CommandWebhookTestResult {
                    ok: false,
                    status_code: None,
                    latency_ms,
                    message,
                    response_preview: None,
                }
            }
        }
    }

    pub async fn send_streaming<F>(
        &self,
        destination: &CommandWebhookDestination,
        prompt: &str,
        secret: Option<&str>,
        extra_headers: &HashMap<String, String>,
        hipaa_mode: bool,
        context: Option<&CommandExecutionContext>,
        delivery_id: &str,
        callback: Option<(&str, &str)>,
        mut cancel_rx: Option<tokio::sync::watch::Receiver<bool>>,
        mut on_event: F,
    ) -> CommandStreamSummary
    where
        F: FnMut(CommandStreamEvent) + Send,
    {
        const STREAM_TTFB_TIMEOUT: Duration = Duration::from_secs(15);
        const STREAM_CHUNK_IDLE_TIMEOUT: Duration = Duration::from_secs(60);
        const STREAM_MAX_DURATION: Duration = Duration::from_secs(180);
        const STREAM_MAX_BODY_BYTES: usize = 256 * 1024;

        let started = Instant::now();
        let http = match &self.stream_http {
            Ok(client) => client,
            Err(err) => {
                return CommandStreamSummary {
                    ok: false,
                    status_code: None,
                    latency_ms: 0,
                    message: err.clone(),
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                };
            }
        };

        let trimmed_prompt = prompt.trim();
        if trimmed_prompt.is_empty() {
            return CommandStreamSummary {
                ok: false,
                status_code: None,
                latency_ms: 0,
                message: "No command text provided.".to_string(),
                reply_text: None,
                steps: Vec::new(),
                is_async_ack: false,
            };
        }

        let (parsed_url, host, is_localhost) = match validate_webhook_url(&destination.url) {
            Ok(v) => v,
            Err(err) => {
                return CommandStreamSummary {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: err,
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                };
            }
        };

        if hipaa_mode && !is_localhost {
            return CommandStreamSummary {
                ok: false,
                status_code: None,
                latency_ms: started.elapsed().as_millis() as u64,
                message: "Remote command webhooks are blocked while HIPAA Mode is enabled."
                    .to_string(),
                reply_text: None,
                steps: Vec::new(),
                is_async_ack: false,
            };
        }

        let validated_headers = match Self::validate_headers_and_auth(
            destination,
            secret,
            extra_headers,
            true,
        ) {
            Ok(cfg) => cfg,
            Err(msg) => {
                return CommandStreamSummary {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: msg,
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                };
            }
        };

        let now = chrono::Utc::now();
        let timestamp_iso = now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
        let unix_ts = now.timestamp().to_string();

        let mut body_value = Self::build_body(
            trimmed_prompt,
            delivery_id,
            &timestamp_iso,
            destination.payload_format,
            destination.include_context && !hipaa_mode,
            context,
            &destination.name,
        );
        if is_localhost {
            if let (Some((cb_url, cb_tok)), Value::Object(map)) =
                (callback, &mut body_value)
            {
                if destination.payload_format == CommandWebhookPayloadFormat::Envelope {
                    map.insert(
                        "callback".into(),
                        serde_json::json!({ "url": cb_url, "token": cb_tok }),
                    );
                }
            }
        }
        let body_bytes = serde_json::to_vec(&body_value).unwrap_or_default();

        let mut req = http
            .post(parsed_url)
            .header("Content-Type", "application/json")
            .header(
                "Accept",
                "text/event-stream, application/x-ndjson, application/json, text/plain;q=0.9",
            )
            .header("User-Agent", "Resonant/1.0")
            .header("X-Resonant-Delivery", delivery_id)
            .header("X-Resonant-Event", "command.triggered");

        if is_localhost {
            if let Some((cb_url, cb_tok)) = callback {
                req = req
                    .header("X-Resonant-Callback-Url", cb_url)
                    .header("X-Resonant-Callback-Token", cb_tok);
            }
        }

        for (k, v) in &validated_headers.cleaned_extra_headers {
            req = req.header(k.as_str(), v.as_str());
        }

        match destination.auth_mode {
            CommandWebhookAuthMode::None => {}
            CommandWebhookAuthMode::Bearer => {
                req = req.header(
                    "Authorization",
                    format!("Bearer {}", validated_headers.cleaned_secret),
                );
            }
            CommandWebhookAuthMode::Header => {
                if let Some(ref header_name) = validated_headers.auth_header_name {
                    req = req.header(
                        header_name.as_str(),
                        validated_headers.cleaned_secret.as_str(),
                    );
                }
            }
            CommandWebhookAuthMode::Hmac => {
                if let Some(ref header_name) = validated_headers.auth_header_name {
                    let digest = Self::sign_hmac(
                        &unix_ts,
                        &body_bytes,
                        &validated_headers.cleaned_secret,
                    );
                    req = req
                        .header("X-Resonant-Timestamp", &unix_ts)
                        .header(
                            header_name.as_str(),
                            format!("{}{digest}", validated_headers.signature_prefix),
                        );
                }
            }
        }

        let mut secret_values: Vec<String> = Vec::new();
        if !validated_headers.cleaned_secret.is_empty() {
            secret_values.push(validated_headers.cleaned_secret.clone());
        }
        for (_, v) in &validated_headers.cleaned_extra_headers {
            if !v.is_empty() {
                secret_values.push(v.clone());
            }
        }
        let secret_refs: Vec<&str> = secret_values.iter().map(String::as_str).collect();

        let send_fut = req.body(body_bytes).send();
        let resp_res = if let Some(ref mut rx) = cancel_rx {
            tokio::select! {
                res = tokio::time::timeout(STREAM_TTFB_TIMEOUT, send_fut) => res,
                _ = wait_cancelled(rx) => {
                    return CommandStreamSummary {
                        ok: false,
                        status_code: None,
                        latency_ms: started.elapsed().as_millis() as u64,
                        message: "Command cancelled.".to_string(),
                        reply_text: None,
                        steps: Vec::new(),
                        is_async_ack: false,
                    };
                }
            }
        } else {
            tokio::time::timeout(STREAM_TTFB_TIMEOUT, send_fut).await
        };

        let mut resp = match resp_res {
            Ok(Ok(r)) => r,
            Ok(Err(err)) => {
                let msg = if err.is_connect() {
                    format!("Could not reach {host}.")
                } else {
                    format!("Webhook request failed ({err}).")
                };
                return CommandStreamSummary {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: msg,
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                };
            }
            Err(_) => {
                return CommandStreamSummary {
                    ok: false,
                    status_code: None,
                    latency_ms: started.elapsed().as_millis() as u64,
                    message: "Webhook timed out waiting for response.".to_string(),
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                };
            }
        };

        let status = resp.status().as_u16();
        let ok_status = resp.status().is_success();
        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_ascii_lowercase();

        let is_streaming_ct = content_type.contains("text/event-stream")
            || content_type.contains("ndjson")
            || content_type.contains("application/jsonl");

        if !ok_status {
            let mut err_buf = Vec::new();
            while err_buf.len() < 8192 {
                match tokio::time::timeout(Duration::from_secs(3), resp.chunk()).await {
                    Ok(Ok(Some(chunk))) => {
                        let take = (8192 - err_buf.len()).min(chunk.len());
                        err_buf.extend_from_slice(&chunk[..take]);
                    }
                    _ => break,
                }
            }
            let detail = match parse_single_response(&content_type, &err_buf, &secret_refs) {
                SingleResponseOutcome::Error(e) | SingleResponseOutcome::Reply(e) => Some(e),
                _ => None,
            };
            let msg = detail.unwrap_or_else(|| failure_message(status));
            return CommandStreamSummary {
                ok: false,
                status_code: Some(status),
                latency_ms: started.elapsed().as_millis() as u64,
                message: msg,
                reply_text: None,
                steps: Vec::new(),
                is_async_ack: false,
            };
        }

        if !is_streaming_ct {
            let mut body_buf = Vec::new();
            let total_deadline = tokio::time::Instant::now() + STREAM_MAX_DURATION;
            loop {
                let now_inst = tokio::time::Instant::now();
                if now_inst >= total_deadline {
                    break;
                }
                let wait_dur = STREAM_CHUNK_IDLE_TIMEOUT.min(total_deadline - now_inst);
                let next_chunk = if let Some(ref mut rx) = cancel_rx {
                    tokio::select! {
                        c = tokio::time::timeout(wait_dur, resp.chunk()) => c,
                        _ = wait_cancelled(rx) => {
                            return CommandStreamSummary {
                                ok: false,
                                status_code: Some(status),
                                latency_ms: started.elapsed().as_millis() as u64,
                                message: "Command cancelled.".to_string(),
                                reply_text: None,
                                steps: Vec::new(),
                                is_async_ack: false,
                            };
                        }
                    }
                } else {
                    tokio::time::timeout(wait_dur, resp.chunk()).await
                };

                match next_chunk {
                    Ok(Ok(Some(chunk))) => {
                        if body_buf.len().saturating_add(chunk.len()) > STREAM_MAX_BODY_BYTES {
                            let take = STREAM_MAX_BODY_BYTES.saturating_sub(body_buf.len());
                            body_buf.extend_from_slice(&chunk[..take]);
                            break;
                        }
                        body_buf.extend_from_slice(&chunk);
                    }
                    Ok(Ok(None)) => break,
                    Ok(Err(_)) | Err(_) => break,
                }
            }

            let latency_ms = started.elapsed().as_millis() as u64;
            return match parse_single_response(&content_type, &body_buf, &secret_refs) {
                SingleResponseOutcome::Reply(text) => CommandStreamSummary {
                    ok: true,
                    status_code: Some(status),
                    latency_ms,
                    message: format!("HTTP {status} · {host}"),
                    reply_text: Some(text),
                    steps: Vec::new(),
                    is_async_ack: false,
                },
                SingleResponseOutcome::AsyncAck(detail) => {
                    let clean_detail = detail.as_deref().map(str::trim).filter(|d| {
                        !d.is_empty()
                            && !matches!(
                                d.to_ascii_lowercase().as_str(),
                                "ok" | "accepted"
                                    | "queued"
                                    | "triggered"
                                    | "received"
                                    | "success"
                                    | "succeeded"
                                    | "started"
                                    | "pending"
                                    | "dispatched"
                                    | "scheduled"
                            )
                    });
                    CommandStreamSummary {
                        ok: true,
                        status_code: Some(status),
                        latency_ms,
                        message: clean_detail
                            .map(|d| format!("{d} · {}", destination.name))
                            .unwrap_or_else(|| format!("Sent to {}", destination.name)),
                        reply_text: None,
                        steps: Vec::new(),
                        is_async_ack: true,
                    }
                }
                SingleResponseOutcome::Error(err) => CommandStreamSummary {
                    ok: false,
                    status_code: Some(status),
                    latency_ms,
                    message: err,
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: false,
                },
                SingleResponseOutcome::Empty => CommandStreamSummary {
                    ok: true,
                    status_code: Some(status),
                    latency_ms,
                    message: format!("Sent to {}", destination.name),
                    reply_text: None,
                    steps: Vec::new(),
                    is_async_ack: true,
                },
            };
        }

        // Streaming SSE / NDJSON path
        let mut parser = CommandStreamParser::new();
        let mut total_bytes: usize = 0;
        let mut steps: Vec<String> = Vec::new();
        let mut delta_acc = String::new();
        let mut explicit_reply: Option<String> = None;
        let mut stream_error: Option<String> = None;
        let mut last_delta_emit = Instant::now() - Duration::from_secs(1);
        let total_deadline = tokio::time::Instant::now() + STREAM_MAX_DURATION;
        let mut transport_err: Option<String> = None;

        let mut handle_events = |events: Vec<CommandStreamEvent>| {
            for ev in events {
                match ev {
                    CommandStreamEvent::Step(note) => {
                        let clean = scrub_credentials(&note, &secret_refs);
                        if let Some(norm) = normalize_step_note(&clean) {
                            if steps.last().map(String::as_str) != Some(norm.as_str())
                                && steps.len() < 24
                            {
                                steps.push(norm.clone());
                            }
                            on_event(CommandStreamEvent::Step(norm));
                        }
                    }
                    CommandStreamEvent::Delta(chunk) => {
                        let clean = scrub_credentials(&chunk, &secret_refs);
                        delta_acc.push_str(&clean);
                        on_event(CommandStreamEvent::Delta(clean));
                        if last_delta_emit.elapsed() >= Duration::from_millis(400) {
                            last_delta_emit = Instant::now();
                            if let Some(note) = normalize_step_note(&delta_acc) {
                                on_event(CommandStreamEvent::Step(note));
                            }
                        }
                    }
                    CommandStreamEvent::Reply(reply) => {
                        let clean = scrub_credentials(&reply, &secret_refs);
                        if !clean.trim().is_empty() {
                            explicit_reply = Some(clean.clone());
                            on_event(CommandStreamEvent::Reply(clean));
                        }
                    }
                    CommandStreamEvent::Error(err) => {
                        let clean = scrub_credentials(&err, &secret_refs);
                        stream_error = Some(clean.clone());
                        on_event(CommandStreamEvent::Error(clean));
                    }
                    CommandStreamEvent::Done => {
                        on_event(CommandStreamEvent::Done);
                    }
                }
            }
        };

        loop {
            let now_inst = tokio::time::Instant::now();
            if now_inst >= total_deadline || total_bytes >= STREAM_MAX_BODY_BYTES {
                break;
            }
            let wait_dur = STREAM_CHUNK_IDLE_TIMEOUT.min(total_deadline - now_inst);
            let next_chunk = if let Some(ref mut rx) = cancel_rx {
                tokio::select! {
                    c = tokio::time::timeout(wait_dur, resp.chunk()) => c,
                    _ = wait_cancelled(rx) => {
                        return CommandStreamSummary {
                            ok: false,
                            status_code: Some(status),
                            latency_ms: started.elapsed().as_millis() as u64,
                            message: "Command cancelled.".to_string(),
                            reply_text: None,
                            steps,
                            is_async_ack: false,
                        };
                    }
                }
            } else {
                tokio::time::timeout(wait_dur, resp.chunk()).await
            };

            match next_chunk {
                Ok(Ok(Some(chunk))) => {
                    let allowed = (STREAM_MAX_BODY_BYTES - total_bytes).min(chunk.len());
                    total_bytes += allowed;
                    let evs = parser.feed_bytes(&chunk[..allowed]);
                    handle_events(evs);
                    if allowed < chunk.len() {
                        break;
                    }
                }
                Ok(Ok(None)) => break,
                Ok(Err(err)) => {
                    transport_err = Some(format!("Webhook stream ended early ({err})."));
                    break;
                }
                Err(_) => {
                    transport_err = Some("Webhook stream timed out.".to_string());
                    break;
                }
            }
        }

        let trailing = parser.finish();
        handle_events(trailing);
        drop(handle_events);
        if stream_error.is_none() && explicit_reply.is_none() && delta_acc.trim().is_empty() {
            stream_error = transport_err;
        }

        let latency_ms = started.elapsed().as_millis() as u64;
        if let Some(err) = stream_error {
            return CommandStreamSummary {
                ok: false,
                status_code: Some(status),
                latency_ms,
                message: err,
                reply_text: None,
                steps,
                is_async_ack: false,
            };
        }

        let final_reply = explicit_reply.or_else(|| {
            let trimmed = delta_acc.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            }
        });
        let is_async = final_reply.is_none() && steps.is_empty();
        CommandStreamSummary {
            ok: true,
            status_code: Some(status),
            latency_ms,
            message: format!("HTTP {status} · {host}"),
            reply_text: final_reply,
            steps,
            is_async_ack: is_async,
        }
    }
}

async fn wait_cancelled(rx: &mut tokio::sync::watch::Receiver<bool>) {
    if *rx.borrow() {
        return;
    }
    while rx.changed().await.is_ok() {
        if *rx.borrow() {
            return;
        }
    }
    std::future::pending::<()>().await
}

fn is_valid_header_token(raw: &str) -> bool {
    let trimmed = raw.trim_matches([' ', '\t']);
    if trimmed.is_empty() || trimmed.len() > 128 {
        return false;
    }
    trimmed.bytes().all(|b| {
        b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'!' | b'#'
                    | b'$'
                    | b'%'
                    | b'&'
                    | b'\''
                    | b'*'
                    | b'+'
                    | b'-'
                    | b'.'
                    | b'^'
                    | b'_'
                    | b'`'
                    | b'|'
                    | b'~'
            )
    })
}

fn contains_disallowed_header_bytes(raw: &str) -> bool {
    raw.bytes().any(|b| b == 0x7F || (b < 0x20 && b != b'\t'))
}

fn is_reserved_header(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "host"
            | "content-length"
            | "content-type"
            | "transfer-encoding"
            | "connection"
            | "user-agent"
            | "x-resonant-delivery"
            | "x-resonant-event"
            | "x-resonant-timestamp"
    )
}

async fn read_bounded_response_preview(resp: &mut reqwest::Response) -> Option<String> {
    const MAX_PREVIEW_BYTES: usize = 16_384;
    let mut buf = Vec::new();
    while let Ok(Some(chunk)) = resp.chunk().await {
        if buf.len().saturating_add(chunk.len()) > MAX_PREVIEW_BYTES {
            return None;
        }
        buf.extend_from_slice(&chunk);
    }
    extract_response_preview(&buf)
}

fn failure_message(status: u16) -> String {
    match status {
        300..=399 => {
            format!("Webhook redirected (HTTP {status}); redirects are blocked for security.")
        }
        401 | 403 => {
            format!("Authentication rejected (HTTP {status}). Check your webhook key.")
        }
        404 => "Webhook endpoint not found (HTTP 404).".to_string(),
        429 => "Rate limited by webhook (HTTP 429).".to_string(),
        _ => format!("Webhook returned HTTP {status}."),
    }
}

fn extract_response_preview(bytes: &[u8]) -> Option<String> {
    if bytes.is_empty() || bytes.len() > 16_384 {
        return None;
    }
    if let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(bytes) {
        for key in ["message", "status", "detail", "error", "text"] {
            if let Some(s) = map.get(key).and_then(Value::as_str) {
                let clean = clean_preview(s);
                if !clean.is_empty() {
                    return Some(clean);
                }
            }
        }
    }
    let text = std::str::from_utf8(bytes).ok()?;
    let clean = clean_preview(text);
    if clean.is_empty() {
        None
    } else {
        Some(clean)
    }
}

fn clean_preview(raw: &str) -> String {
    let collapsed = raw.replace(['\r', '\n', '\t'], " ");
    let trimmed = collapsed.trim();
    if trimmed.chars().count() <= 160 {
        return trimmed.to_string();
    }
    let prefix: String = trimmed.chars().take(157).collect();
    format!("{prefix}...")
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::extract::State;
    use axum::http::{HeaderMap, StatusCode};
    use axum::response::IntoResponse;
    use axum::routing::post;
    use axum::Router;
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct CapturedRequest {
        headers: Vec<(String, String)>,
        body: String,
    }

    async fn spawn_test_server(
        status: StatusCode,
        response_body: &'static str,
        redirect_to: Option<String>,
    ) -> (String, Arc<Mutex<Vec<CapturedRequest>>>) {
        let captured = Arc::new(Mutex::new(Vec::<CapturedRequest>::new()));
        let state = (captured.clone(), status, response_body, redirect_to);
        let app = Router::new()
            .route(
                "/hook",
                post(
                    |State((cap, st, body_out, redir)): State<(
                        Arc<Mutex<Vec<CapturedRequest>>>,
                        StatusCode,
                        &'static str,
                        Option<String>,
                    )>,
                     headers: HeaderMap,
                     body: String| async move {
                        let pairs = headers
                            .iter()
                            .filter_map(|(k, v)| {
                                Some((k.as_str().to_string(), v.to_str().ok()?.to_string()))
                            })
                            .collect();
                        cap.lock().unwrap().push(CapturedRequest {
                            headers: pairs,
                            body,
                        });
                        if let Some(loc) = redir {
                            (
                                StatusCode::FOUND,
                                [(axum::http::header::LOCATION, loc)],
                                "redirecting",
                            )
                                .into_response()
                        } else {
                            (st, body_out).into_response()
                        }
                    },
                ),
            )
            .with_state(state);

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        (format!("http://{addr}/hook"), captured)
    }

    #[test]
    fn validates_urls_and_ids() {
        assert!(is_valid_webhook_id(&make_webhook_id()));
        assert!(!is_valid_webhook_id("claude-code"));
        assert!(!is_valid_webhook_id("webhook-"));
        assert!(!is_valid_webhook_id("webhook:bad"));
        assert!(!is_valid_webhook_id("../bad"));

        assert!(validate_webhook_url("https://api2.cursor.sh/automations/webhook/123").is_ok());
        assert!(validate_webhook_url("http://127.0.0.1:18789/hooks/agent").is_ok());
        assert!(validate_webhook_url("http://localhost:3000/hook").is_ok());
        assert!(validate_webhook_url("http://[::1]:4000/hook").is_ok());
        assert!(validate_webhook_url("http://127.0.0.2:4000/hook").is_err());
        assert!(validate_webhook_url("http://example.com/hook").is_err());
        assert!(validate_webhook_url("ftp://example.com/hook").is_err());

        assert_eq!(
            webhook_endpoint_origin("https://API2.Cursor.sh/automations/webhook/1").as_deref(),
            Some("https://api2.cursor.sh:443")
        );
        assert_eq!(
            webhook_endpoint_origin("http://[::1]:4000/hook").as_deref(),
            Some("http://[::1]:4000")
        );
    }

    #[test]
    fn matches_windows_folders_case_insensitively_with_mixed_separators() {
        let bindings = vec![
            AICommandFolderBinding {
                id: "1".into(),
                folder_path: "D:\\Code".into(),
                bot_id: "cursor".into(),
            },
            AICommandFolderBinding {
                id: "2".into(),
                folder_path: "d:/code/Resonant/".into(),
                bot_id: "webhook-res".into(),
            },
        ];
        let hooks = vec![CommandWebhookDestination {
            id: "webhook-res".into(),
            name: "Resonant Bot".into(),
            url: "https://example.com/hook".into(),
            ..Default::default()
        }];

        assert!(folder_matches_binding("D:\\Code\\Resonant\\Windows", "d:/code/resonant"));
        assert!(!folder_matches_binding("D:\\Code\\Resonant2", "d:/code/resonant"));
        assert!(folder_matches_binding("C:\\Repo\\File", "c:\\"));

        let route = resolve_command_route(
            "run cargo test",
            None,
            Some("d:/CODE/resonant\\Windows\\src"),
            "",
            &bindings,
            "claude-code",
            &hooks,
        );
        assert_eq!(route.bot_id, "webhook-res");
    }

    #[test]
    fn matches_spoken_prefix_and_strips_cleanly() {
        let fig = CommandWebhookDestination {
            id: "webhook-fig".into(),
            name: "Fig".into(),
            trigger_prefix: Some("fig".into()),
            enabled: true,
            ..Default::default()
        };
        let figma = CommandWebhookDestination {
            id: "webhook-figma".into(),
            name: "Fig Studio".into(),
            trigger_prefix: Some("fig studio".into()),
            enabled: true,
            ..Default::default()
        };
        let disabled = CommandWebhookDestination {
            id: "webhook-off".into(),
            name: "Off".into(),
            trigger_prefix: Some("off".into()),
            enabled: false,
            ..Default::default()
        };
        let list = vec![fig, figma, disabled];

        let hit1 = match_spoken_prefix("Fig, check my calendar", &list).unwrap();
        assert_eq!(hit1.0.id, "webhook-fig");
        assert_eq!(hit1.1, "check my calendar");

        let hit2 = match_spoken_prefix("Fig. Check my email", &list).unwrap();
        assert_eq!(hit2.0.id, "webhook-fig");
        assert_eq!(hit2.1, "Check my email");

        let hit3 = match_spoken_prefix("Fig studio: open layout", &list).unwrap();
        assert_eq!(hit3.0.id, "webhook-figma");
        assert_eq!(hit3.1, "open layout");

        assert!(match_spoken_prefix("Figma design system", &list).is_none());
        assert!(match_spoken_prefix("fig.js needs fixing", &list).is_none());
        assert!(match_spoken_prefix("Off, run something", &list).is_none());
        assert!(match_spoken_prefix("Fig,", &list).is_none());
    }

    #[tokio::test]
    async fn sends_grokbot_bearer_and_omits_authenticated_response_preview() {
        let (url, captured) = spawn_test_server(
            StatusCode::OK,
            r#"{"message":"echo secret-token-123"}"#,
            None,
        )
        .await;
        let dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "Fig".into(),
            preset: CommandWebhookPreset::Grokbot,
            url,
            auth_mode: CommandWebhookAuthMode::Bearer,
            payload_format: CommandWebhookPayloadFormat::Text,
            include_context: false,
            ..Default::default()
        };
        let sender = CommandWebhookSender::default();
        let res = sender
            .send(
                &dest,
                "summarize inbox",
                Some("secret-token-123"),
                &HashMap::new(),
                false,
                None,
            )
            .await;

        assert!(res.ok);
        assert_eq!(res.status_code, Some(200));
        // Authenticated responses never expose body previews to avoid reflected-credential leaks.
        assert_eq!(res.response_preview, None);

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 1);
        let auth = reqs[0]
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("authorization"))
            .map(|(_, v)| v.as_str());
        assert_eq!(auth, Some("Bearer secret-token-123"));
        let parsed: Value = serde_json::from_str(&reqs[0].body).unwrap();
        assert_eq!(parsed, serde_json::json!({ "text": "summarize inbox" }));
    }

    #[tokio::test]
    async fn rejects_invalid_headers_and_bounds_unauthenticated_previews() {
        let (url, captured) = spawn_test_server(StatusCode::OK, r#"{"status":"queued"}"#, None).await;
        let sender = CommandWebhookSender::default();

        // Invalid custom header fails closed without sending any request.
        let mut bad_extra = HashMap::new();
        bad_extra.insert("X-Bad\nHeader".into(), "drop".into());
        let bad_dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "Bad".into(),
            url: url.clone(),
            auth_mode: CommandWebhookAuthMode::Bearer,
            ..Default::default()
        };
        let bad_res = sender
            .send(&bad_dest, "hello", Some("tok"), &bad_extra, false, None)
            .await;
        assert!(!bad_res.ok);
        assert_eq!(captured.lock().unwrap().len(), 0);

        // Reserved header or invalid custom auth header name fails closed.
        let bad_auth_dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "BadAuth".into(),
            url: url.clone(),
            auth_mode: CommandWebhookAuthMode::Header,
            auth_header_name: Some("Bad:Name".into()),
            ..Default::default()
        };
        let bad_auth_res = sender
            .send(&bad_auth_dest, "hello", Some("tok"), &HashMap::new(), false, None)
            .await;
        assert!(!bad_auth_res.ok);
        assert_eq!(captured.lock().unwrap().len(), 0);

        // Unauthenticated small response returns a clean preview.
        let unauth_dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "URL Token".into(),
            url,
            auth_mode: CommandWebhookAuthMode::None,
            ..Default::default()
        };
        let unauth_res = sender
            .send(&unauth_dest, "hello", None, &HashMap::new(), false, None)
            .await;
        assert!(unauth_res.ok);
        assert_eq!(unauth_res.response_preview.as_deref(), Some("queued"));

        // Unauthenticated response larger than 16 KiB drops preview cleanly.
        let oversized: &'static str = Box::leak("x".repeat(20_000).into_boxed_str());
        let (big_url, _) = spawn_test_server(StatusCode::OK, oversized, None).await;
        let big_dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "Oversized".into(),
            url: big_url,
            auth_mode: CommandWebhookAuthMode::None,
            ..Default::default()
        };
        let big_res = sender
            .send(&big_dest, "hello", None, &HashMap::new(), false, None)
            .await;
        assert!(big_res.ok);
        assert_eq!(big_res.response_preview, None);
    }

    #[tokio::test]
    async fn sends_openclaw_message_and_hmac_headers_and_refuses_redirects() {
        let (url, captured) = spawn_test_server(StatusCode::OK, r#"{"status":"ok"}"#, None).await;
        let mut extra = HashMap::new();
        extra.insert("X-Agent-Thread".into(), "thread-42".into());

        let dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "OpenClaw".into(),
            preset: CommandWebhookPreset::Openclaw,
            url,
            auth_mode: CommandWebhookAuthMode::Hmac,
            auth_header_name: Some("X-Resonant-Signature".into()),
            signature_prefix: Some("sha256=".into()),
            payload_format: CommandWebhookPayloadFormat::Message,
            include_context: true,
            extra_header_names: vec!["X-Agent-Thread".into()],
            ..Default::default()
        };
        let ctx = CommandExecutionContext {
            folder_path: Some("D:/Code/resonant".into()),
            app_name: Some("Cursor".into()),
            ..Default::default()
        };
        let sender = CommandWebhookSender::default();
        let res = sender
            .send(&dest, "run tests", Some("hmac-secret"), &extra, false, Some(&ctx))
            .await;
        assert!(res.ok);
        assert_eq!(res.response_preview, None);

        let reqs = captured.lock().unwrap();
        let body_json: Value = serde_json::from_str(&reqs[0].body).unwrap();
        assert_eq!(body_json["message"], "run tests");
        assert_eq!(body_json["context"]["folder"], "D:/Code/resonant");
        let ts = reqs[0]
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("x-resonant-timestamp"))
            .map(|(_, v)| v.as_str())
            .unwrap();
        let sig = reqs[0]
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("x-resonant-signature"))
            .map(|(_, v)| v.as_str())
            .unwrap();
        let expected_sig = format!(
            "sha256={}",
            CommandWebhookSender::sign_hmac(ts, reqs[0].body.as_bytes(), "hmac-secret")
        );
        assert_eq!(sig, expected_sig);
        assert!(reqs[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("x-agent-thread") && v == "thread-42"));

        // Redirects must NOT be followed
        let (redir_url, _) = spawn_test_server(
            StatusCode::FOUND,
            "",
            Some("https://evil.example.com/steal".into()),
        )
        .await;
        let redir_dest = CommandWebhookDestination {
            url: redir_url,
            auth_mode: CommandWebhookAuthMode::Bearer,
            ..Default::default()
        };
        let redir_res = sender
            .send(&redir_dest, "hi", Some("tok"), &HashMap::new(), false, None)
            .await;
        assert!(!redir_res.ok);
        assert_eq!(redir_res.status_code, Some(302));
        assert!(redir_res.message.contains("redirect"));

        // HIPAA mode blocks remote URLs, allows localhost
        let remote_dest = CommandWebhookDestination {
            url: "https://api2.cursor.sh/automations/webhook/abc".into(),
            auth_mode: CommandWebhookAuthMode::Bearer,
            ..Default::default()
        };
        let hipaa_res = sender
            .send(&remote_dest, "hi", Some("tok"), &HashMap::new(), true, None)
            .await;
        assert!(!hipaa_res.ok);
        assert!(hipaa_res.message.contains("HIPAA"));
    }

    #[tokio::test]
    async fn streams_sse_steps_scrubs_credentials_and_supports_cancellation() {
        let app = Router::new()
            .route(
                "/sse",
                post(|headers: HeaderMap| async move {
                    assert_eq!(
                        headers.get("x-resonant-callback-url").and_then(|v| v.to_str().ok()),
                        Some("http://127.0.0.1:9999/runs/del-1/events")
                    );
                    let body = concat!(
                        "event: step\ndata: {\"note\":\"Checking calendar with tok-secret-9999...\"}\n\n",
                        "data: {\"type\":\"delta\",\"delta\":\"Meeting at 3pm\"}\n\n",
                        "data: {\"type\":\"done\",\"reply\":\"Meeting at 3pm (tok-secret-9999)\"}\n\n"
                    );
                    (
                        StatusCode::OK,
                        [(axum::http::header::CONTENT_TYPE, "text/event-stream")],
                        body,
                    )
                }),
            )
            .route(
                "/slow",
                post(|| async move {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    (StatusCode::OK, r#"{"reply":"late"}"#)
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let sender = CommandWebhookSender::default();
        let dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "GrokBot".into(),
            preset: CommandWebhookPreset::Grokbot,
            url: format!("http://{addr}/sse"),
            auth_mode: CommandWebhookAuthMode::Bearer,
            ..Default::default()
        };
        let mut seen = Vec::new();
        let summary = sender
            .send_streaming(
                &dest,
                "check calendar",
                Some("tok-secret-9999"),
                &HashMap::new(),
                false,
                None,
                "del-1",
                Some(("http://127.0.0.1:9999/runs/del-1/events", "run-tok")),
                None,
                |ev| seen.push(ev),
            )
            .await;

        assert!(summary.ok);
        assert_eq!(summary.steps, vec!["Checking calendar with [redacted]..."]);
        assert_eq!(summary.reply_text.as_deref(), Some("Meeting at 3pm ([redacted])"));
        assert!(!summary.is_async_ack);

        // Cancellation test
        let (tx, rx) = tokio::sync::watch::channel(false);
        let slow_dest = CommandWebhookDestination {
            id: make_webhook_id(),
            name: "Slow".into(),
            url: format!("http://{addr}/slow"),
            auth_mode: CommandWebhookAuthMode::None,
            ..Default::default()
        };
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(80)).await;
            let _ = tx.send(true);
        });
        let cancel_res = sender
            .send_streaming(
                &slow_dest,
                "slow",
                None,
                &HashMap::new(),
                false,
                None,
                "del-2",
                None,
                Some(rx),
                |_| {},
            )
            .await;
        assert!(!cancel_res.ok);
        assert!(cancel_res.message.contains("cancelled"));
    }
}
