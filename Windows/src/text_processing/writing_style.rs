//! Explicit per-surface and per-app writing style rules for dictation
//! post-processing and AI cleanup (`WritingStyleRule`).

use regex::Regex;
use serde::{Deserialize, Serialize};
use std::sync::OnceLock;
use uuid::Uuid;

use crate::text_processing::formatter::{
    ListMarkersPolicy, OpeningCasePolicy, StylePolicy, TrailingPeriodPolicy,
};
use crate::win32::context::ActiveWindowContext;

pub const MAX_WRITING_STYLE_RULES: usize = 32;
pub const MAX_WRITING_STYLE_INSTRUCTION_CHARS: usize = 240;
pub const MAX_WRITING_STYLE_APP_MATCH_CHARS: usize = 120;
pub const MAX_WRITING_STYLE_LABEL_CHARS: usize = 80;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WritingStyleScope {
    Chat,
    Email,
    Other,
    App,
}

impl WritingStyleScope {
    pub fn default_label(self) -> &'static str {
        match self {
            Self::Chat => "Messages",
            Self::Email => "Email",
            Self::Other => "Everything else",
            Self::App => "App",
        }
    }

    pub fn is_built_in_surface(self) -> bool {
        matches!(self, Self::Chat | Self::Email | Self::Other)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WritingOpeningCase {
    #[default]
    Default,
    Lowercase,
    SentenceCase,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WritingTrailingPeriod {
    #[default]
    Default,
    Omit,
    Always,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WritingAutoBullets {
    #[default]
    Default,
    Off,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WritingStyleRule {
    #[serde(default)]
    pub id: String,
    pub scope: WritingStyleScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_match: Option<String>,
    #[serde(default)]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub polish_level: Option<String>,
    #[serde(default)]
    pub opening_case: WritingOpeningCase,
    #[serde(default)]
    pub trailing_period: WritingTrailingPeriod,
    #[serde(default)]
    pub auto_bullets: WritingAutoBullets,
    #[serde(default)]
    pub instruction: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_true() -> bool {
    true
}

impl WritingStyleRule {
    pub fn to_style_policy(&self) -> StylePolicy {
        StylePolicy {
            opening_case: match self.opening_case {
                WritingOpeningCase::Default => OpeningCasePolicy::Inherit,
                WritingOpeningCase::Lowercase => OpeningCasePolicy::Lowercase,
                WritingOpeningCase::SentenceCase => OpeningCasePolicy::SentenceCase,
            },
            list_markers: match self.auto_bullets {
                WritingAutoBullets::Default => ListMarkersPolicy::Inherit,
                WritingAutoBullets::Off => ListMarkersPolicy::Omit,
            },
            trailing_period: match self.trailing_period {
                WritingTrailingPeriod::Default => TrailingPeriodPolicy::Inherit,
                WritingTrailingPeriod::Omit => TrailingPeriodPolicy::Omit,
                WritingTrailingPeriod::Always => TrailingPeriodPolicy::Require,
            },
        }
    }

    pub fn resolved_polish_level(&self) -> Option<&str> {
        if self.scope != WritingStyleScope::App {
            return None;
        }
        match self.polish_level.as_deref() {
            Some(lvl @ ("verbatim" | "clean" | "polished")) => Some(lvl),
            _ => None,
        }
    }

    pub fn ai_style_instruction(&self, auto_punctuation_enabled: bool) -> Option<String> {
        let mut hints: Vec<&str> = Vec::new();
        match self.opening_case {
            WritingOpeningCase::Lowercase => hints.push("start with a lowercase letter"),
            WritingOpeningCase::SentenceCase => hints.push("use sentence-case capitalization"),
            WritingOpeningCase::Default => {}
        }
        if auto_punctuation_enabled {
            match self.trailing_period {
                WritingTrailingPeriod::Omit => hints.push("omit the trailing period"),
                WritingTrailingPeriod::Always => hints.push("end sentences with a period"),
                WritingTrailingPeriod::Default => {}
            }
        }
        if self.auto_bullets == WritingAutoBullets::Off {
            hints.push("do not format as bullet points");
        }

        let clean_note = sanitize_single_line(&self.instruction, MAX_WRITING_STYLE_INSTRUCTION_CHARS);
        if hints.is_empty() && clean_note.is_empty() {
            return None;
        }

        let mut parts: Vec<String> = Vec::new();
        if !hints.is_empty() {
            parts.push(hints.join("; "));
        }
        if !clean_note.is_empty() {
            parts.push(clean_note);
        }
        Some(parts.join(". "))
    }
}

/// Parses an untrusted JSON array of `WritingStyleRule` objects tolerantly,
/// preserving valid sibling rules when one entry has an unknown enum or malformed field.
pub fn parse_writing_style_rules_lenient(items: &[serde_json::Value]) -> Vec<WritingStyleRule> {
    let mut parsed = Vec::with_capacity(items.len().min(MAX_WRITING_STYLE_RULES));
    for item in items {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let scope = match obj.get("scope").and_then(|v| v.as_str()).map(str::trim) {
            Some("chat") => WritingStyleScope::Chat,
            Some("email") => WritingStyleScope::Email,
            Some("other") => WritingStyleScope::Other,
            Some("app") => WritingStyleScope::App,
            _ => continue,
        };
        let opening_case = match obj
            .get("openingCase")
            .and_then(|v| v.as_str())
            .map(str::trim)
        {
            Some("lowercase") => WritingOpeningCase::Lowercase,
            Some("sentence_case") => WritingOpeningCase::SentenceCase,
            _ => WritingOpeningCase::Default,
        };
        let trailing_period = match obj
            .get("trailingPeriod")
            .and_then(|v| v.as_str())
            .map(str::trim)
        {
            Some("omit") => WritingTrailingPeriod::Omit,
            Some("always") => WritingTrailingPeriod::Always,
            _ => WritingTrailingPeriod::Default,
        };
        let auto_bullets = match obj
            .get("autoBullets")
            .and_then(|v| v.as_str())
            .map(str::trim)
        {
            Some("off") => WritingAutoBullets::Off,
            _ => WritingAutoBullets::Default,
        };
        let enabled = match obj.get("enabled") {
            None | Some(serde_json::Value::Null) => true,
            Some(serde_json::Value::Bool(b)) => *b,
            Some(_) => continue,
        };
        parsed.push(WritingStyleRule {
            id: obj
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            scope,
            app_match: obj
                .get("appMatch")
                .and_then(|v| v.as_str())
                .map(str::to_string),
            label: obj
                .get("label")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            polish_level: obj
                .get("polishLevel")
                .and_then(|v| v.as_str())
                .map(str::to_string),
            opening_case,
            trailing_period,
            auto_bullets,
            instruction: obj
                .get("instruction")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            enabled,
        });
    }
    normalize_writing_style_rules(parsed)
}

/// Serde deserializer that tolerates malformed or future-schema rule entries so a
/// single bad rule can never fail loading the entire `PersistedSettings` file.
pub fn deserialize_writing_style_rules_lenient<'de, D>(
    deserializer: D,
) -> Result<Vec<WritingStyleRule>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let raw = Option::<serde_json::Value>::deserialize(deserializer)?;
    match raw {
        Some(serde_json::Value::Array(items)) => Ok(parse_writing_style_rules_lenient(&items)),
        _ => Ok(Vec::new()),
    }
}

fn sanitize_single_line(raw: &str, max_chars: usize) -> String {
    let mut cleaned = String::with_capacity(raw.len().min(max_chars));
    let mut pending_space = false;
    for ch in raw.chars() {
        if ch.is_control() || ch.is_whitespace() {
            if !cleaned.is_empty() {
                pending_space = true;
            }
            continue;
        }
        if pending_space {
            if cleaned.chars().count() + 1 >= max_chars {
                break;
            }
            cleaned.push(' ');
            pending_space = false;
        }
        if cleaned.chars().count() >= max_chars {
            break;
        }
        cleaned.push(ch);
    }
    cleaned.trim().to_string()
}

/// Normalizes, sanitizes, deduplicates, and caps a list of writing style rules.
pub fn normalize_writing_style_rules(rules: Vec<WritingStyleRule>) -> Vec<WritingStyleRule> {
    let mut out = Vec::with_capacity(rules.len().min(MAX_WRITING_STYLE_RULES));
    let mut seen_ids = std::collections::HashSet::new();
    let mut seen_surfaces = std::collections::HashSet::new();

    for mut rule in rules {
        if out.len() >= MAX_WRITING_STYLE_RULES {
            break;
        }

        if rule.scope.is_built_in_surface() {
            if !seen_surfaces.insert(rule.scope) {
                continue;
            }
            rule.app_match = None;
            rule.polish_level = None;
        } else {
            let trimmed_match = rule
                .app_match
                .as_deref()
                .map(|m| sanitize_single_line(m, MAX_WRITING_STYLE_APP_MATCH_CHARS))
                .unwrap_or_default();
            if trimmed_match.is_empty() {
                continue;
            }
            rule.app_match = Some(trimmed_match);
            rule.polish_level = rule
                .polish_level
                .as_deref()
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| matches!(s.as_str(), "verbatim" | "clean" | "polished"));
        }

        let clean_id = sanitize_single_line(&rule.id, 80);
        rule.id = if clean_id.is_empty() {
            match rule.scope {
                WritingStyleScope::Chat => "surface-chat".to_string(),
                WritingStyleScope::Email => "surface-email".to_string(),
                WritingStyleScope::Other => "surface-other".to_string(),
                WritingStyleScope::App => Uuid::new_v4().to_string(),
            }
        } else {
            clean_id
        };
        if !seen_ids.insert(rule.id.clone()) {
            continue;
        }

        let clean_label = sanitize_single_line(&rule.label, MAX_WRITING_STYLE_LABEL_CHARS);
        rule.label = if clean_label.is_empty() {
            match rule.scope {
                WritingStyleScope::App => rule.app_match.clone().unwrap_or_default(),
                other => other.default_label().to_string(),
            }
        } else {
            clean_label
        };

        rule.instruction =
            sanitize_single_line(&rule.instruction, MAX_WRITING_STYLE_INSTRUCTION_CHARS);

        out.push(rule);
    }

    out
}

fn normalize_dns_host(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    let host = trimmed.strip_suffix('.').unwrap_or(&trimmed);
    if host.is_empty()
        || host.starts_with('.')
        || host.ends_with('.')
        || host.contains("..")
        || (!host.contains('.') && host != "localhost")
    {
        return None;
    }
    Some(host.to_string())
}

fn extract_host_from_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    if let Ok(parsed) = url::Url::parse(trimmed) {
        if parsed.scheme().eq_ignore_ascii_case("http")
            || parsed.scheme().eq_ignore_ascii_case("https")
        {
            return parsed.host_str().and_then(normalize_dns_host);
        }
        return None;
    }
    if trimmed.contains("://") {
        return None;
    }
    let host_port = trimmed.split(['/', '?', '#']).next()?;
    let host = host_port.split(':').next()?;
    normalize_dns_host(host)
}

fn bundle_exe_stem(bundle_id: &str) -> String {
    let lower = bundle_id.trim().to_ascii_lowercase();
    let without_win = lower.strip_prefix("win.").unwrap_or(&lower);
    without_win.strip_suffix(".exe").unwrap_or(without_win).to_string()
}

fn host_matches_domain(host: &str, domain: &str) -> bool {
    host == domain || host.ends_with(&format!(".{domain}"))
}

pub fn has_valid_target_context(ctx: &ActiveWindowContext) -> bool {
    if ctx.is_excluded || ctx.hwnd == 0 || ctx.pid == 0 {
        return false;
    }
    let app = ctx.app_name.trim().to_ascii_lowercase();
    let bundle = ctx.bundle_id.trim().to_ascii_lowercase();
    if app.is_empty() && bundle.is_empty() {
        return false;
    }
    let unknown_app = app.is_empty() || app == "unknown";
    let unknown_bundle = bundle.is_empty() || bundle == "win.unknown.exe";
    !(unknown_app && unknown_bundle)
}

pub(crate) fn verified_url_host(ctx: &ActiveWindowContext) -> Option<String> {
    if !ctx.url_hint_verified {
        return None;
    }
    ctx.url_hint.as_deref().and_then(extract_host_from_url)
}

fn path_has_prefix(path_lower: &str, prefix: &str) -> bool {
    path_lower == prefix
        || path_lower
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with('/'))
}

fn is_valid_host_label(label: &str) -> bool {
    !label.is_empty()
        && label
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

fn is_regional_webmail_host(host: &str) -> bool {
    let labels: Vec<&str> = host.split('.').collect();
    let n = labels.len();
    let suffix_len = if n >= 4
        && (2..=3).contains(&labels[n - 2].len())
        && labels[n - 2].chars().all(|c| c.is_ascii_lowercase())
        && labels[n - 1].len() == 2
        && labels[n - 1].chars().all(|c| c.is_ascii_lowercase())
        && matches!(labels[n - 3], "zoho" | "gmx")
    {
        2
    } else if n >= 3
        && (2..=3).contains(&labels[n - 1].len())
        && labels[n - 1].chars().all(|c| c.is_ascii_lowercase())
        && matches!(labels[n - 2], "zoho" | "gmx")
    {
        1
    } else {
        return false;
    };
    let prefix = &labels[..n - suffix_len];
    if prefix == ["mail", "zoho"] {
        return true;
    }
    if prefix.last() != Some(&"gmx") || prefix.len() < 2 {
        return false;
    }
    if prefix.len() == 2 {
        let head = prefix[0];
        return matches!(head, "navigator" | "3c" | "mail" | "webmail")
            || head
                .strip_prefix("3c-")
                .is_some_and(|rest| !rest.is_empty() && rest.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit()));
    }
    prefix[prefix.len() - 2] == "navigator"
        && prefix[..prefix.len() - 2]
            .iter()
            .all(|label| is_valid_host_label(label))
}

const EMAIL_DOMAINS: &[&str] = &[
    "mail.google.com",
    "outlook.office.com",
    "outlook.office365.com",
    "outlook.office365.us",
    "outlook.office365.de",
    "partner.outlook.cn",
    "outlook.live.com",
    "outlook.cloud.microsoft",
    "mail.yahoo.com",
    "mail.proton.me",
    "mail.protonmail.com",
    "app.tuta.com",
    "mail.tuta.com",
    "app.tutanota.com",
    "mail.tutanota.com",
    "mail.aol.com",
    "mail.superhuman.com",
    "app.fastmail.com",
    "app.hey.com",
    "office.mailbox.org",
    "mail.mailbox.org",
    "app.mailfence.com",
    "mail.mailfence.com",
    "mail.missiveapp.com",
    "app.missiveapp.com",
    "app.shortwave.com",
];

fn is_custom_webmail_host(host: &str) -> bool {
    host.starts_with("mail.")
        || host.starts_with("webmail.")
        || host.starts_with("owa.")
        || host.starts_with("exchange.")
        || host.starts_with("outlook.")
}

fn webmail_app_path_marker(path_lower: &str) -> Option<&'static str> {
    if path_has_prefix(path_lower, "/owa") {
        Some("/owa")
    } else if path_has_prefix(path_lower, "/roundcube") {
        Some("/roundcube")
    } else if path_has_prefix(path_lower, "/webmail") {
        Some("/webmail")
    } else {
        None
    }
}

fn is_webmail_app_path(path_lower: &str) -> bool {
    webmail_app_path_marker(path_lower).is_some()
}

fn parse_web_url_host_and_path(raw_url: &str) -> Option<(String, String)> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let candidate = if lower.starts_with("http://") || lower.starts_with("https://") {
        trimmed.to_string()
    } else {
        if lower.contains("://") || trimmed.chars().any(char::is_whitespace) {
            return None;
        }
        let authority = trimmed.split(['/', '?', '#']).next().unwrap_or("");
        if let Some((_, after_colon)) = authority.split_once(':') {
            if after_colon.is_empty() || !after_colon.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
        }
        format!("https://{trimmed}")
    };
    let parsed = url::Url::parse(&candidate).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    let host = parsed.host_str().and_then(normalize_dns_host)?;
    Some((host, parsed.path().to_ascii_lowercase()))
}

fn is_verified_webmail_host_and_path(
    host: &str,
    path_lower: &str,
    email_domains: &[&str],
) -> bool {
    if email_domains.iter().any(|d| host_matches_domain(host, d))
        || is_regional_webmail_host(host)
    {
        return true;
    }
    let path_match = match host {
        "icloud.com" | "www.icloud.com" | "fastmail.com" | "www.fastmail.com" => {
            path_has_prefix(path_lower, "/mail")
        }
        "mailfence.com" | "www.mailfence.com" => {
            path_has_prefix(path_lower, "/flat") || path_has_prefix(path_lower, "/sw")
        }
        _ => false,
    };
    if path_match {
        return true;
    }
    is_custom_webmail_host(host) && is_webmail_app_path(path_lower)
}

fn is_verified_webmail_url(raw_url: &str, email_domains: &[&str]) -> bool {
    let Some((host, path_lower)) = parse_web_url_host_and_path(raw_url) else {
        return false;
    };
    is_verified_webmail_host_and_path(&host, &path_lower, email_domains)
}

fn email_app_context_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)\b(?:mail|gmail|outlook|olk|superhuman|spark|airmail|fastmail|hey|proton\s*mail|protonmail|tuta(?:nota)?|yahoo\s+mail|icloud\s+mail|zoho\s+mail|aol\s+mail|gmx|thunderbird|canary\s+mail|mailmate|postbox|em\s*client|emclient|missive|mimestream|polymail|shortwave|mailspring|mailbird|smartemail)\b",
        )
        .expect("valid email app context regex")
    })
}

fn webmail_account_title_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)\s-\s[^\s@]+@[^\s@]+\.[a-z]{2,}\s-\s[^-\n]*\bmail(?:\s*(?:[-–—|·]|::|$))",
        )
        .expect("valid webmail account title regex")
    })
}

fn matches_webmail_window_title(window_title: &str) -> bool {
    let title = window_title.trim();
    if title.is_empty() {
        return false;
    }
    if webmail_account_title_re().is_match(title) {
        return true;
    }

    let segments = crate::win32::context::browser_page_title_segments(title, true);
    let Some(last_segment) = segments.last() else {
        return false;
    };
    if last_segment == "HEY" {
        return true;
    }
    let last_lower = last_segment.to_ascii_lowercase();
    const EXACT_WEBMAIL_TITLE_SEGMENTS: &[&str] = &[
        "gmail",
        "outlook",
        "outlook mail",
        "outlook on the web",
        "outlook web app",
        "superhuman",
        "fastmail",
        "proton mail",
        "protonmail",
        "tuta mail",
        "tutanota",
        "yahoo mail",
        "icloud mail",
        "zoho mail",
        "aol mail",
        "gmx",
        "gmx mail",
        "gmx posteingang",
        "missive",
        "shortwave",
        "roundcube",
        "roundcube webmail",
        "hey mail",
    ];
    if EXACT_WEBMAIL_TITLE_SEGMENTS.contains(&last_lower.as_str()) {
        return true;
    }
    if segments.first().is_some_and(|first| {
        matches!(
            first.to_ascii_lowercase().as_str(),
            "roundcube" | "roundcube webmail"
        )
    }) {
        return true;
    }
    segments.len() >= 2
        && segments[segments.len() - 2].eq_ignore_ascii_case("mail")
        && last_lower == "icloud"
}

pub(crate) fn verified_webmail_app_path_marker(ctx: &ActiveWindowContext) -> Option<&'static str> {
    if !ctx.url_hint_verified {
        return None;
    }
    let raw_url = ctx.url_hint.as_deref()?;
    let (_, path_lower) = parse_web_url_host_and_path(raw_url)?;
    webmail_app_path_marker(&path_lower)
}

/// Returns `true` when the active window is an email client or recognized webmail tab
/// (including corporate OWA/Roundcube/Webmail instances on non-mail hostnames) whose
/// corrections should never be stored or reused as writing-style edit exemplars.
///
/// Kept separate from [`classify_surface_scope`] so explicit host-based writing style
/// rules continue to apply on non-standard webmail hosts unless an Email surface rule
/// matches via `classify_surface_scope`.
pub(crate) fn is_recognized_email_context_for_exemplars(ctx: &ActiveWindowContext) -> bool {
    if classify_surface_scope(Some(ctx)) == WritingStyleScope::Email {
        return true;
    }
    let email_app_re = email_app_context_re();
    if email_app_re.is_match(ctx.app_name.trim()) || email_app_re.is_match(ctx.bundle_id.trim()) {
        return true;
    }
    if ctx.url_hint_verified {
        if let Some(raw_url) = ctx.url_hint.as_deref() {
            if let Some((host, path_lower)) = parse_web_url_host_and_path(raw_url) {
                if is_verified_webmail_host_and_path(&host, &path_lower, EMAIL_DOMAINS) {
                    return true;
                }
                return (is_custom_webmail_host(&host) || is_webmail_app_path(&path_lower))
                    && matches_webmail_window_title(&ctx.window_title);
            }
            let trimmed = raw_url.trim();
            if !trimmed.is_empty() && trimmed.contains(':') {
                return false;
            }
        }
    }
    if crate::win32::context::is_browser_process(&ctx.bundle_id, &ctx.app_name) {
        return matches_webmail_window_title(&ctx.window_title);
    }
    false
}

/// Returns `true` when `ctx` represents a valid, non-email surface with verified host
/// isolation (for browsers) where edit exemplars may be persisted and consumed.
pub(crate) fn is_context_eligible_for_edit_exemplars(ctx: &ActiveWindowContext) -> bool {
    if !has_valid_target_context(ctx) {
        return false;
    }
    if is_recognized_email_context_for_exemplars(ctx) {
        return false;
    }
    if crate::win32::context::is_browser_process(&ctx.bundle_id, &ctx.app_name) {
        return verified_url_host(ctx).is_some();
    }
    true
}

/// Classifies the active Windows application/site context into a built-in surface scope.
pub fn classify_surface_scope(ctx: Option<&ActiveWindowContext>) -> WritingStyleScope {
    let Some(ctx) = ctx.filter(|c| has_valid_target_context(c)) else {
        return WritingStyleScope::Other;
    };

    let app_lower = ctx.app_name.trim().to_ascii_lowercase();
    let bundle_lower = ctx.bundle_id.trim().to_ascii_lowercase();
    let stem = bundle_exe_stem(&bundle_lower);
    let host = verified_url_host(ctx);

    const EXACT_CHAT_APPS: &[&str] = &["messages", "teams", "threads", "x"];
    const CHAT_TOKENS: &[&str] = &[
        "slack",
        "discord",
        "ms-teams",
        "microsoft teams",
        "whatsapp",
        "telegram",
        "signal",
        "messenger",
        "imessage",
        "apple messages",
        "google messages",
        "google chat",
        "element",
        "mattermost",
        "zulip",
        "twitter",
        "reddit",
        "linkedin",
        "hacker news",
        "mastodon",
        "bluesky",
        "beeper",
    ];
    const CHAT_DOMAINS: &[&str] = &[
        "slack.com",
        "discord.com",
        "teams.microsoft.com",
        "whatsapp.com",
        "telegram.org",
        "messenger.com",
        "messages.google.com",
        "chat.google.com",
        "x.com",
        "twitter.com",
        "reddit.com",
        "linkedin.com",
        "news.ycombinator.com",
        "bsky.app",
        "mastodon.social",
        "threads.net",
        "threads.com",
    ];

    if ctx.url_hint_verified {
        if let Some(raw_url) = ctx.url_hint.as_deref() {
            if is_verified_webmail_url(raw_url, EMAIL_DOMAINS) {
                return WritingStyleScope::Email;
            }
        }
    }

    if let Some(ref h) = host {
        if CHAT_DOMAINS.iter().any(|d| host_matches_domain(h, d)) {
            return WritingStyleScope::Chat;
        }
        if EMAIL_DOMAINS.iter().any(|d| host_matches_domain(h, d)) {
            return WritingStyleScope::Email;
        }
    }

    if !crate::win32::context::is_browser_process(&ctx.bundle_id, &ctx.app_name) {
        if EXACT_CHAT_APPS
            .iter()
            .any(|&a| app_lower == a || stem == a)
            || CHAT_TOKENS
                .iter()
                .any(|&t| contains_on_token_boundary(&stem, t) || contains_on_token_boundary(&app_lower, t))
        {
            return WritingStyleScope::Chat;
        }

        let email_app_re = email_app_context_re();
        if email_app_re.is_match(ctx.app_name.trim())
            || email_app_re.is_match(ctx.bundle_id.trim())
            || email_app_re.is_match(&stem)
        {
            return WritingStyleScope::Email;
        }
    }

    WritingStyleScope::Other
}

fn is_valid_domain_query(query: &str) -> bool {
    if query.chars().any(char::is_whitespace) || query.ends_with(".exe") {
        return false;
    }
    let labels: Vec<&str> = query.split('.').collect();
    labels.len() >= 2
        && labels
            .iter()
            .all(|l| is_valid_host_label(l) && !l.starts_with('-') && !l.ends_with('-'))
}

fn contains_on_token_boundary(text: &str, query: &str) -> bool {
    if query.is_empty() || text.is_empty() {
        return false;
    }
    let mut offset = 0;
    while let Some(rel) = text[offset..].find(query) {
        let start = offset + rel;
        let end = start + query.len();
        let valid_start = text[..start]
            .chars()
            .next_back()
            .is_none_or(|c| !c.is_alphanumeric());
        let valid_end = text[end..]
            .chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric());
        if valid_start && valid_end {
            return true;
        }
        let Some(ch) = text[start..].chars().next() else {
            break;
        };
        offset = start + ch.len_utf8();
    }
    false
}

fn app_rule_match_score(app_match: &str, ctx: &ActiveWindowContext) -> u8 {
    let mut query = app_match.trim().to_ascii_lowercase();
    if let Some(stripped) = query.strip_suffix('.') {
        if stripped == "localhost" || is_valid_domain_query(stripped) {
            query = stripped.to_string();
        }
    }
    if query.is_empty() {
        return 0;
    }

    let app_lower = ctx.app_name.trim().to_ascii_lowercase();
    let bundle_lower = ctx.bundle_id.trim().to_ascii_lowercase();
    let stem = bundle_exe_stem(&bundle_lower);
    let url_host = verified_url_host(ctx);
    let is_domain_query = is_valid_domain_query(&query);
    let is_exact_host_query = query == "localhost" || is_domain_query;

    // Exact URL host match outranks browser-wide app/bundle rules -> score 5.
    if is_exact_host_query
        && url_host
            .as_deref()
            .is_some_and(|h| h == query || h.strip_prefix("www.") == Some(query.as_str()))
    {
        return 5;
    }

    // Host subdomain match (e.g. "example.com" matches "portal.example.com") -> score 4.
    if is_domain_query {
        if let Some(ref h) = url_host {
            if h.ends_with(&format!(".{query}")) {
                return 4;
            }
        }
    }

    // Exact match against bundle ID, exe stem, or app name -> score 3.
    if bundle_lower == query || stem == query || app_lower == query {
        return 3;
    }

    // Token-boundary match applies only to app/bundle names (never URL paths or queries),
    // and domain-like queries require an exact/subdomain host match above.
    if query.chars().count() >= 2
        && !is_domain_query
        && (contains_on_token_boundary(&app_lower, &query)
            || contains_on_token_boundary(&stem, &query)
            || contains_on_token_boundary(&bundle_lower, &query))
    {
        return 1;
    }

    0
}

/// Resolves the highest-precedence enabled writing style rule for `ctx`.
/// Requires a present, valid, non-excluded window context so disabled/HIPAA or
/// unknown context capture never activates surface or app style rules.
pub fn resolve_writing_style_rule<'a>(
    rules: &'a [WritingStyleRule],
    ctx: Option<&ActiveWindowContext>,
) -> Option<&'a WritingStyleRule> {
    let ctx = ctx.filter(|c| has_valid_target_context(c))?;

    let mut best: Option<(u8, usize, usize, &'a WritingStyleRule)> = None;
    for (idx, rule) in rules.iter().enumerate() {
        if !rule.enabled || rule.scope != WritingStyleScope::App {
            continue;
        }
        let Some(ref app_match) = rule.app_match else {
            continue;
        };
        let score = app_rule_match_score(app_match, ctx);
        if score == 0 {
            continue;
        }
        let match_len = app_match.trim().chars().count();
        let replace = match best {
            None => true,
            Some((best_score, best_len, best_idx, _)) => {
                score > best_score
                    || (score == best_score
                        && (match_len > best_len || (match_len == best_len && idx < best_idx)))
            }
        };
        if replace {
            best = Some((score, match_len, idx, rule));
        }
    }
    if let Some((_, _, _, rule)) = best {
        return Some(rule);
    }

    let surface = classify_surface_scope(Some(ctx));
    rules
        .iter()
        .find(|rule| rule.enabled && rule.scope == surface)
}

/// Resolves the effective polish level (`verbatim | clean | polished`), letting an
/// explicit app rule override the surface-category polish setting.
pub fn effective_polish_level<'a>(
    rule: Option<&'a WritingStyleRule>,
    surface: WritingStyleScope,
    chat_level: &'a str,
    email_level: &'a str,
    other_level: &'a str,
) -> &'a str {
    if let Some(app_level) = rule.and_then(WritingStyleRule::resolved_polish_level) {
        return app_level;
    }
    match surface {
        WritingStyleScope::Chat => chat_level,
        WritingStyleScope::Email => email_level,
        WritingStyleScope::Other | WritingStyleScope::App => other_level,
    }
}

pub(crate) fn scope_wire(scope: WritingStyleScope) -> &'static str {
    match scope {
        WritingStyleScope::Chat => "chat",
        WritingStyleScope::Email => "email",
        WritingStyleScope::Other | WritingStyleScope::App => "other",
    }
}

fn should_skip_opening_case_rewrite(text: &str, first_alpha_idx: usize) -> bool {
    let prefix = &text[..first_alpha_idx];
    if prefix.ends_with('@') || prefix.ends_with('#') {
        return true;
    }
    crate::text_processing::dictionary::protected_url_ranges(text)
        .iter()
        .any(|range| range.contains(&first_alpha_idx))
}

fn is_first_person_i_or_acronym(text: &str, first_alpha_idx: usize) -> bool {
    let rest = &text[first_alpha_idx..];
    let token: String = rest
        .chars()
        .take_while(|c| c.is_alphanumeric() || *c == '\'' || *c == '’')
        .collect();
    if matches!(
        token.as_str(),
        "I" | "I'm" | "I’m" | "I'll" | "I’ll" | "I've" | "I’ve" | "I'd" | "I’d"
    ) {
        return true;
    }

    let head = token.split(['\'', '’']).next().unwrap_or("");
    let alpha_chars: Vec<char> = head.chars().filter(|c| c.is_alphabetic()).collect();
    alpha_chars.len() >= 2 && alpha_chars.iter().all(|c| c.is_uppercase())
}

fn is_intentional_camel_brand(text: &str, first_alpha_idx: usize) -> bool {
    let rest = &text[first_alpha_idx..];
    let mut chars = rest.chars().take_while(|c| c.is_alphanumeric());
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_lowercase() && chars.any(|c| c.is_uppercase())
}

fn ends_with_preserved_abbreviation(trimmed: &str) -> bool {
    const ABBREVIATIONS: &[&str] = &[
        "e.g.", "i.e.", "etc.", "vs.", "a.m.", "p.m.", "dr.", "mr.", "mrs.", "ms.", "prof.",
        "u.s.", "u.k.",
    ];
    let last_token = trimmed
        .split_whitespace()
        .last()
        .unwrap_or("")
        .trim_start_matches(|c: char| matches!(c, '(' | '[' | '"' | '\'' | '“' | '‘'))
        .to_ascii_lowercase();
    if ABBREVIATIONS.iter().any(|abbr| last_token == *abbr) {
        return true;
    }
    // Preserve dotted initialisms like "A.I." or "U.S.A.".
    let dot_segments: Vec<&str> = last_token.trim_end_matches('.').split('.').collect();
    dot_segments.len() >= 2 && dot_segments.iter().all(|seg| seg.chars().count() == 1)
}

/// Returns true when sentence-case opening capitalization should leave the
/// first alphabetic token untouched (URLs, handles, or intentional camelCase
/// brands such as `iPhone`).
pub fn should_skip_sentence_case_opening(text: &str) -> bool {
    let Some((idx, _)) = text.char_indices().find(|(_, c)| c.is_alphabetic()) else {
        return false;
    };
    should_skip_opening_case_rewrite(text, idx) || is_intentional_camel_brand(text, idx)
}

/// Applies the explicit or learned opening-case policy while protecting URLs,
/// handles, first-person `I`/`I'm` forms, acronyms, and camelCase brands.
pub fn apply_opening_case_policy(text: &str, policy: OpeningCasePolicy) -> String {
    let mut out = text.to_string();
    match policy {
        OpeningCasePolicy::Lowercase => {
            if let Some((idx, ch)) = out.char_indices().find(|(_, c)| c.is_alphabetic()) {
                if ch.is_uppercase()
                    && !should_skip_opening_case_rewrite(&out, idx)
                    && !is_first_person_i_or_acronym(&out, idx)
                {
                    let lower: String = ch.to_lowercase().collect();
                    out.replace_range(idx..idx + ch.len_utf8(), &lower);
                }
            }
        }
        OpeningCasePolicy::SentenceCase => {
            if let Some((idx, ch)) = out.char_indices().find(|(_, c)| c.is_alphabetic()) {
                if ch.is_lowercase()
                    && !should_skip_opening_case_rewrite(&out, idx)
                    && !is_intentional_camel_brand(&out, idx)
                {
                    let upper: String = ch.to_uppercase().collect();
                    out.replace_range(idx..idx + ch.len_utf8(), &upper);
                }
            }
        }
        OpeningCasePolicy::Inherit => {}
    }
    out
}

fn is_german_closing_without_comma(normalized: &str) -> bool {
    if matches!(
        normalized,
        "guten morgen" | "guten tag" | "guten abend" | "guten nachmittag"
    ) {
        return false;
    }
    if matches!(
        normalized,
        "lg" | "bg" | "vg" | "mfg" | "guten rutsch" | "alles gute"
            | "bleib gesund" | "bleiben sie gesund" | "mach's gut" | "machs gut"
            | "vielen dank" | "besten dank" | "herzlichen dank"
            | "danke" | "danke schön" | "dankeschön" | "danke sehr"
            | "servus" | "tschüss" | "tschüs" | "tschau"
    ) {
        return true;
    }
    if normalized.contains("grüße")
        || normalized.contains("grüsse")
        || normalized.contains("gruesse")
        || normalized.contains("gruss")
        || normalized.contains("gruß")
        || normalized.contains("feiertage")
    {
        return true;
    }
    const GERMAN_PREFIXES: &[&str] = &[
        "mit ", "bis ",
        "beste ", "viele ", "herzliche ", "freundliche ", "sonnige ",
        "schöne ", "schönen ", "schönes ",
        "tolle ", "tollen ", "tolles ",
        "angenehmen ",
        "entspannte ", "entspannten ", "entspanntes ",
        "erholsame ", "erholsamen ", "erholsames ",
        "frohe ", "frohen ", "frohes ",
        "besinnliche ", "gutes ",
        "einen schönen ", "einen guten ", "einen tollen ",
        "einen angenehmen ", "einen entspannten ",
        "ein schönes ", "ein gutes ", "ein tolles ",
        "ein erholsames ", "ein entspanntes ",
    ];
    GERMAN_PREFIXES.iter().any(|prefix| normalized.starts_with(prefix))
}

pub(crate) fn ends_with_email_closing_block_for_sender(
    trimmed: &str,
    known_sender: Option<&str>,
) -> bool {
    const CLOSING_PHRASES: &[&str] = &[
        "thanks",
        "thank you",
        "many thanks",
        "thanks again",
        "thanks so much",
        "best",
        "best regards",
        "kind regards",
        "warm regards",
        "warmest regards",
        "regards",
        "sincerely",
        "yours truly",
        "yours sincerely",
        "all the best",
        "take care",
        "cheers",
        "warmly",
        "happy holidays",
        "happy new year",
        "merry christmas",
        "mit freundlichen grüßen",
        "mit freundlichen gruessen",
        "liebe grüße",
        "liebe gruesse",
        "viele grüße",
        "viele gruesse",
        "beste grüße",
        "beste gruesse",
        "schöne feiertage",
        "schönes wochenende",
        "schönen tag",
        "schönen abend",
        "guten rutsch",
        "frohe weihnachten",
        "alles gute",
        "bis bald",
        "bis dann",
        "bis morgen",
        "bis nächste woche",
        "bis später",
        "servus",
        "tschüss",
        "tschau",
        "lg",
        "bg",
        "vg",
        "mfg",
        "vielen dank",
        "danke",
        "cordialement",
        "bien cordialement",
        "saludos",
    ];
    const CLOSING_OPENERS: &[&str] = &[
        "kind", "kindest", "best", "warm", "warmest", "yours", "sincerely",
        "regards", "respectfully", "cheers", "thanks", "wishing", "merry",
        "bye", "goodbye", "warmly", "hugs", "ciao", "aloha", "xoxo", "xo",
        "thx", "mit", "beste", "viele", "herzliche", "freundliche",
        "schöne", "schönen", "schönes", "sonnige", "tollen", "tolles",
        "angenehmen", "frohe", "frohes", "erholsame", "erholsames",
        "besinnliche", "entspannte", "entspannten", "entspanntes", "gutes",
        "grüße", "grüsse", "gruesse", "gruss", "gruß", "vielen", "besten",
        "herzlichen", "danke", "dankeschön", "alles", "mach's", "machs",
        "bleib", "bleiben", "bis", "servus", "tschüss", "tschüs", "tschau",
        "lg", "bg", "vg", "mfg", "bonne", "bon", "bonnes", "cordialement",
        "bien", "amicalement", "merci", "saludos", "muchas",
    ];
    const CLOSING_OPENER_BIGRAMS: &[&str] = &[
        "with best", "with kind", "with warm", "with love", "with gratitude",
        "with thanks", "many thanks", "thank you", "take care", "stay safe",
        "stay well", "safe travels", "see you", "talk soon", "speak soon",
        "until next", "until soon", "catch you", "lots of", "wish you",
        "enjoy your", "enjoy the", "be well", "keep well", "happy holidays",
        "happy new", "happy thanksgiving", "happy easter", "happy hanukkah",
        "happy chanukkah", "happy weekend", "happy friday", "happy spring",
        "happy summer", "happy autumn", "happy fall", "happy winter",
        "happy travels", "happy anniversary", "happy birthday",
        "season's greetings", "seasons greetings", "un saludo",
        "einen schönen", "einen guten", "einen tollen", "einen angenehmen",
        "einen entspannten", "ein schönes", "ein gutes", "ein tolles",
        "ein erholsames", "ein entspanntes",
    ];
    const HAVE_A_WISH_ADJECTIVES: &[&str] = &[
        "great", "good", "nice", "lovely", "wonderful", "amazing", "fantastic",
        "happy", "safe", "relaxing", "peaceful", "restful", "productive",
        "pleasant", "awesome", "smooth", "terrific", "joyful", "festive",
        "bright", "magical", "blessed", "splendid", "fabulous", "brilliant",
        "cozy", "cheerful", "memorable", "fun", "super", "merry", "prosperous",
    ];
    const DISALLOWED_FINAL_WORDS: &[&str] = &[
        "and", "or", "but", "with", "to", "for", "from", "of", "in", "on", "at",
        "by", "as", "is", "are", "was", "were", "be", "been", "that", "this",
        "the", "a", "an", "my", "our", "your", "his", "her", "their", "said",
        "spoke", "asked", "ask", "told", "tell", "called", "emailed", "sent",
        "met", "saw", "know", "think", "believe", "mean", "about", "because",
        "if", "when", "while", "until", "than", "then", "also", "und", "oder",
        "aber", "mit", "zu", "für", "von", "aus", "et", "ou", "pour", "avec",
    ];
    let lines: Vec<&str> = trimmed.lines().map(str::trim).collect();
    if lines.len() < 2 {
        return false;
    }
    let last_line = lines[lines.len() - 1];
    let prev_line = lines[lines.len() - 2];
    if last_line.is_empty()
        || prev_line.is_empty()
        || last_line.len() > 60
        || prev_line.len() > 80
        || last_line.starts_with("- ")
        || last_line.starts_with("* ")
        || prev_line.starts_with("- ")
        || prev_line.starts_with("* ")
        || prev_line.starts_with("• ")
    {
        return false;
    }
    const NAME_PARTICLES: &[&str] = &[
        "von", "van", "de", "der", "den", "da", "di", "du", "del", "la", "le", "zu",
    ];
    const NON_NAME_CALENDAR_TOKENS: &[&str] = &[
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "christmas", "easter", "thanksgiving", "hanukkah", "chanukah", "new", "year",
        "holiday", "holidays", "summer", "winter", "spring", "fall", "autumn",
        "weekend", "week", "today", "tomorrow", "yesterday", "morning", "evening",
        "afternoon", "night", "montag", "dienstag", "mittwoch", "donnerstag",
        "freitag", "samstag", "sonntag", "januar", "februar", "märz", "juni",
        "juli", "oktober", "dezember", "weihnachten", "ostern", "feiertage",
        "wochenende", "urlaub", "feierabend",
    ];
    if last_line
        .chars()
        .last()
        .is_some_and(|c| matches!(c, '.' | '?' | '!' | ':' | ';' | '…' | ','))
    {
        return false;
    }
    let collapse_lower = |value: &str| {
        value
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase()
    };
    let matches_known_sender = known_sender
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .is_some_and(|sender| collapse_lower(last_line) == collapse_lower(sender));
    if !matches_known_sender {
        let words: Vec<&str> = last_line.split_whitespace().collect();
        if !(1..=4).contains(&words.len()) {
            return false;
        }
        let mut non_particle_words: Vec<&str> = Vec::new();
        let is_plausible_sender_name = words.iter().enumerate().all(|(idx, word)| {
            let mut chars = word.chars();
            let Some(first) = chars.next() else {
                return false;
            };
            let is_valid_chars = word
                .chars()
                .all(|c| c.is_alphabetic() || matches!(c, '\'' | '’' | '-'));
            if !is_valid_chars {
                return false;
            }
            if first.is_uppercase() {
                non_particle_words.push(*word);
                return true;
            }
            let is_middle_particle = idx > 0
                && idx + 1 < words.len()
                && NAME_PARTICLES.contains(&word.to_lowercase().as_str());
            is_middle_particle
        });
        if !is_plausible_sender_name || !(1..=3).contains(&non_particle_words.len()) {
            return false;
        }
        if non_particle_words
            .iter()
            .all(|w| NON_NAME_CALENDAR_TOKENS.contains(&w.to_lowercase().as_str()))
        {
            return false;
        }
    }
    let has_terminal_comma_or_bang = prev_line.ends_with(',') || prev_line.ends_with('!');
    let normalized_prev = prev_line
        .trim_end_matches(|c: char| matches!(c, ',' | '!' | '.'))
        .trim()
        .to_lowercase();
    if CLOSING_PHRASES.contains(&normalized_prev.as_str()) {
        return true;
    }
    if !has_terminal_comma_or_bang && !is_german_closing_without_comma(&normalized_prev) {
        return false;
    }
    if normalized_prev.chars().any(|c| matches!(c, '.' | '?' | ';' | ':')) {
        return false;
    }
    let prev_words: Vec<String> = normalized_prev
        .split_whitespace()
        .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'').to_string())
        .filter(|w| !w.is_empty())
        .collect();
    if prev_words.is_empty() || prev_words.len() > 12 {
        return false;
    }
    let first = prev_words[0].as_str();
    let last = prev_words[prev_words.len() - 1].as_str();
    if DISALLOWED_FINAL_WORDS.contains(&last) {
        return false;
    }
    if CLOSING_OPENERS.contains(&first)
        || (first == "liebe"
            && (normalized_prev.contains("grüß")
                || normalized_prev.contains("grüss")
                || normalized_prev.contains("gruess")
                || normalized_prev.contains("gruss")
                || normalized_prev.contains("gruß")))
    {
        return true;
    }
    if prev_words.len() >= 3
        && ((first == "have"
            && prev_words[1] == "a"
            && HAVE_A_WISH_ADJECTIVES.contains(&prev_words[2].as_str()))
            || ((first == "talk" || first == "speak")
                && prev_words[1] == "to"
                && prev_words[2] == "you"))
    {
        return true;
    }
    if prev_words.len() >= 2 {
        let bigram = format!("{} {}", prev_words[0], prev_words[1]);
        return CLOSING_OPENER_BIGRAMS.contains(&bigram.as_str());
    }
    false
}

/// Applies the trailing-period policy while preserving ellipses, abbreviations,
/// commas, dashes, lists, continuation words, and email closing signatures.
pub fn apply_trailing_period_policy(text: &str, policy: TrailingPeriodPolicy) -> String {
    apply_trailing_period_policy_for_sender(text, policy, None)
}

pub fn apply_trailing_period_policy_for_sender(
    text: &str,
    policy: TrailingPeriodPolicy,
    known_sender: Option<&str>,
) -> String {
    let trimmed = text.trim_end();
    match policy {
        TrailingPeriodPolicy::Omit => {
            if trimmed.ends_with('.')
                && !trimmed.ends_with("..")
                && !ends_with_preserved_abbreviation(trimmed)
            {
                return trimmed[..trimmed.len() - 1].to_string();
            }
        }
        TrailingPeriodPolicy::Require => {
            if trimmed.is_empty() {
                return text.to_string();
            }
            return crate::text_processing::formatter::ensured_trailing_punctuation_for_sender(
                trimmed,
                known_sender,
            );
        }
        TrailingPeriodPolicy::Inherit => {}
    }
    text.to_string()
}

/// Applies deterministic `StylePolicy` overrides after LLM cleanup so explicit
/// casing and trailing-period choices cannot be undone by an AI rewrite.
pub fn apply_post_ai_style_policy(
    text: &str,
    policy: StylePolicy,
    auto_punctuation_enabled: bool,
) -> String {
    apply_post_ai_style_policy_for_sender(text, policy, auto_punctuation_enabled, None)
}

pub fn apply_post_ai_style_policy_for_sender(
    text: &str,
    policy: StylePolicy,
    auto_punctuation_enabled: bool,
    known_sender: Option<&str>,
) -> String {
    let out = apply_opening_case_policy(text, policy.opening_case);
    if auto_punctuation_enabled {
        apply_trailing_period_policy_for_sender(&out, policy.trailing_period, known_sender)
    } else {
        out
    }
}

fn list_marker_line_count(text: &str) -> usize {
    text.lines()
        .filter(|line| crate::text_processing::formatter::line_has_list_marker(line))
        .count()
}

pub fn introduced_bullet_list(original: &str, candidate: &str) -> bool {
    list_marker_line_count(candidate) > list_marker_line_count(original)
}

/// Applies deterministic `StylePolicy` overrides after LLM cleanup and rejects
/// AI outputs that introduced new bullet or numbered lists when `list_markers == Omit`.
pub fn apply_post_ai_style_policy_checked(
    original: &str,
    candidate: &str,
    policy: StylePolicy,
    auto_punctuation_enabled: bool,
) -> Option<String> {
    apply_post_ai_style_policy_checked_for_sender(
        original,
        candidate,
        policy,
        auto_punctuation_enabled,
        None,
    )
}

pub fn apply_post_ai_style_policy_checked_for_sender(
    original: &str,
    candidate: &str,
    policy: StylePolicy,
    auto_punctuation_enabled: bool,
    known_sender: Option<&str>,
) -> Option<String> {
    if policy.list_markers == ListMarkersPolicy::Omit
        && introduced_bullet_list(original, candidate)
    {
        return None;
    }
    Some(apply_post_ai_style_policy_for_sender(
        candidate,
        policy,
        auto_punctuation_enabled,
        known_sender,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ctx(app_name: &str, bundle_id: &str, url_hint: Option<&str>) -> ActiveWindowContext {
        ActiveWindowContext {
            hwnd: 1,
            pid: 100,
            app_name: app_name.to_string(),
            bundle_id: bundle_id.to_string(),
            exe_path: None,
            window_title: app_name.to_string(),
            selected_text: None,
            selected_text_unsafe_for_replacement: false,
            selection_state_unreadable: false,
            surrounding_text: None,
            surrounding_text_truncated: false,
            url_hint: url_hint.map(str::to_string),
            url_hint_verified: url_hint.is_some(),
            caret_rect: None,
            focused_control: None,
            is_excluded: false,
        }
    }

    fn rule(
        id: &str,
        scope: WritingStyleScope,
        app_match: Option<&str>,
    ) -> WritingStyleRule {
        WritingStyleRule {
            id: id.to_string(),
            scope,
            app_match: app_match.map(str::to_string),
            label: String::new(),
            polish_level: None,
            opening_case: WritingOpeningCase::Default,
            trailing_period: WritingTrailingPeriod::Default,
            auto_bullets: WritingAutoBullets::Default,
            instruction: String::new(),
            enabled: true,
        }
    }

    #[test]
    fn normalize_sanitizes_dedupes_and_caps_rules() {
        let mut input = vec![
            WritingStyleRule {
                id: "chat-1".into(),
                scope: WritingStyleScope::Chat,
                app_match: Some("ignored.exe".into()),
                label: "".into(),
                polish_level: Some("verbatim".into()),
                opening_case: WritingOpeningCase::Lowercase,
                trailing_period: WritingTrailingPeriod::Omit,
                auto_bullets: WritingAutoBullets::Off,
                instruction: "  Keep it\n\tcasual \x07  ".into(),
                enabled: true,
            },
            WritingStyleRule {
                id: "chat-2".into(),
                scope: WritingStyleScope::Chat,
                app_match: None,
                label: "Duplicate chat".into(),
                polish_level: None,
                opening_case: WritingOpeningCase::SentenceCase,
                trailing_period: WritingTrailingPeriod::Always,
                auto_bullets: WritingAutoBullets::Default,
                instruction: "ignored".into(),
                enabled: true,
            },
            WritingStyleRule {
                id: "empty-app".into(),
                scope: WritingStyleScope::App,
                app_match: Some("   ".into()),
                label: "Empty".into(),
                polish_level: None,
                opening_case: WritingOpeningCase::Default,
                trailing_period: WritingTrailingPeriod::Default,
                auto_bullets: WritingAutoBullets::Default,
                instruction: String::new(),
                enabled: true,
            },
            WritingStyleRule {
                id: "dup-id".into(),
                scope: WritingStyleScope::App,
                app_match: Some("Slack".into()),
                label: "Slack".into(),
                polish_level: Some("bogus".into()),
                opening_case: WritingOpeningCase::Lowercase,
                trailing_period: WritingTrailingPeriod::Omit,
                auto_bullets: WritingAutoBullets::Default,
                instruction: "x".repeat(300),
                enabled: true,
            },
            WritingStyleRule {
                id: "dup-id".into(),
                scope: WritingStyleScope::App,
                app_match: Some("Discord".into()),
                label: "Discord".into(),
                polish_level: Some("clean".into()),
                opening_case: WritingOpeningCase::Default,
                trailing_period: WritingTrailingPeriod::Default,
                auto_bullets: WritingAutoBullets::Default,
                instruction: String::new(),
                enabled: true,
            },
        ];
        for i in 0..40 {
            input.push(rule(
                &format!("extra-{i}"),
                WritingStyleScope::App,
                Some(&format!("App{i}")),
            ));
        }

        let out = normalize_writing_style_rules(input);
        assert_eq!(out.len(), MAX_WRITING_STYLE_RULES);
        assert_eq!(out[0].id, "chat-1");
        assert_eq!(out[0].label, "Messages");
        assert_eq!(out[0].app_match, None);
        assert_eq!(out[0].polish_level, None);
        assert_eq!(out[0].instruction, "Keep it casual");

        assert_eq!(out[1].id, "dup-id");
        assert_eq!(out[1].polish_level, None);
        assert_eq!(
            out[1].instruction.chars().count(),
            MAX_WRITING_STYLE_INSTRUCTION_CHARS
        );
    }

    #[test]
    fn classifies_chat_email_and_other_surfaces() {
        assert_eq!(
            classify_surface_scope(Some(&ctx("Slack", "win.slack.exe", None))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("Google Chrome", "win.chrome.exe", Some("https://mail.google.com/mail/u/0")))),
            WritingStyleScope::Email
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("Outlook", "win.olk.exe", None))),
            WritingStyleScope::Email
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("Notion", "win.notion.exe", None))),
            WritingStyleScope::Other
        );
        for host in [
            "https://reddit.com/r/rust",
            "https://www.linkedin.com/feed",
            "https://chat.google.com/room/1",
            "https://messages.google.com/web",
            "https://web.telegram.org/k/",
            "https://web.whatsapp.com/",
            "https://bsky.app/profile/example",
            "https://www.threads.net/@example",
            "https://www.messenger.com/t/1",
        ] {
            assert_eq!(
                classify_surface_scope(Some(&ctx("Google Chrome", "win.chrome.exe", Some(host)))),
                WritingStyleScope::Chat,
                "Expected Chat scope for {host}"
            );
        }
        for host in [
            "https://app.tuta.com/mail",
            "https://outlook.office365.com/mail",
            "https://mail.yahoo.com/d/folders/1",
            "https://app.hey.com/topics/inbox",
            "https://outlook.cloud.microsoft/mail/inbox",
            "https://app.shortwave.com/",
            "https://mail.protonmail.com/",
            "https://www.icloud.com/mail",
            "https://www.fastmail.com/mail",
            "https://mail.zoho.eu/zm/",
            "https://mail.acme.com/owa/mail",
        ] {
            assert_eq!(
                classify_surface_scope(Some(&ctx("Google Chrome", "win.chrome.exe", Some(host)))),
                WritingStyleScope::Email,
                "Expected Email scope for {host}"
            );
        }
        for host in [
            "https://www.icloud.com/notes",
            "https://www.icloud.com/mailroom",
            "https://proton.me/mail",
            "https://example.org/post",
        ] {
            assert_eq!(
                classify_surface_scope(Some(&ctx("Google Chrome", "win.chrome.exe", Some(host)))),
                WritingStyleScope::Other,
                "Expected Other scope for {host}"
            );
        }
        assert_eq!(classify_surface_scope(None), WritingStyleScope::Other);
    }

    #[test]
    fn resolves_app_match_precedence_over_surface_rule() {
        let mut chat_rule = rule("surface-chat", WritingStyleScope::Chat, None);
        chat_rule.instruction = "surface chat".into();

        let mut token_fuzzy_rule = rule("app-sub", WritingStyleScope::App, Some("Desktop"));
        token_fuzzy_rule.instruction = "token-fuzzy".into();

        let mut exact_rule = rule("app-exact", WritingStyleScope::App, Some("Slack"));
        exact_rule.instruction = "exact".into();
        exact_rule.polish_level = Some("verbatim".into());

        let mut domain_rule = rule("app-domain", WritingStyleScope::App, Some("gmail.com"));
        domain_rule.instruction = "domain".into();

        let rules = vec![chat_rule, token_fuzzy_rule, exact_rule, domain_rule];

        // Exact match ("Slack", 5 chars) outranks longer token-boundary match ("Desktop", 7 chars).
        let slack = ctx("Slack", "win.slack-desktop.exe", None);
        let resolved = resolve_writing_style_rule(&rules, Some(&slack)).unwrap();
        assert_eq!(resolved.id, "app-exact");
        assert_eq!(
            effective_polish_level(Some(resolved), WritingStyleScope::Chat, "clean", "clean", "clean"),
            "verbatim"
        );

        // Unrelated substring collisions ("Edge" vs "Ledger Live", "Slack" vs "Slackware") must not match.
        let mut edge_polished = rule("app-edge", WritingStyleScope::App, Some("Edge"));
        edge_polished.polish_level = Some("polished".into());
        let slack_only = rule("app-slack-only", WritingStyleScope::App, Some("Slack"));
        let ledger = ctx("Ledger Live", "win.ledger-live.exe", None);
        assert!(resolve_writing_style_rule(&[edge_polished.clone()], Some(&ledger)).is_none());
        assert_eq!(
            effective_polish_level(
                resolve_writing_style_rule(&[edge_polished.clone()], Some(&ledger)),
                WritingStyleScope::Other,
                "clean",
                "clean",
                "verbatim",
            ),
            "verbatim"
        );
        let ms_edge = ctx("Microsoft Edge", "win.msedge.exe", None);
        assert_eq!(
            resolve_writing_style_rule(&[edge_polished], Some(&ms_edge)).unwrap().id,
            "app-edge"
        );
        let slackware = ctx("Slackware", "win.slackware.exe", None);
        assert!(resolve_writing_style_rule(&[slack_only.clone()], Some(&slackware)).is_none());
        let slack_desktop = ctx("Slack Desktop", "win.slack.exe", None);
        assert_eq!(
            resolve_writing_style_rule(&[slack_only], Some(&slack_desktop)).unwrap().id,
            "app-slack-only"
        );

        let gmail = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://mail.gmail.com/mail/u/0/#inbox"),
        );
        assert_eq!(
            resolve_writing_style_rule(&rules, Some(&gmail)).unwrap().id,
            "app-domain"
        );

        let mail = rule("app-gmail", WritingStyleScope::App, Some("mail.google.com"));
        let gmail_url = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://mail.google.com/mail/u/0/#inbox"),
        );
        let spoofed_url = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://evil.example.com/mail.google.com"),
        );
        let slack = rule("app-slack", WritingStyleScope::App, Some("Slack"));
        let github_slack_issue = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://github.com/slack/issues"),
        );
        assert_eq!(
            resolve_writing_style_rule(&[mail.clone()], Some(&gmail_url))
                .unwrap()
                .id,
            "app-gmail"
        );
        assert!(resolve_writing_style_rule(&[mail], Some(&spoofed_url)).is_none());
        assert!(resolve_writing_style_rule(&[slack], Some(&github_slack_issue)).is_none());

        let discord = ctx("Discord", "win.discord.exe", None);
        assert_eq!(
            resolve_writing_style_rule(&rules, Some(&discord))
                .unwrap()
                .id,
            "surface-chat"
        );
    }

    #[test]
    fn projections_and_post_ai_formatting_preserve_i_acronyms_and_ellipses() {
        let mut r = rule("slack", WritingStyleScope::App, Some("Slack"));
        r.opening_case = WritingOpeningCase::Lowercase;
        r.trailing_period = WritingTrailingPeriod::Omit;
        r.auto_bullets = WritingAutoBullets::Off;
        r.instruction = "Keep it snappy".into();

        let policy = r.to_style_policy();
        assert_eq!(policy.opening_case, OpeningCasePolicy::Lowercase);
        assert_eq!(policy.trailing_period, TrailingPeriodPolicy::Omit);
        assert_eq!(policy.list_markers, ListMarkersPolicy::Omit);
        assert_eq!(
            r.ai_style_instruction(true).as_deref(),
            Some("start with a lowercase letter; omit the trailing period; do not format as bullet points. Keep it snappy")
        );
        assert_eq!(
            r.ai_style_instruction(false).as_deref(),
            Some("start with a lowercase letter; do not format as bullet points. Keep it snappy")
        );

        assert_eq!(
            apply_post_ai_style_policy("We shipped the build.", policy, true),
            "we shipped the build"
        );
        assert_eq!(
            apply_post_ai_style_policy("I'm heading out now.", policy, true),
            "I'm heading out now"
        );
        assert_eq!(
            apply_post_ai_style_policy("API keys rotated.", policy, true),
            "API keys rotated"
        );
        assert_eq!(
            apply_post_ai_style_policy("Wait...", policy, true),
            "wait..."
        );
        assert_eq!(
            apply_post_ai_style_policy("Sounds good?", policy, true),
            "sounds good?"
        );
        assert_eq!(
            apply_post_ai_style_policy("Check e.g.", policy, true),
            "check e.g."
        );

        let sentence_policy = StylePolicy {
            opening_case: OpeningCasePolicy::SentenceCase,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Require,
        };
        assert_eq!(
            apply_post_ai_style_policy("sounds good", sentence_policy, true),
            "Sounds good."
        );
        assert_eq!(
            apply_post_ai_style_policy("iPhone works well", sentence_policy, true),
            "iPhone works well."
        );
        // Comma, dash, list items, continuation words, and email closing blocks must never receive a forced period.
        assert_eq!(
            apply_post_ai_style_policy("Thanks,", sentence_policy, true),
            "Thanks,"
        );
        assert_eq!(
            apply_post_ai_style_policy("Wait —", sentence_policy, true),
            "Wait —"
        );
        assert_eq!(
            apply_post_ai_style_policy("- Buy milk", sentence_policy, true),
            "- Buy milk"
        );
        assert_eq!(
            apply_post_ai_style_policy("1. First item", sentence_policy, true),
            "1. First item"
        );
        assert_eq!(
            apply_post_ai_style_policy("We need to", sentence_policy, true),
            "We need to"
        );
        assert_eq!(
            apply_post_ai_style_policy("Hi Sam,\n\nSee you tomorrow.\n\nBest,\nAlex", sentence_policy, true),
            "Hi Sam,\n\nSee you tomorrow.\n\nBest,\nAlex"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hey Elona,\n\nEverything worked out.\n\nKind regards and have a great holiday season,\nThomas",
                sentence_policy,
                true
            ),
            "Hey Elona,\n\nEverything worked out.\n\nKind regards and have a great holiday season,\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hey Elona,\n\nAlles erledigt.\n\nLiebe Grüße und schöne Feiertage\nThomas",
                sentence_policy,
                true
            ),
            "Hey Elona,\n\nAlles erledigt.\n\nLiebe Grüße und schöne Feiertage\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hey Elona,\n\nEverything worked out.\n\nWishing you a bright 2027,\nThomas",
                sentence_policy,
                true
            ),
            "Hey Elona,\n\nEverything worked out.\n\nWishing you a bright 2027,\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Take the next exit,\nthen turn left",
                sentence_policy,
                true
            ),
            "Take the next exit,\nthen turn left."
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nBis morgen\nThomas",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nBis morgen\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nSchönes Wochenende\nThomas",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nSchönes Wochenende\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nSchönen Feierabend\nThomas",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nSchönen Feierabend\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nBest regards,\nThomas van Dijk",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nBest regards,\nThomas van Dijk"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nBest regards,\nSean O’Connor",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nBest regards,\nSean O’Connor"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nBest regards,\nÉlodie van der Meer",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nBest regards,\nÉlodie van der Meer"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Have a great time,\nFriday",
                sentence_policy,
                true
            ),
            "Have a great time,\nFriday."
        );
        for closing_block in [
            "Hi Sam,\n\nEinen schönen Rest der Woche\nThomas",
            "Hi Sam,\n\nTollen Tag\nThomas",
            "Hi Sam,\n\nEntspanntes Wochenende\nThomas",
            "Hi Sam,\n\nAngenehmen Feierabend\nThomas",
            "Hi Sam,\n\nGutes neues Jahr\nThomas",
            "Hi Sam,\n\nBleiben Sie gesund\nThomas",
        ] {
            assert_eq!(
                apply_post_ai_style_policy(closing_block, sentence_policy, true),
                closing_block
            );
        }
        assert_eq!(
            apply_post_ai_style_policy(
                "Take the next exit,\nMain Street",
                sentence_policy,
                true
            ),
            "Take the next exit,\nMain Street."
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nHappy holidays and best wishes,\nThomas",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nHappy holidays and best wishes,\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy_for_sender(
                "Hi Sam,\n\nBest regards,\nApril",
                sentence_policy,
                true,
                Some("April")
            ),
            "Hi Sam,\n\nBest regards,\nApril"
        );
        assert_eq!(
            apply_post_ai_style_policy_for_sender(
                "Hi Sam,\n\nBest regards,\nApril",
                sentence_policy,
                true,
                None
            ),
            "Hi Sam,\n\nBest regards,\nApril."
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "The contract is ready.\n\nTalk to our account manager,\nAlex Smith",
                sentence_policy,
                true
            ),
            "The contract is ready.\n\nTalk to our account manager,\nAlex Smith."
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Sam,\n\nTalk to you next week,\nThomas",
                sentence_policy,
                true
            ),
            "Hi Sam,\n\nTalk to you next week,\nThomas"
        );

        let mut settings = crate::settings::PersistedSettings::default();
        settings.email_signoff_name = None;
        settings.user_display_name = Some("  April  ".to_string());
        assert_eq!(
            apply_post_ai_style_policy_for_sender(
                "Hi Sam,\n\nBest regards,\nApril",
                sentence_policy,
                true,
                settings.resolved_email_signoff_name()
            ),
            "Hi Sam,\n\nBest regards,\nApril"
        );
        let cfg = crate::text_processing::PostProcessingConfiguration {
            remove_fillers_enabled: false,
            remove_false_starts_enabled: false,
            itn_enabled: false,
            auto_punctuation_enabled: true,
            bullet_points_enabled: false,
            learned_style_policy: sentence_policy,
            email_signoff_name: settings.resolved_email_signoff_name().map(str::to_string),
            ..Default::default()
        };
        assert_eq!(
            crate::text_processing::PostProcessor::run(
                "Hi Sam,\n\nBest regards,\nApril",
                &cfg,
                &[],
                None,
                &[],
                None,
            )
            .text,
            "Hi Sam,\n\nBest regards,\nApril"
        );
        assert_eq!(
            apply_post_ai_style_policy("Liebe Anna,\nVielen Dank", sentence_policy, true),
            "Liebe Anna,\nVielen Dank."
        );
        assert_eq!(
            apply_post_ai_style_policy("Hi Anna,\n\nLiebe Grüße,\nThomas", sentence_policy, true),
            "Hi Anna,\n\nLiebe Grüße,\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy(
                "Hi Anna,\n\nLiebe Grüße aus Berlin,\nThomas",
                sentence_policy,
                true
            ),
            "Hi Anna,\n\nLiebe Grüße aus Berlin,\nThomas"
        );
        assert_eq!(
            apply_post_ai_style_policy_for_sender(
                "Hi Sam,\n\nBest regards,\nMaría del Carmen de León",
                sentence_policy,
                true,
                Some("María del Carmen de León")
            ),
            "Hi Sam,\n\nBest regards,\nMaría del Carmen de León"
        );
        assert_eq!(
            apply_post_ai_style_policy_for_sender(
                "Hi Sam,\n\nBest regards,\nMaría del Carmen de León",
                sentence_policy,
                true,
                None
            ),
            "Hi Sam,\n\nBest regards,\nMaría del Carmen de León."
        );
    }

    #[test]
    fn lenient_parser_fails_closed_on_malformed_enabled_and_resolver_requires_eligible_context() {
        let items: Vec<serde_json::Value> = serde_json::from_str(
            r#"[
              {"id":"bad-str","scope":"other","enabled":"false","instruction":"must skip"},
              {"id":"bad-num","scope":"chat","enabled":0,"instruction":"must skip"},
              {"id":"explicit-off","scope":"email","enabled":false,"instruction":"stays off"},
              {"id":"absent-flag","scope":"other","instruction":"defaults enabled"},
              {"id":"null-flag","scope":"chat","enabled":null,"instruction":"null defaults enabled"}
            ]"#,
        )
        .unwrap();
        let parsed = parse_writing_style_rules_lenient(&items);
        let ids: Vec<&str> = parsed.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, vec!["explicit-off", "absent-flag", "null-flag"]);
        assert!(!parsed[0].enabled);
        assert!(parsed[1].enabled);
        assert!(parsed[2].enabled);

        assert!(resolve_writing_style_rule(&parsed, None).is_none());
        let mut excluded = ctx("Slack", "win.slack.exe", None);
        excluded.is_excluded = true;
        assert!(resolve_writing_style_rule(&parsed, Some(&excluded)).is_none());
        assert_eq!(
            resolve_writing_style_rule(&parsed, Some(&ctx("Notion", "win.notion.exe", None)))
                .map(|r| r.id.as_str()),
            Some("absent-flag")
        );

        let superhuman_url = crate::win32::context::infer_browser_url_hint(
            "win.chrome.exe",
            "Google Chrome",
            "Inbox - Superhuman - Google Chrome",
        );
        assert_eq!(superhuman_url.as_deref(), Some("https://mail.superhuman.com"));
        let superhuman_ctx = ctx("Google Chrome", "win.chrome.exe", superhuman_url.as_deref());
        let superhuman_surface = classify_surface_scope(Some(&superhuman_ctx));
        assert_eq!(superhuman_surface, WritingStyleScope::Email);
        assert_eq!(
            effective_polish_level(None, superhuman_surface, "clean", "verbatim", "clean"),
            "verbatim"
        );
    }

    #[test]
    fn post_ai_style_policy_rejects_introduced_lists_when_bullets_omitted() {
        let omit_bullets = StylePolicy {
            opening_case: OpeningCasePolicy::Inherit,
            list_markers: ListMarkersPolicy::Omit,
            trailing_period: TrailingPeriodPolicy::Inherit,
        };
        let allow_bullets = StylePolicy {
            opening_case: OpeningCasePolicy::Inherit,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Inherit,
        };

        for candidate in [
            "- First item\n- Second item",
            "* First item\n* Second item",
            "+ First item\n+ Second item",
            "+\tFirst item",
            "• First item\n• Second item",
            "· First item\n· Second item",
            "1. First item\n2. Second item",
        ] {
            assert!(
                apply_post_ai_style_policy_checked(
                    "first item and second item",
                    candidate,
                    omit_bullets,
                    true,
                )
                .is_none(),
                "Expected rejection for candidate: {candidate}"
            );
            assert!(
                apply_post_ai_style_policy_checked(
                    "first item and second item",
                    candidate,
                    allow_bullets,
                    true,
                )
                .is_some()
            );
        }

        // Ordinary prose with omit_bullets is accepted and formatted.
        assert_eq!(
            apply_post_ai_style_policy_checked(
                "we need two things today",
                "We need two things today.",
                StylePolicy {
                    opening_case: OpeningCasePolicy::Lowercase,
                    list_markers: ListMarkersPolicy::Omit,
                    trailing_period: TrailingPeriodPolicy::Omit,
                },
                true,
            )
            .as_deref(),
            Some("we need two things today")
        );

        // Pre-existing list markers do not count as newly introduced by AI.
        assert_eq!(
            apply_post_ai_style_policy_checked(
                "- First item\n- Second item",
                "- First item\n- Second item",
                omit_bullets,
                true,
            )
            .as_deref(),
            Some("- First item\n- Second item")
        );
    }

    #[test]
    fn site_rules_rank_above_browser_wide_rules_for_exact_and_subdomain_hosts() {
        let mut chrome_polished = rule("app-chrome", WritingStyleScope::App, Some("Google Chrome"));
        chrome_polished.polish_level = Some("polished".to_string());
        let mut x_verbatim = rule("app-x", WritingStyleScope::App, Some("x.com"));
        x_verbatim.polish_level = Some("verbatim".to_string());
        let mut example_clean = rule("app-example", WritingStyleScope::App, Some("example.com"));
        example_clean.polish_level = Some("clean".to_string());
        let mut portal_verbatim =
            rule("app-portal", WritingStyleScope::App, Some("portal.example.com"));
        portal_verbatim.polish_level = Some("verbatim".to_string());

        let x_ctx = ctx("Google Chrome", "win.chrome.exe", Some("https://x.com/home"));
        let rules_exact = [chrome_polished.clone(), x_verbatim];
        let matched_x = resolve_writing_style_rule(&rules_exact, Some(&x_ctx)).unwrap();
        assert_eq!(matched_x.id, "app-x");
        assert_eq!(matched_x.resolved_polish_level(), Some("verbatim"));

        let portal_ctx = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://portal.example.com/app"),
        );
        let rules_sub = [chrome_polished.clone(), example_clean.clone()];
        let matched_sub = resolve_writing_style_rule(&rules_sub, Some(&portal_ctx)).unwrap();
        assert_eq!(matched_sub.id, "app-example");
        assert_eq!(matched_sub.resolved_polish_level(), Some("clean"));

        let rules_specific = [chrome_polished, example_clean, portal_verbatim];
        let matched_specific =
            resolve_writing_style_rule(&rules_specific, Some(&portal_ctx)).unwrap();
        assert_eq!(matched_specific.id, "app-portal");
        assert_eq!(matched_specific.resolved_polish_level(), Some("verbatim"));
    }

    #[test]
    fn rejects_unverified_url_hints_and_invalid_or_unknown_window_contexts() {
        let mut chrome_verbatim =
            rule("app-chrome", WritingStyleScope::App, Some("Google Chrome"));
        chrome_verbatim.polish_level = Some("verbatim".to_string());
        let mut gmail_clean =
            rule("app-gmail", WritingStyleScope::App, Some("mail.google.com"));
        gmail_clean.polish_level = Some("clean".to_string());
        let other_clean = rule("surface-other", WritingStyleScope::Other, None);

        // Unverified title-inferred URL must not classify as Email or override browser Verbatim.
        let mut unverified_ctx =
            ctx("Google Chrome", "win.chrome.exe", Some("https://mail.google.com"));
        unverified_ctx.url_hint_verified = false;
        assert_eq!(
            classify_surface_scope(Some(&unverified_ctx)),
            WritingStyleScope::Other
        );
        let rules = [chrome_verbatim, gmail_clean, other_clean.clone()];
        let matched = resolve_writing_style_rule(&rules, Some(&unverified_ctx)).unwrap();
        assert_eq!(matched.id, "app-chrome");
        assert_eq!(matched.resolved_polish_level(), Some("verbatim"));

        // Verified UIA URL activates the site rule and classifies as Email.
        let mut verified_ctx = unverified_ctx;
        verified_ctx.url_hint_verified = true;
        assert_eq!(
            classify_surface_scope(Some(&verified_ctx)),
            WritingStyleScope::Email
        );
        let matched_verified = resolve_writing_style_rule(&rules, Some(&verified_ctx)).unwrap();
        assert_eq!(matched_verified.id, "app-gmail");

        // Synthetic unknown/zero contexts must not activate Everything else rules.
        let zero_ctx = ctx("Notepad", "win.notepad.exe", None);
        let invalid_hwnd = ActiveWindowContext {
            hwnd: 0,
            ..zero_ctx.clone()
        };
        let invalid_pid = ActiveWindowContext { pid: 0, ..zero_ctx };
        let synthetic_unknown = ActiveWindowContext {
            hwnd: 12,
            pid: 99,
            app_name: "Unknown".to_string(),
            bundle_id: "win.unknown.exe".to_string(),
            ..invalid_hwnd.clone()
        };
        let all_rules = [other_clean];
        assert!(resolve_writing_style_rule(&all_rules, Some(&invalid_hwnd)).is_none());
        assert!(resolve_writing_style_rule(&all_rules, Some(&invalid_pid)).is_none());
        assert!(resolve_writing_style_rule(&all_rules, Some(&synthetic_unknown)).is_none());
    }

    #[test]
    fn verified_webmail_routes_classify_as_email_while_other_paths_stay_other() {
        for url in [
            "https://www.icloud.com/mail",
            "https://www.fastmail.com/mail",
            "https://mail.zoho.eu",
            "https://mail.company.com/owa",
        ] {
            let mut webmail_ctx = ctx("Google Chrome", "win.chrome.exe", Some(url));
            webmail_ctx.url_hint_verified = true;
            assert_eq!(
                classify_surface_scope(Some(&webmail_ctx)),
                WritingStyleScope::Email,
                "Expected Email scope for verified {url}"
            );

            webmail_ctx.url_hint_verified = false;
            assert_eq!(
                classify_surface_scope(Some(&webmail_ctx)),
                WritingStyleScope::Other,
                "Expected Other scope for unverified {url}"
            );
        }

        for non_email in ["https://www.icloud.com/notes", "https://proton.me/mail"] {
            let mut other_ctx = ctx("Google Chrome", "win.chrome.exe", Some(non_email));
            other_ctx.url_hint_verified = true;
            assert_eq!(
                classify_surface_scope(Some(&other_ctx)),
                WritingStyleScope::Other,
                "Expected Other scope for {non_email}"
            );
        }
    }

    #[test]
    fn single_word_app_rules_do_not_match_tld_suffixes_over_browser_verbatim() {
        let mut chrome_verbatim =
            rule("app-chrome", WritingStyleScope::App, Some("Google Chrome"));
        chrome_verbatim.polish_level = Some("verbatim".to_string());
        let mut ai_polished = rule("app-ai", WritingStyleScope::App, Some("AI"));
        ai_polished.polish_level = Some("polished".to_string());
        let mut malformed_tld = rule("app-dot-ai", WritingStyleScope::App, Some(".ai"));
        malformed_tld.polish_level = Some("polished".to_string());
        let mut example_clean = rule("app-example", WritingStyleScope::App, Some("example.com"));
        example_clean.polish_level = Some("clean".to_string());
        let mut localhost_clean =
            rule("app-localhost", WritingStyleScope::App, Some("localhost"));
        localhost_clean.polish_level = Some("clean".to_string());

        let mut perplexity_ctx =
            ctx("Google Chrome", "win.chrome.exe", Some("https://perplexity.ai/search"));
        perplexity_ctx.url_hint_verified = true;
        let rules = [
            chrome_verbatim.clone(),
            ai_polished.clone(),
            malformed_tld.clone(),
        ];
        let matched = resolve_writing_style_rule(&rules, Some(&perplexity_ctx)).unwrap();
        assert_eq!(matched.id, "app-chrome");
        assert_eq!(matched.resolved_polish_level(), Some("verbatim"));
        assert!(resolve_writing_style_rule(&[ai_polished, malformed_tld], Some(&perplexity_ctx)).is_none());

        let mut portal_ctx =
            ctx("Google Chrome", "win.chrome.exe", Some("https://portal.example.com/app"));
        portal_ctx.url_hint_verified = true;
        assert_eq!(
            resolve_writing_style_rule(&[chrome_verbatim.clone(), example_clean], Some(&portal_ctx))
                .unwrap()
                .id,
            "app-example"
        );

        let mut localhost_ctx =
            ctx("Google Chrome", "win.chrome.exe", Some("http://localhost:3000"));
        localhost_ctx.url_hint_verified = true;
        assert_eq!(
            resolve_writing_style_rule(&[chrome_verbatim, localhost_clean], Some(&localhost_ctx))
                .unwrap()
                .id,
            "app-localhost"
        );

        assert_eq!(
            classify_surface_scope(Some(&ctx("Beeper", "win.beeper.exe", None))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("Threads", "win.threads.exe", None))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx(
                "Microsoft Teams (work or school)",
                "win.ms-teams.exe",
                None
            ))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("Messages", "win.messages.exe", None))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("X", "win.x.exe", None))),
            WritingStyleScope::Chat
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx("App X", "win.app-x.exe", None))),
            WritingStyleScope::Other
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx(
                "System Messages",
                "win.system messages.exe",
                None
            ))),
            WritingStyleScope::Other
        );
        assert_eq!(
            classify_surface_scope(Some(&ctx(
                "Thread Inspector",
                "win.thread inspector.exe",
                None
            ))),
            WritingStyleScope::Other
        );

        let mut chrome_polished =
            rule("app-chrome-polished", WritingStyleScope::App, Some("Google Chrome"));
        chrome_polished.polish_level = Some("polished".to_string());
        for prefix_host in ["org.example.com", "com.example.com", "win.example.com"] {
            let mut site_rule = rule("site-prefix", WritingStyleScope::App, Some(prefix_host));
            site_rule.polish_level = Some("verbatim".to_string());

            let exact_url = format!("https://{prefix_host}/app");
            let mut exact_ctx = ctx("Google Chrome", "win.chrome.exe", Some(&exact_url));
            exact_ctx.url_hint_verified = true;
            assert_eq!(
                resolve_writing_style_rule(
                    &[chrome_polished.clone(), site_rule.clone()],
                    Some(&exact_ctx),
                )
                .unwrap()
                .id,
                "site-prefix"
            );

            let sub_url = format!("https://sub.{prefix_host}/app");
            let mut sub_ctx = ctx("Google Chrome", "win.chrome.exe", Some(&sub_url));
            sub_ctx.url_hint_verified = true;
            assert_eq!(
                resolve_writing_style_rule(&[chrome_polished.clone(), site_rule], Some(&sub_ctx))
                    .unwrap()
                    .id,
                "site-prefix"
            );
        }
    }

    #[test]
    fn opening_case_policies_protect_numeric_and_schemeless_url_paths() {
        let protected = [
            "127.0.0.1:8080/Reports",
            "127.0.0.1:8080/reports",
            "192.168.1.5/Admin/Panel",
            "localhost:3000/Admin",
            "example.com/Reports",
        ];
        for sample in protected {
            assert_eq!(
                apply_opening_case_policy(sample, OpeningCasePolicy::Lowercase),
                sample,
                "lowercase policy must not corrupt URL path for {sample}"
            );
            assert_eq!(
                apply_opening_case_policy(sample, OpeningCasePolicy::SentenceCase),
                sample,
                "sentence_case policy must not alter URL scheme/host/path for {sample}"
            );
            assert!(
                should_skip_sentence_case_opening(sample),
                "should_skip_sentence_case_opening must skip {sample}"
            );
        }
        assert_eq!(
            apply_opening_case_policy("Check 127.0.0.1:8080/Reports", OpeningCasePolicy::Lowercase),
            "check 127.0.0.1:8080/Reports"
        );
    }

    #[test]
    fn trailing_dns_root_dot_matches_site_rule_and_webmail_while_rejecting_double_dot() {
        let mut chrome_polished =
            rule("app-chrome-polished", WritingStyleScope::App, Some("Google Chrome"));
        chrome_polished.polish_level = Some("polished".to_string());

        let mut example_verbatim =
            rule("app-example-verbatim", WritingStyleScope::App, Some("example.com"));
        example_verbatim.polish_level = Some("verbatim".to_string());

        let mut idn_verbatim = rule(
            "app-idn-verbatim",
            WritingStyleScope::App,
            Some("xn--bcher-kva.de"),
        );
        idn_verbatim.polish_level = Some("verbatim".to_string());

        let normalized_idn =
            crate::win32::context::normalize_browser_url_for_context("https://bücher.de./shop", false);
        assert_eq!(normalized_idn.as_deref(), Some("https://xn--bcher-kva.de"));

        let rules = [chrome_polished, example_verbatim, idn_verbatim];
        for (raw_url, expected_id) in [
            ("https://example.com./", "app-example-verbatim"),
            ("https://bücher.de./shop", "app-idn-verbatim"),
            (normalized_idn.as_deref().unwrap(), "app-idn-verbatim"),
        ] {
            let mut site_ctx = ctx("Google Chrome", "win.chrome.exe", Some(raw_url));
            site_ctx.url_hint_verified = true;
            let resolved = resolve_writing_style_rule(&rules, Some(&site_ctx)).unwrap();
            assert_eq!(resolved.id, expected_id);
            assert_eq!(resolved.resolved_polish_level(), Some("verbatim"));
        }

        let mut webmail_ctx = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://mail.google.com./mail/u/0/"),
        );
        webmail_ctx.url_hint_verified = true;
        assert_eq!(
            classify_surface_scope(Some(&webmail_ctx)),
            WritingStyleScope::Email
        );

        let mut bad_site_ctx = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://example.com../"),
        );
        bad_site_ctx.url_hint_verified = true;
        let bad_resolved = resolve_writing_style_rule(&rules, Some(&bad_site_ctx)).unwrap();
        assert_eq!(bad_resolved.id, "app-chrome-polished");

        let mut bad_webmail_ctx = ctx(
            "Google Chrome",
            "win.chrome.exe",
            Some("https://mail.google.com../mail/u/0/"),
        );
        bad_webmail_ctx.url_hint_verified = true;
        assert_eq!(
            classify_surface_scope(Some(&bad_webmail_ctx)),
            WritingStyleScope::Other
        );
    }

    #[test]
    fn corporate_webmail_is_ineligible_for_exemplars_while_keeping_host_style_routing() {
        let corp_rule = {
            let mut r = rule("site-corp", WritingStyleScope::App, Some("portal.corp.example"));
            r.polish_level = Some("polished".to_string());
            r
        };

        for (title, raw_url) in [
            ("Inbox - Outlook", "https://portal.corp.example/owa/"),
            (
                "Inbox - Outlook - Google Chrome",
                "https://portal.corp.example/owa/mail",
            ),
            (
                "Inbox - Outlook - Work - Microsoft Edge",
                "https://portal.corp.example/owa/",
            ),
            (
                "Inbox - Outlook and 3 more pages - Personal - Microsoft Edge",
                "https://portal.corp.example/owa/",
            ),
            (
                "Roundcube Webmail :: Inbox - Google Chrome",
                "https://portal.corp.example/roundcube/?_task=mail",
            ),
            (
                "Inbox - Roundcube - Google Chrome",
                "https://portal.corp.example/webmail/inbox",
            ),
            (
                "Inbox - alice@corp.example - Acme Mail - Google Chrome",
                "https://portal.corp.example/owa/",
            ),
        ] {
            let normalized_url =
                crate::win32::context::normalize_browser_url_for_context(raw_url, false)
                    .expect("corporate webmail URL normalizes");
            let mut webmail_ctx = ctx("Google Chrome", "win.chrome.exe", Some(&normalized_url));
            webmail_ctx.window_title = title.to_string();
            webmail_ctx.url_hint_verified = true;

            // Preserve URL-only writing-style routing for portal.corp.example.
            assert_eq!(
                classify_surface_scope(Some(&webmail_ctx)),
                WritingStyleScope::Other,
                "style scope stayed Other for {title} ({normalized_url})"
            );
            assert_eq!(
                resolve_writing_style_rule(std::slice::from_ref(&corp_rule), Some(&webmail_ctx))
                    .map(|r| r.id.as_str()),
                Some("site-corp"),
                "explicit host rule still matches {title} ({normalized_url})"
            );
            assert!(
                is_recognized_email_context_for_exemplars(&webmail_ctx),
                "expected email context for {title} ({normalized_url})"
            );
            assert!(
                !is_context_eligible_for_edit_exemplars(&webmail_ctx),
                "expected exemplar ineligibility for {title} ({normalized_url})"
            );
        }

        // Ordinary page on the exact same corporate host remains eligible for exemplars.
        let dashboard_url = crate::win32::context::normalize_browser_url_for_context(
            "https://portal.corp.example/dashboard",
            false,
        )
        .unwrap();
        assert_eq!(dashboard_url, "https://portal.corp.example");
        let mut dashboard_ctx = ctx("Google Chrome", "win.chrome.exe", Some(&dashboard_url));
        dashboard_ctx.window_title = "Dashboard - Corp Portal - Google Chrome".to_string();
        dashboard_ctx.url_hint_verified = true;
        assert_eq!(
            classify_surface_scope(Some(&dashboard_ctx)),
            WritingStyleScope::Other
        );
        assert!(!is_recognized_email_context_for_exemplars(&dashboard_ctx));
        assert!(is_context_eligible_for_edit_exemplars(&dashboard_ctx));

        // Negative cases mentioning email brands in non-email contexts stay eligible.
        for (app, bundle, title, raw_url) in [
            (
                "Google Chrome",
                "win.chrome.exe",
                "How to export Outlook - ChatGPT - Google Chrome",
                Some("https://chatgpt.com/c/123"),
            ),
            (
                "Google Chrome",
                "win.chrome.exe",
                "New Issue · roundcube/roundcubemail - Google Chrome",
                Some("https://github.com/roundcube/roundcubemail/issues/new"),
            ),
            (
                "Google Chrome",
                "win.chrome.exe",
                "Contact - bob@acme.com - Acme Mail Order - Google Chrome",
                Some("https://portal.corp.example/owa/"),
            ),
            (
                "Cursor",
                "win.cursor.exe",
                "Export Outlook Mail - Cursor",
                None,
            ),
        ] {
            let normalized = raw_url
                .and_then(|u| crate::win32::context::normalize_browser_url_for_context(u, false));
            let mut non_email = ctx(app, bundle, normalized.as_deref());
            non_email.window_title = title.to_string();
            non_email.url_hint_verified = normalized.is_some();
            assert!(
                !is_recognized_email_context_for_exemplars(&non_email),
                "unexpected email classification for {app}: {title}"
            );
            assert!(
                is_context_eligible_for_edit_exemplars(&non_email),
                "unexpected exemplar block for {app}: {title}"
            );
        }
    }

    #[test]
    fn native_email_apps_align_with_webui_and_follow_email_surface_polish() {
        for (exe, expected_rule_match) in [
            ("tuta.exe", "Tuta"),
            ("tuta-desktop.exe", "Tuta"),
            ("tutanota.exe", "Tutanota"),
            ("tutanota-desktop.exe", "Tutanota"),
            ("fastmail.exe", "Fastmail"),
            ("gmail.exe", "Gmail"),
            ("protonmail.exe", "Proton Mail"),
            ("spark.exe", "Spark"),
            ("canarymail.exe", "Canary Mail"),
            ("mailbird.exe", "Mailbird"),
            ("emclient.exe", "eM Client"),
            ("mailspring.exe", "Mailspring"),
        ] {
            let app = crate::win32::context::friendly_app_name_from_exe(exe);
            assert_eq!(app, expected_rule_match, "unexpected friendly name for {exe}");
            let bundle = format!("win.{exe}");
            let mail_ctx = ctx(&app, &bundle, None);
            let scope = classify_surface_scope(Some(&mail_ctx));
            assert_eq!(
                scope,
                WritingStyleScope::Email,
                "expected Email for {app} ({bundle})"
            );

            // Explicit app rule with polish_level = Some("verbatim") overrides Email "clean" and Other "polished".
            let mut explicit_rule = rule("app-mail", WritingStyleScope::App, Some(expected_rule_match));
            explicit_rule.polish_level = Some("verbatim".to_string());
            explicit_rule.instruction = "Keep formal tone".to_string();
            let explicit_rules = [explicit_rule];
            let explicit_resolved = resolve_writing_style_rule(&explicit_rules, Some(&mail_ctx));
            assert_eq!(
                explicit_resolved.map(|r| r.id.as_str()),
                Some("app-mail"),
                "expected explicit app-mail match for {app}"
            );
            assert_eq!(
                effective_polish_level(explicit_resolved, scope, "clean", "clean", "polished"),
                "verbatim",
                "expected explicit app Verbatim override for {app}"
            );

            // Inheriting rule (polish_level = None) matches app-mail and inherits Email "verbatim" over Other "clean".
            let mut inheriting_rule = rule("app-mail", WritingStyleScope::App, Some(expected_rule_match));
            inheriting_rule.polish_level = None;
            inheriting_rule.instruction = "Keep formal tone".to_string();
            let inheriting_rules = [inheriting_rule];
            let inheriting_resolved = resolve_writing_style_rule(&inheriting_rules, Some(&mail_ctx));
            assert_eq!(
                inheriting_resolved.map(|r| r.id.as_str()),
                Some("app-mail"),
                "expected inheriting app-mail match for {app}"
            );
            assert_eq!(
                effective_polish_level(inheriting_resolved, scope, "clean", "verbatim", "clean"),
                "verbatim",
                "expected Email Verbatim policy for {app}"
            );
            assert!(
                !is_context_eligible_for_edit_exemplars(&mail_ctx),
                "expected edit exemplars excluded for {app}"
            );
        }

        // Compact rule names remain supported alongside spaced friendly names.
        for (exe, compact_match) in [
            ("emclient.exe", "emclient"),
            ("protonmail.exe", "protonmail"),
        ] {
            let app = crate::win32::context::friendly_app_name_from_exe(exe);
            let bundle = format!("win.{exe}");
            let mail_ctx = ctx(&app, &bundle, None);
            let compact_rule = rule("app-mail", WritingStyleScope::App, Some(compact_match));
            let compact_rules = [compact_rule];
            assert_eq!(
                resolve_writing_style_rule(&compact_rules, Some(&mail_ctx)).map(|r| r.id.as_str()),
                Some("app-mail"),
                "expected compact rule {compact_match} to match {exe}"
            );
        }

        // Negative lookalike and corporate browser URL-only routing stay Other.
        assert_eq!(
            classify_surface_scope(Some(&ctx("Tutorial", "win.tutorial.exe", None))),
            WritingStyleScope::Other
        );
        let mut corp_owa = ctx("Google Chrome", "win.chrome.exe", Some("https://portal.corp.example/owa"));
        corp_owa.url_hint_verified = true;
        assert_eq!(classify_surface_scope(Some(&corp_owa)), WritingStyleScope::Other);
    }
}
