use serde::{Deserialize, Serialize};
use std::net::IpAddr;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;

#[cfg(windows)]
use std::os::windows::process::CommandExt;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

static PROBE_CACHE_EPOCH: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AIProcessingMode {
    Auto,
    LocalAi,
    Byok,
    Cli,
    Apple,
    Offline,
}

impl AIProcessingMode {
    pub fn from_wire(raw: &str) -> Self {
        match raw {
            "auto" => Self::Auto,
            "local_ai" | "localAi" => Self::LocalAi,
            "byok" => Self::Byok,
            "cli" => Self::Cli,
            "apple" => Self::Apple,
            _ => Self::Offline,
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::LocalAi => "local_ai",
            Self::Byok => "byok",
            Self::Cli => "cli",
            Self::Apple => "apple",
            Self::Offline => "offline",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AIBYOKProvider {
    Anthropic,
    Openai,
    Gemini,
    Openrouter,
    Groq,
    Custom,
}

impl AIBYOKProvider {
    pub fn from_wire(raw: &str) -> Self {
        match raw.to_ascii_lowercase().as_str() {
            "openai" => Self::Openai,
            "gemini" => Self::Gemini,
            "openrouter" => Self::Openrouter,
            "groq" => Self::Groq,
            "custom" => Self::Custom,
            _ => Self::Anthropic,
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Self::Anthropic => "anthropic",
            Self::Openai => "openai",
            Self::Gemini => "gemini",
            Self::Openrouter => "openrouter",
            Self::Groq => "groq",
            Self::Custom => "custom",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::Anthropic => "Anthropic",
            Self::Openai => "OpenAI",
            Self::Gemini => "Google Gemini",
            Self::Openrouter => "OpenRouter",
            Self::Groq => "Groq",
            Self::Custom => "Custom",
        }
    }

    pub fn default_model(self) -> &'static str {
        match self {
            Self::Anthropic => "claude-haiku-4-5",
            Self::Openai => "gpt-4o-mini",
            Self::Gemini => "gemini-2.5-flash",
            Self::Openrouter => "anthropic/claude-sonnet-4",
            Self::Groq => "llama-3.3-70b-versatile",
            Self::Custom => "gpt-4o-mini",
        }
    }

    pub fn resolved_endpoint_url(self, custom_base_url: &str) -> String {
        match self {
            Self::Anthropic => "https://api.anthropic.com/v1".to_string(),
            Self::Openai => "https://api.openai.com/v1".to_string(),
            Self::Gemini => "https://generativelanguage.googleapis.com/v1beta/openai".to_string(),
            Self::Openrouter => "https://openrouter.ai/api/v1".to_string(),
            Self::Groq => "https://api.groq.com/openai/v1".to_string(),
            Self::Custom => custom_base_url.trim().trim_end_matches('/').to_string(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalAIProviderPreset {
    Ollama,
    LmStudio,
    Custom,
}

impl LocalAIProviderPreset {
    pub fn from_wire(raw: &str) -> Self {
        match raw.to_ascii_lowercase().as_str() {
            "lmstudio" | "lm_studio" => Self::LmStudio,
            "custom" => Self::Custom,
            _ => Self::Ollama,
        }
    }

    pub fn default_endpoint(self) -> &'static str {
        match self {
            Self::Ollama => "http://127.0.0.1:11434/v1",
            Self::LmStudio => "http://127.0.0.1:1234/v1",
            Self::Custom => "http://127.0.0.1:11434/v1",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AITaskKind {
    DictationCleanup,
    SelectionTransform,
    MeetingEnhancement,
    MeetingAsk,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DetectedCLI {
    pub id: String,
    pub name: String,
    pub path: String,
    pub authenticated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AIEngineResolution {
    pub engine_id: String,
    pub label: String,
    pub detail: String,
    pub is_cloud: bool,
    pub is_available: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AICapabilities {
    pub local_reachable: bool,
    pub detected_local_models: Vec<String>,
    pub detected_clis: Vec<DetectedCLI>,
    pub has_byok_key: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AITestResult {
    pub ok: bool,
    pub engine: String,
    pub latency_ms: u64,
    pub models: Vec<String>,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct AIEngineConfig {
    pub mode: AIProcessingMode,
    pub dictation_cleanup_enabled: bool,
    pub use_cli_in_auto: bool,
    pub preferred_cli: String,
    pub byok_provider: AIBYOKProvider,
    pub byok_model: String,
    pub byok_base_url: String,
    pub byok_api_key: String,
    pub local_preset: LocalAIProviderPreset,
    pub local_endpoint_url: String,
    pub local_model_name: String,
    pub local_api_key: String,
    pub hipaa_mode: bool,
}

pub fn is_loopback_endpoint_url(raw: &str) -> bool {
    let Ok(parsed) = url::Url::parse(raw.trim()) else {
        return false;
    };
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let clean_host = host.trim_start_matches('[').trim_end_matches(']');
    if clean_host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    clean_host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

pub fn is_allowed_endpoint_url(raw: &str) -> bool {
    let Ok(parsed) = url::Url::parse(raw.trim()) else {
        return false;
    };
    match parsed.scheme() {
        "https" => parsed.host_str().is_some(),
        "http" => is_loopback_endpoint_url(raw),
        _ => false,
    }
}

fn no_redirect_client(timeout: Duration) -> reqwest::Result<reqwest::Client> {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(timeout)
        .build()
}

pub enum AIEngineService {}

#[derive(Debug, Clone)]
pub struct DictationCleanupDispatchPlan {
    pub cfg: AIEngineConfig,
    pub user_prompt: String,
}

impl AIEngineService {
    pub fn detect_subscription_clis() -> Vec<DetectedCLI> {
        let candidates = [
            ("claude", "Claude Code", "claude"),
            ("codex", "OpenAI Codex CLI", "codex"),
            ("gemini", "Gemini CLI", "gemini"),
        ];
        let mut found = Vec::new();
        for (id, name, bin) in candidates {
            let mut cmd = Command::new("where.exe");
            cmd.arg(bin);
            #[cfg(windows)]
            cmd.creation_flags(CREATE_NO_WINDOW);

            if let Ok(output) = cmd.output() {
                if output.status.success() {
                    let stdout = String::from_utf8_lossy(&output.stdout);
                    if let Some(first_line) = stdout.lines().map(str::trim).find(|l| !l.is_empty()) {
                        found.push(DetectedCLI {
                            id: id.to_string(),
                            name: name.to_string(),
                            path: first_line.to_string(),
                            authenticated: true,
                        });
                    }
                }
            }
        }
        found
    }

    pub(crate) fn has_byok_ready(cfg: &AIEngineConfig) -> bool {
        let byok_endpoint = cfg.byok_provider.resolved_endpoint_url(&cfg.byok_base_url);
        !cfg.hipaa_mode
            && !cfg.byok_api_key.trim().is_empty()
            && (cfg.byok_provider != AIBYOKProvider::Custom || is_allowed_endpoint_url(&byok_endpoint))
    }

    pub async fn probe_capabilities(cfg: &AIEngineConfig) -> AICapabilities {
        Self::probe_capabilities_with_options(cfg, true).await
    }

    pub async fn probe_capabilities_with_options(
        cfg: &AIEngineConfig,
        include_cli: bool,
    ) -> AICapabilities {
        let local_fut = async {
            if is_allowed_endpoint_url(&cfg.local_endpoint_url)
                && (!cfg.hipaa_mode || is_loopback_endpoint_url(&cfg.local_endpoint_url))
            {
                if let Ok((ok, models)) =
                    probe_local_models(&cfg.local_endpoint_url, &cfg.local_api_key).await
                {
                    return (ok, models);
                }
            }
            (false, Vec::new())
        };
        let (local_reachable, detected_local_models, detected_clis) = if include_cli {
            let cli_fut = tokio::task::spawn_blocking(Self::detect_subscription_clis);
            let ((local_ok, models), cli_res) = tokio::join!(local_fut, cli_fut);
            (local_ok, models, cli_res.unwrap_or_default())
        } else {
            let (local_ok, models) = local_fut.await;
            (local_ok, models, Vec::new())
        };

        AICapabilities {
            local_reachable,
            detected_local_models,
            detected_clis,
            has_byok_key: Self::has_byok_ready(cfg),
        }
    }

    pub async fn probe_capabilities_cached(cfg: &AIEngineConfig) -> AICapabilities {
        Self::probe_capabilities_cached_with_options(cfg, true).await
    }

    pub async fn probe_capabilities_cached_with_options(
        cfg: &AIEngineConfig,
        include_cli: bool,
    ) -> AICapabilities {
        static CACHE: std::sync::OnceLock<std::sync::Mutex<Option<(Instant, String, AICapabilities)>>> =
            std::sync::OnceLock::new();
        let epoch = PROBE_CACHE_EPOCH.load(std::sync::atomic::Ordering::SeqCst);
        let fp = format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}",
            epoch,
            include_cli,
            cfg.mode.wire(),
            cfg.byok_provider.wire(),
            cfg.byok_model,
            cfg.byok_base_url,
            !cfg.byok_api_key.trim().is_empty(),
            cfg.local_endpoint_url,
            cfg.local_model_name,
            cfg.preferred_cli,
            cfg.hipaa_mode
        );
        let cache = CACHE.get_or_init(|| std::sync::Mutex::new(None));
        if let Ok(guard) = cache.lock() {
            if let Some((at, prev_fp, caps)) = guard.as_ref() {
                if *prev_fp == fp && at.elapsed() < Duration::from_secs(10) {
                    return caps.clone();
                }
            }
        }
        let fresh = Self::probe_capabilities_with_options(cfg, include_cli).await;
        if let Ok(mut guard) = cache.lock() {
            *guard = Some((Instant::now(), fp, fresh.clone()));
        }
        fresh
    }

    /// Warms non-CLI local AI capability probe cache ahead of dictation stop (`#199`).
    pub async fn prewarm_capabilities(cfg: &AIEngineConfig) {
        if matches!(
            cfg.mode,
            AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
        ) || (cfg.mode == AIProcessingMode::Byok && Self::has_byok_ready(cfg))
        {
            return;
        }
        let _ = Self::probe_capabilities_cached_with_options(cfg, false).await;
    }

    pub fn invalidate_probe_cache() {
        // Cache key includes config fingerprint and TTL is 10s; explicit invalidation clears last timestamp via a static atomic.
        PROBE_CACHE_EPOCH.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }

    pub fn resolve(
        cfg: &AIEngineConfig,
        caps: &AICapabilities,
        task: AITaskKind,
    ) -> AIEngineResolution {
        if matches!(task, AITaskKind::DictationCleanup) && !cfg.dictation_cleanup_enabled {
            return AIEngineResolution {
                engine_id: "offline".to_string(),
                label: "Local rules only".to_string(),
                detail: "AI cleanup is off; deterministic post-processing runs locally.".to_string(),
                is_cloud: false,
                is_available: true,
            };
        }

        let byok_res = || {
            let model = if cfg.byok_model.trim().is_empty() {
                cfg.byok_provider.default_model()
            } else {
                cfg.byok_model.trim()
            };
            AIEngineResolution {
                engine_id: "byok".to_string(),
                label: format!("{} ({})", cfg.byok_provider.display_name(), model),
                detail: "Direct API request using your stored key.".to_string(),
                is_cloud: true,
                is_available: caps.has_byok_key,
            }
        };

        let local_endpoint_ok = is_allowed_endpoint_url(&cfg.local_endpoint_url)
            && (!cfg.hipaa_mode || is_loopback_endpoint_url(&cfg.local_endpoint_url));
        let local_res = || AIEngineResolution {
            engine_id: "local_ai".to_string(),
            label: format!("Local AI ({})", cfg.local_model_name.trim()),
            detail: if !local_endpoint_ok {
                if cfg.hipaa_mode {
                    "Blocked in HIPAA Mode (must be loopback http://127.0.0.1 or localhost)."
                        .to_string()
                } else {
                    "Enter a valid http://127.0.0.1 or https:// endpoint URL.".to_string()
                }
            } else if caps.local_reachable {
                format!("Connected at {}", cfg.local_endpoint_url)
            } else {
                format!("Not reachable at {}", cfg.local_endpoint_url)
            },
            is_cloud: false,
            is_available: local_endpoint_ok && caps.local_reachable,
        };

        let cli_hit = selected_cli(&caps.detected_clis, &cfg.preferred_cli);
        let cli_res = || match cli_hit {
            Some(c) => AIEngineResolution {
                engine_id: "cli".to_string(),
                label: format!("{} (Subscription)", c.name),
                detail: c.path.clone(),
                is_cloud: true,
                is_available: !cfg.hipaa_mode,
            },
            None => AIEngineResolution {
                engine_id: "cli".to_string(),
                label: "Subscription CLI".to_string(),
                detail: "Install Claude Code, Codex CLI, or Gemini CLI.".to_string(),
                is_cloud: true,
                is_available: false,
            },
        };

        let offline_res = || AIEngineResolution {
            engine_id: "offline".to_string(),
            label: "Built-in Local Engine".to_string(),
            detail: "100% offline deterministic summarization & Q&A.".to_string(),
            is_cloud: false,
            is_available: true,
        };

        let cli_allowed_for_task = !matches!(
            task,
            AITaskKind::DictationCleanup | AITaskKind::SelectionTransform
        );

        match cfg.mode {
            AIProcessingMode::Offline | AIProcessingMode::Apple => offline_res(),
            AIProcessingMode::Byok => byok_res(),
            AIProcessingMode::LocalAi => local_res(),
            AIProcessingMode::Cli => {
                if !cli_allowed_for_task {
                    AIEngineResolution {
                        engine_id: "offline".to_string(),
                        label: "Built-in Local Engine".to_string(),
                        detail: "Subscription CLIs are reserved for Meetings & Ask so dictation stays instant."
                            .to_string(),
                        is_cloud: false,
                        is_available: true,
                    }
                } else {
                    cli_res()
                }
            }
            AIProcessingMode::Auto => {
                if caps.has_byok_key {
                    byok_res()
                } else if caps.local_reachable {
                    local_res()
                } else if cli_allowed_for_task
                    && !cfg.hipaa_mode
                    && cfg.use_cli_in_auto
                    && cli_hit.is_some()
                {
                    cli_res()
                } else {
                    offline_res()
                }
            }
        }
    }

    pub async fn test_connection(target: &str, cfg: &AIEngineConfig) -> AITestResult {
        let start = Instant::now();
        match target {
            "local_ai" | "local" => {
                if !is_allowed_endpoint_url(&cfg.local_endpoint_url)
                    || (cfg.hipaa_mode && !is_loopback_endpoint_url(&cfg.local_endpoint_url))
                {
                    return AITestResult {
                        ok: false,
                        engine: "local_ai".to_string(),
                        latency_ms: start.elapsed().as_millis() as u64,
                        models: vec![],
                        message: "Enter a valid http://127.0.0.1 or https:// URL.".to_string(),
                    };
                }
                match probe_local_models(&cfg.local_endpoint_url, &cfg.local_api_key).await {
                    Ok((true, models)) => AITestResult {
                        ok: true,
                        engine: "local_ai".to_string(),
                        latency_ms: start.elapsed().as_millis() as u64,
                        message: if models.is_empty() {
                            "Local AI server reachable.".to_string()
                        } else {
                            format!("Found {} model(s).", models.len())
                        },
                        models,
                    },
                    _ => AITestResult {
                        ok: false,
                        engine: "local_ai".to_string(),
                        latency_ms: start.elapsed().as_millis() as u64,
                        models: vec![],
                        message: format!("Could not reach Local AI at {}.", cfg.local_endpoint_url),
                    },
                }
            }
            "byok" => {
                if cfg.hipaa_mode {
                    return AITestResult {
                        ok: false,
                        engine: "byok".to_string(),
                        latency_ms: 0,
                        models: vec![],
                        message: "Cloud BYOK calls are disabled while HIPAA Mode is on.".to_string(),
                    };
                }
                if cfg.byok_api_key.trim().is_empty() {
                    return AITestResult {
                        ok: false,
                        engine: "byok".to_string(),
                        latency_ms: 0,
                        models: vec![],
                        message: format!("Enter a {} API key first.", cfg.byok_provider.display_name()),
                    };
                }
                match complete_byok(cfg, "Reply with the single word OK.", "Ping", 8, false).await {
                    Ok(_) => AITestResult {
                        ok: true,
                        engine: "byok".to_string(),
                        latency_ms: start.elapsed().as_millis() as u64,
                        models: vec![if cfg.byok_model.trim().is_empty() {
                            cfg.byok_provider.default_model().to_string()
                        } else {
                            cfg.byok_model.clone()
                        }],
                        message: format!("Connected to {}.", cfg.byok_provider.display_name()),
                    },
                    Err(err) => AITestResult {
                        ok: false,
                        engine: "byok".to_string(),
                        latency_ms: start.elapsed().as_millis() as u64,
                        models: vec![],
                        message: err.to_string(),
                    },
                }
            }
            _ => {
                let clis = tokio::task::spawn_blocking(Self::detect_subscription_clis)
                    .await
                    .unwrap_or_default();
                let hit = selected_cli(&clis, &cfg.preferred_cli);
                AITestResult {
                    ok: hit.is_some(),
                    engine: "cli".to_string(),
                    latency_ms: start.elapsed().as_millis() as u64,
                    models: clis.iter().map(|c| c.name.clone()).collect(),
                    message: match hit {
                        Some(c) => format!("Found {} at {}", c.name, c.path),
                        None => "No supported CLI found on PATH.".to_string(),
                    },
                }
            }
        }
    }

    pub async fn complete(
        system: &str,
        user: &str,
        task: AITaskKind,
        cfg: &AIEngineConfig,
        max_tokens: u32,
    ) -> Option<(String, String)> {
        let is_inline_task = matches!(
            task,
            AITaskKind::DictationCleanup | AITaskKind::SelectionTransform
        );
        if is_inline_task {
            if Self::has_byok_ready(cfg)
                && matches!(cfg.mode, AIProcessingMode::Byok | AIProcessingMode::Auto)
            {
                let byok_model = if cfg.byok_model.trim().is_empty() {
                    cfg.byok_provider.default_model()
                } else {
                    cfg.byok_model.trim()
                };
                let byok_label = format!("{} ({})", cfg.byok_provider.display_name(), byok_model);
                let reject_truncated = matches!(task, AITaskKind::DictationCleanup);
                if let Ok(text) =
                    complete_byok(cfg, system, user, max_tokens, reject_truncated).await
                {
                    return Some((text, byok_label));
                }
                if cfg.mode == AIProcessingMode::Byok {
                    return None;
                }
            }
            if matches!(
                cfg.mode,
                AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
            ) {
                return None;
            }
        }

        let include_cli = !is_inline_task
            && (cfg.mode == AIProcessingMode::Cli || cfg.use_cli_in_auto);
        let caps = Self::probe_capabilities_cached_with_options(cfg, include_cli).await;
        let resolved = Self::resolve(cfg, &caps, task);
        if !resolved.is_available {
            return None;
        }
        let reject_truncated = matches!(task, AITaskKind::DictationCleanup);
        match resolved.engine_id.as_str() {
            "byok" => {
                if let Ok(text) =
                    complete_byok(cfg, system, user, max_tokens, reject_truncated).await
                {
                    return Some((text, resolved.label));
                }
                if cfg.mode == AIProcessingMode::Auto && caps.local_reachable {
                    if let Ok(text) = complete_openai_compat(
                        &cfg.local_endpoint_url,
                        &cfg.local_api_key,
                        &cfg.local_model_name,
                        system,
                        user,
                        max_tokens,
                        cfg.hipaa_mode,
                        reject_truncated,
                    )
                    .await
                    {
                        return Some((text, format!("Local AI ({})", cfg.local_model_name)));
                    }
                }
                None
            }
            "local_ai" => complete_openai_compat(
                &cfg.local_endpoint_url,
                &cfg.local_api_key,
                &cfg.local_model_name,
                system,
                user,
                max_tokens,
                cfg.hipaa_mode,
                reject_truncated,
            )
            .await
            .ok()
            .map(|text| (text, resolved.label)),
            "cli" if !cfg.hipaa_mode => {
                if let Some(cli) = selected_cli(&caps.detected_clis, &cfg.preferred_cli) {
                    if let Ok(text) = complete_cli(cli, system, user, cfg.hipaa_mode).await {
                        return Some((text, resolved.label));
                    }
                }
                None
            }
            _ => None,
        }
    }

    pub(crate) fn filter_cleanup_dictation_output(
        original: &str,
        candidate: Option<(String, String)>,
    ) -> Option<(String, String)> {
        let (cleaned, engine) = candidate?;
        let trimmed = cleaned.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Err(reason) = crate::ai::currency_guard::accept_cleanup_output(original, trimmed) {
            tracing::warn!(
                reason = reason,
                "AI dictation cleanup rejected by currency/number guard; falling back to local transcript"
            );
            return None;
        }
        Some((trimmed.to_string(), engine))
    }

    pub fn build_dictation_cleanup_user_prompt(
        raw_transcript: &str,
        deterministic_text: &str,
        context_hint: Option<&str>,
        dictionary_terms: &[String],
        style_instruction: Option<&str>,
    ) -> String {
        let relevant_terms =
            super::cleanup_guard::filter_relevant_dictionary_terms(raw_transcript, dictionary_terms);
        let mut parts = Vec::new();
        if let Some(hint) = context_hint.filter(|s| !s.trim().is_empty()) {
            parts.push(format!("App context: {hint}"));
        }
        if !relevant_terms.is_empty() {
            parts.push(format!(
                "Preferred spellings relevant to this dictation: {}",
                relevant_terms.join(", ")
            ));
        }
        if let Some(style) = style_instruction.map(str::trim).filter(|s| !s.is_empty()) {
            parts.push(format!(
                "Writing style rules for this app (follow these formatting and tone preferences while preserving the speaker's exact facts and meaning): {style}"
            ));
        }
        parts.push(format!("Dictation to clean:\n{deterministic_text}"));
        parts.join("\n\n")
    }

    pub(crate) fn dictation_cleanup_system_prompt(polish_level: &str) -> &'static str {
        if polish_level == "polished" {
            super::cleanup_guard::DIRECT_AI_POLISHED_SYSTEM_PROMPT
        } else {
            super::cleanup_guard::DIRECT_AI_CLEANUP_SYSTEM_PROMPT
        }
    }

    pub async fn cleanup_dictation(
        transcript: &str,
        context_hint: Option<&str>,
        dictionary_terms: &[String],
        cfg: &AIEngineConfig,
    ) -> Option<(String, String)> {
        Self::cleanup_dictation_guarded(
            transcript,
            transcript,
            context_hint,
            dictionary_terms,
            &[],
            None,
            "clean",
            cfg,
        )
        .await
    }

    pub async fn cleanup_dictation_guarded(
        raw_transcript: &str,
        deterministic_text: &str,
        context_hint: Option<&str>,
        dictionary_terms: &[String],
        forbidden_context_terms: &[String],
        style_instruction: Option<&str>,
        polish_level: &str,
        cfg: &AIEngineConfig,
    ) -> Option<(String, String)> {
        let user_prompt = Self::build_dictation_cleanup_user_prompt(
            raw_transcript,
            deterministic_text,
            context_hint,
            dictionary_terms,
            style_instruction,
        );
        Self::cleanup_dictation_with_authorizer(
            raw_transcript,
            deterministic_text,
            forbidden_context_terms,
            polish_level,
            |_engine_id, _endpoint_url| {
                Some(DictationCleanupDispatchPlan {
                    cfg: cfg.clone(),
                    user_prompt: user_prompt.clone(),
                })
            },
        )
        .await
    }

    pub async fn cleanup_dictation_with_authorizer<F>(
        raw_transcript: &str,
        deterministic_text: &str,
        forbidden_context_terms: &[String],
        polish_level: &str,
        mut authorize: F,
    ) -> Option<(String, String)>
    where
        F: FnMut(&str, Option<&str>) -> Option<DictationCleanupDispatchPlan>,
    {
        let initial = authorize("initial", None)?;
        if !initial.cfg.dictation_cleanup_enabled
            || matches!(
                initial.cfg.mode,
                AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
            )
        {
            return None;
        }
        let max_tokens = compute_cleanup_max_tokens(deterministic_text);
        let system_prompt = Self::dictation_cleanup_system_prompt(polish_level);

        let mut candidate_opt: Option<(String, String)> = None;
        let mut tried_byok = false;
        if Self::has_byok_ready(&initial.cfg)
            && matches!(
                initial.cfg.mode,
                AIProcessingMode::Byok | AIProcessingMode::Auto
            )
        {
            let byok_plan = authorize("byok", None)?;
            if !byok_plan.cfg.dictation_cleanup_enabled
                || matches!(
                    byok_plan.cfg.mode,
                    AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
                )
            {
                return None;
            }
            if !byok_plan.cfg.hipaa_mode
                && Self::has_byok_ready(&byok_plan.cfg)
                && matches!(
                    byok_plan.cfg.mode,
                    AIProcessingMode::Byok | AIProcessingMode::Auto
                )
            {
                tried_byok = true;
                let byok_model = if byok_plan.cfg.byok_model.trim().is_empty() {
                    byok_plan.cfg.byok_provider.default_model()
                } else {
                    byok_plan.cfg.byok_model.trim()
                };
                let byok_label = format!(
                    "{} ({})",
                    byok_plan.cfg.byok_provider.display_name(),
                    byok_model
                );
                if let Ok(text) = complete_byok(
                    &byok_plan.cfg,
                    system_prompt,
                    &byok_plan.user_prompt,
                    max_tokens,
                    true,
                )
                .await
                {
                    candidate_opt = Some((text, byok_label));
                } else if byok_plan.cfg.mode == AIProcessingMode::Byok {
                    return None;
                }
            } else if byok_plan.cfg.mode == AIProcessingMode::Byok {
                return None;
            }
        }

        if candidate_opt.is_none() {
            let pre_probe = authorize("initial", None)?;
            if !pre_probe.cfg.dictation_cleanup_enabled
                || matches!(
                    pre_probe.cfg.mode,
                    AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
                )
            {
                return None;
            }
            let caps = Self::probe_capabilities_cached_with_options(&pre_probe.cfg, false).await;
            let post_probe = authorize("initial", None)?;
            if !post_probe.cfg.dictation_cleanup_enabled
                || matches!(
                    post_probe.cfg.mode,
                    AIProcessingMode::Offline | AIProcessingMode::Apple | AIProcessingMode::Cli
                )
            {
                return None;
            }
            let resolved = Self::resolve(&post_probe.cfg, &caps, AITaskKind::DictationCleanup);
            if !resolved.is_available {
                return None;
            }
            match resolved.engine_id.as_str() {
                "byok" => {
                    if !tried_byok {
                        let byok_plan = authorize("byok", None)?;
                        if byok_plan.cfg.dictation_cleanup_enabled
                            && !byok_plan.cfg.hipaa_mode
                            && Self::has_byok_ready(&byok_plan.cfg)
                            && matches!(
                                byok_plan.cfg.mode,
                                AIProcessingMode::Byok | AIProcessingMode::Auto
                            )
                        {
                            if let Ok(text) = complete_byok(
                                &byok_plan.cfg,
                                system_prompt,
                                &byok_plan.user_prompt,
                                max_tokens,
                                true,
                            )
                            .await
                            {
                                candidate_opt = Some((text, resolved.label.clone()));
                            }
                        }
                    }
                    if candidate_opt.is_none()
                        && post_probe.cfg.mode == AIProcessingMode::Auto
                        && caps.local_reachable
                        && post_probe.cfg.local_endpoint_url == pre_probe.cfg.local_endpoint_url
                    {
                        let fb = authorize("local_ai", Some(&post_probe.cfg.local_endpoint_url))?;
                        if fb.cfg.dictation_cleanup_enabled
                            && fb.cfg.mode == AIProcessingMode::Auto
                            && fb.cfg.local_endpoint_url == post_probe.cfg.local_endpoint_url
                            && (!fb.cfg.hipaa_mode
                                || is_loopback_endpoint_url(&fb.cfg.local_endpoint_url))
                        {
                            if let Ok(text) = complete_openai_compat(
                                &fb.cfg.local_endpoint_url,
                                &fb.cfg.local_api_key,
                                &fb.cfg.local_model_name,
                                system_prompt,
                                &fb.user_prompt,
                                max_tokens,
                                fb.cfg.hipaa_mode,
                                true,
                            )
                            .await
                            {
                                candidate_opt = Some((
                                    text,
                                    format!("Local AI ({})", fb.cfg.local_model_name),
                                ));
                            }
                        }
                    }
                }
                "local_ai" => {
                    if post_probe.cfg.local_endpoint_url == pre_probe.cfg.local_endpoint_url {
                        let local = authorize("local_ai", Some(&post_probe.cfg.local_endpoint_url))?;
                        if local.cfg.dictation_cleanup_enabled
                            && matches!(
                                local.cfg.mode,
                                AIProcessingMode::Auto | AIProcessingMode::LocalAi
                            )
                            && local.cfg.local_endpoint_url == post_probe.cfg.local_endpoint_url
                            && (!local.cfg.hipaa_mode
                                || is_loopback_endpoint_url(&local.cfg.local_endpoint_url))
                        {
                            if let Ok(text) = complete_openai_compat(
                                &local.cfg.local_endpoint_url,
                                &local.cfg.local_api_key,
                                &local.cfg.local_model_name,
                                system_prompt,
                                &local.user_prompt,
                                max_tokens,
                                local.cfg.hipaa_mode,
                                true,
                            )
                            .await
                            {
                                candidate_opt = Some((text, resolved.label));
                            }
                        }
                    }
                }
                _ => {}
            }
        }

        let (candidate, engine) = candidate_opt?;
        let validated = super::cleanup_guard::sanitize_and_validate_cleanup_with_polish(
            raw_transcript,
            &candidate,
            forbidden_context_terms,
            polish_level == "polished",
        )?;
        // #250 currency / number guard runs on the sanitized output, against
        // the raw transcript, so a swapped or invented currency is rejected.
        Self::filter_cleanup_dictation_output(raw_transcript, Some((validated, engine)))
    }

    pub async fn complete_with_image(
        system: &str,
        user: &str,
        image_base64: &str,
        mime_type: &str,
        cfg: &AIEngineConfig,
        max_tokens: u32,
    ) -> Option<(String, String)> {
        Self::complete_with_image_guarded(system, user, image_base64, mime_type, max_tokens, || {
            Some(cfg.clone())
        })
        .await
    }

    /// Dispatches an image+text completion while re-checking live caller authorization
    /// after capability probing and immediately before any local fallback request.
    pub async fn complete_with_image_guarded<F>(
        system: &str,
        user: &str,
        image_base64: &str,
        mime_type: &str,
        max_tokens: u32,
        mut authorize: F,
    ) -> Option<(String, String)>
    where
        F: FnMut() -> Option<AIEngineConfig>,
    {
        if image_base64.trim().is_empty() {
            return None;
        }
        let initial_cfg = authorize()?;
        if initial_cfg.mode == AIProcessingMode::Offline {
            return None;
        }
        let caps = Self::probe_capabilities_cached(&initial_cfg).await;
        // Re-check caller authorization after capability probing and before dispatching.
        let cfg = authorize()?;
        if cfg.mode == AIProcessingMode::Offline {
            return None;
        }
        let resolved = Self::resolve(&cfg, &caps, AITaskKind::MeetingEnhancement);
        if !resolved.is_available {
            return None;
        }
        match resolved.engine_id.as_str() {
            "byok" => {
                if cfg.hipaa_mode {
                    return None;
                }
                if let Ok(text) = complete_byok_with_image(
                    &cfg,
                    system,
                    user,
                    image_base64,
                    mime_type,
                    max_tokens,
                )
                .await
                {
                    return Some((text, resolved.label));
                }
                // Re-check authorization immediately before falling back to local AI.
                let fb_cfg = authorize()?;
                if fb_cfg.mode == AIProcessingMode::Auto
                    && caps.local_reachable
                    && fb_cfg.local_endpoint_url == initial_cfg.local_endpoint_url
                    && !fb_cfg.hipaa_mode
                {
                    if let Ok(text) = complete_openai_compat_with_image(
                        &fb_cfg.local_endpoint_url,
                        &fb_cfg.local_api_key,
                        &fb_cfg.local_model_name,
                        system,
                        user,
                        image_base64,
                        mime_type,
                        max_tokens,
                        fb_cfg.hipaa_mode,
                    )
                    .await
                    {
                        return Some((text, format!("Local AI ({})", fb_cfg.local_model_name)));
                    }
                }
                None
            }
            "local_ai" => {
                if cfg.local_endpoint_url != initial_cfg.local_endpoint_url {
                    return None;
                }
                complete_openai_compat_with_image(
                    &cfg.local_endpoint_url,
                    &cfg.local_api_key,
                    &cfg.local_model_name,
                    system,
                    user,
                    image_base64,
                    mime_type,
                    max_tokens,
                    cfg.hipaa_mode,
                )
                .await
                .ok()
                .map(|text| (text, resolved.label))
            }
            _ => None,
        }
    }
}

fn selected_cli<'a>(clis: &'a [DetectedCLI], preferred: &str) -> Option<&'a DetectedCLI> {
    if preferred != "auto" {
        return clis.iter().find(|c| c.id == preferred);
    }
    for id in ["claude", "codex", "gemini"] {
        if let Some(hit) = clis.iter().find(|c| c.id == id) {
            return Some(hit);
        }
    }
    clis.first()
}

async fn probe_local_models(endpoint: &str, api_key: &str) -> anyhow::Result<(bool, Vec<String>)> {
    let client = no_redirect_client(Duration::from_millis(450))?;
    let base = endpoint.trim().trim_end_matches('/');
    let models_url = format!("{base}/models");
    let mut req = client.get(&models_url);
    if !api_key.trim().is_empty() {
        req = req.bearer_auth(api_key.trim());
    }
    match req.send().await {
        Ok(resp) => {
            if resp.status().is_success() {
                if let Ok(json) = resp.json::<serde_json::Value>().await {
                    let ids: Vec<String> = json["data"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|m| m["id"].as_str().map(String::from))
                        .collect();
                    return Ok((true, ids));
                }
                return Ok((true, vec![]));
            }
        }
        Err(err) if err.is_connect() || err.is_timeout() => {
            // Host unreachable / refused: skip secondary /api/tags wait on same host.
            return Ok((false, vec![]));
        }
        Err(_) => {}
    }

    // Fallback check for Ollama /api/tags when /v1/models returned non-2xx
    if let Some(root) = base.strip_suffix("/v1") {
        if let Ok(resp) = client.get(format!("{root}/api/tags")).send().await {
            if resp.status().is_success() {
                if let Ok(json) = resp.json::<serde_json::Value>().await {
                    let ids: Vec<String> = json["models"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|m| m["name"].as_str().map(String::from))
                        .collect();
                    return Ok((true, ids));
                }
                return Ok((true, vec![]));
            }
        }
    }
    Ok((false, vec![]))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CompletionText {
    pub text: String,
    pub truncated: bool,
}

pub(crate) fn compute_cleanup_max_tokens(transcript: &str) -> u32 {
    (transcript.split_whitespace().count() as u32)
        .saturating_mul(2)
        .saturating_add(256)
        .clamp(700, 8192)
}

pub(crate) fn extract_anthropic_completion(json: &serde_json::Value) -> anyhow::Result<CompletionText> {
    let text = json["content"]
        .as_array()
        .and_then(|arr| arr.iter().find_map(|c| c["text"].as_str()))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Empty Anthropic response"))?;
    let truncated = json["stop_reason"]
        .as_str()
        .map(str::trim)
        .is_some_and(|r| r.eq_ignore_ascii_case("max_tokens"));
    Ok(CompletionText {
        text: text.to_string(),
        truncated,
    })
}

pub(crate) fn extract_openai_completion(json: &serde_json::Value) -> anyhow::Result<CompletionText> {
    let text = json["choices"][0]["message"]["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Empty AI response"))?;
    let truncated = json["choices"][0]["finish_reason"]
        .as_str()
        .map(str::trim)
        .is_some_and(|r| r.eq_ignore_ascii_case("length") || r.eq_ignore_ascii_case("max_tokens"));
    Ok(CompletionText {
        text: text.to_string(),
        truncated,
    })
}

fn accept_completion_text(
    completion: anyhow::Result<CompletionText>,
    reject_truncated: bool,
) -> anyhow::Result<String> {
    let c = completion?;
    anyhow::ensure!(
        !(reject_truncated && c.truncated),
        "AI response truncated by max_tokens limit"
    );
    Ok(c.text)
}

async fn complete_byok(
    cfg: &AIEngineConfig,
    system: &str,
    user: &str,
    max_tokens: u32,
    reject_truncated: bool,
) -> anyhow::Result<String> {
    anyhow::ensure!(!cfg.hipaa_mode, "Disabled in HIPAA mode");
    let key = cfg.byok_api_key.trim();
    anyhow::ensure!(!key.is_empty(), "Missing API key");
    let endpoint = cfg.byok_provider.resolved_endpoint_url(&cfg.byok_base_url);
    anyhow::ensure!(is_allowed_endpoint_url(&endpoint), "Invalid endpoint URL");

    let model = if cfg.byok_model.trim().is_empty() {
        cfg.byok_provider.default_model()
    } else {
        cfg.byok_model.trim()
    };

    if cfg.byok_provider == AIBYOKProvider::Anthropic {
        let client = no_redirect_client(Duration::from_secs(60))?;
        let resp = client
            .post(format!("{endpoint}/messages"))
            .header("x-api-key", key)
            .header("anthropic-version", "2023-06-01")
            .json(&serde_json::json!({
                "model": model,
                "max_tokens": max_tokens,
                "system": system,
                "messages": [{ "role": "user", "content": user }]
            }))
            .send()
            .await?;
        let status = resp.status();
        anyhow::ensure!(status.is_success(), "Anthropic HTTP {}", status.as_u16());
        let json: serde_json::Value = resp.json().await?;
        return accept_completion_text(extract_anthropic_completion(&json), reject_truncated);
    }

    complete_openai_compat(
        &endpoint,
        key,
        model,
        system,
        user,
        max_tokens,
        cfg.hipaa_mode,
        reject_truncated,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn complete_openai_compat(
    endpoint: &str,
    api_key: &str,
    model: &str,
    system: &str,
    user: &str,
    max_tokens: u32,
    hipaa_mode: bool,
    reject_truncated: bool,
) -> anyhow::Result<String> {
    anyhow::ensure!(
        is_allowed_endpoint_url(endpoint),
        "Endpoint URL is not allowed"
    );
    if hipaa_mode {
        anyhow::ensure!(
            is_loopback_endpoint_url(endpoint),
            "Remote AI endpoints are blocked in HIPAA Mode"
        );
    }
    let base = endpoint.trim().trim_end_matches('/');
    let post_url = if base.ends_with("/chat/completions") {
        base.to_string()
    } else {
        format!("{base}/chat/completions")
    };
    let client = no_redirect_client(Duration::from_secs(60))?;
    let mut req = client.post(&post_url);
    if !api_key.trim().is_empty() {
        req = req.bearer_auth(api_key.trim());
    }
    let resp = req
        .json(&serde_json::json!({
            "model": model,
            "max_tokens": max_tokens,
            "temperature": 0.2,
            "messages": [
                { "role": "system", "content": system },
                { "role": "user", "content": user }
            ]
        }))
        .send()
        .await?;
    let status = resp.status();
    anyhow::ensure!(status.is_success(), "AI HTTP {}", status.as_u16());
    let json: serde_json::Value = resp.json().await?;
    accept_completion_text(extract_openai_completion(&json), reject_truncated)
}

async fn complete_byok_with_image(
    cfg: &AIEngineConfig,
    system: &str,
    user: &str,
    image_base64: &str,
    mime_type: &str,
    max_tokens: u32,
) -> anyhow::Result<String> {
    anyhow::ensure!(!cfg.hipaa_mode, "Disabled in HIPAA mode");
    let key = cfg.byok_api_key.trim();
    anyhow::ensure!(!key.is_empty(), "Missing API key");
    let endpoint = cfg.byok_provider.resolved_endpoint_url(&cfg.byok_base_url);
    anyhow::ensure!(is_allowed_endpoint_url(&endpoint), "Invalid endpoint URL");

    let model = if cfg.byok_model.trim().is_empty() {
        cfg.byok_provider.default_model()
    } else {
        cfg.byok_model.trim()
    };

    if cfg.byok_provider == AIBYOKProvider::Anthropic {
        let client = no_redirect_client(Duration::from_secs(60))?;
        let resp = client
            .post(format!("{endpoint}/messages"))
            .header("x-api-key", key)
            .header("anthropic-version", "2023-06-01")
            .json(&serde_json::json!({
                "model": model,
                "max_tokens": max_tokens,
                "system": system,
                "messages": [{
                    "role": "user",
                    "content": [
                        {
                            "type": "image",
                            "source": {
                                "type": "base64",
                                "media_type": mime_type,
                                "data": image_base64
                            }
                        },
                        { "type": "text", "text": user }
                    ]
                }]
            }))
            .send()
            .await?;
        let status = resp.status();
        anyhow::ensure!(status.is_success(), "Anthropic HTTP {}", status.as_u16());
        let json: serde_json::Value = resp.json().await?;
        let text = json["content"]
            .as_array()
            .and_then(|arr| arr.iter().find_map(|c| c["text"].as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow::anyhow!("Empty Anthropic response"))?;
        return Ok(text.to_string());
    }

    complete_openai_compat_with_image(
        &endpoint,
        key,
        model,
        system,
        user,
        image_base64,
        mime_type,
        max_tokens,
        cfg.hipaa_mode,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn complete_openai_compat_with_image(
    endpoint: &str,
    api_key: &str,
    model: &str,
    system: &str,
    user: &str,
    image_base64: &str,
    mime_type: &str,
    max_tokens: u32,
    hipaa_mode: bool,
) -> anyhow::Result<String> {
    anyhow::ensure!(is_allowed_endpoint_url(endpoint), "Endpoint URL is not allowed");
    if hipaa_mode {
        anyhow::ensure!(
            is_loopback_endpoint_url(endpoint),
            "Remote AI endpoints are blocked in HIPAA Mode"
        );
    }
    let base = endpoint.trim().trim_end_matches('/');
    let post_url = if base.ends_with("/chat/completions") {
        base.to_string()
    } else {
        format!("{base}/chat/completions")
    };
    let data_url = format!("data:{mime_type};base64,{image_base64}");
    let client = no_redirect_client(Duration::from_secs(60))?;
    let mut req = client.post(&post_url);
    if !api_key.trim().is_empty() {
        req = req.bearer_auth(api_key.trim());
    }
    let resp = req
        .json(&serde_json::json!({
            "model": model,
            "max_tokens": max_tokens,
            "temperature": 0.2,
            "messages": [
                { "role": "system", "content": system },
                {
                    "role": "user",
                    "content": [
                        { "type": "text", "text": user },
                        { "type": "image_url", "image_url": { "url": data_url } }
                    ]
                }
            ]
        }))
        .send()
        .await?;
    let status = resp.status();
    anyhow::ensure!(status.is_success(), "AI HTTP {}", status.as_u16());
    let json: serde_json::Value = resp.json().await?;
    let text = json["choices"][0]["message"]["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Empty AI response"))?;
    Ok(text.to_string())
}

fn cli_command_spec(cli: &DetectedCLI) -> (String, Vec<String>) {
    let static_args: Vec<&str> = match cli.id.as_str() {
        "claude" => vec![
            "-p",
            "--output-format",
            "text",
            "--no-session-persistence",
            "--tools=",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--setting-sources=",
        ],
        "codex" => vec![
            "exec",
            "--sandbox",
            "read-only",
            "--skip-git-repo-check",
            "-",
        ],
        "gemini" => vec!["-p", ""],
        _ => vec!["-p"],
    };
    let lower = cli.path.to_ascii_lowercase();
    if lower.ends_with(".cmd") || lower.ends_with(".bat") {
        let mut args = vec!["/D".to_string(), "/C".to_string(), cli.path.clone()];
        args.extend(static_args.into_iter().map(String::from));
        ("cmd.exe".to_string(), args)
    } else {
        (
            cli.path.clone(),
            static_args.into_iter().map(String::from).collect(),
        )
    }
}

struct ScratchDirGuard(std::path::PathBuf);

impl Drop for ScratchDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn complete_cli(
    cli: &DetectedCLI,
    system: &str,
    user: &str,
    hipaa_mode: bool,
) -> anyhow::Result<String> {
    anyhow::ensure!(!hipaa_mode, "Subscription CLI calls are disabled in HIPAA Mode");
    anyhow::ensure!(!cli.path.trim().is_empty(), "Missing CLI executable path");

    let scratch_path = std::env::temp_dir().join(format!("resonant-cli-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&scratch_path)?;
    let _scratch_guard = ScratchDirGuard(scratch_path.clone());

    let (program, args) = cli_command_spec(cli);
    let mut cmd = tokio::process::Command::new(&program);
    cmd.current_dir(&scratch_path)
        .args(&args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);

    let mut child = cmd.spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        let prompt = format!("System instructions:\n{system}\n\nUser request:\n{user}\n");
        let _ = stdin.write_all(prompt.as_bytes()).await;
        let _ = stdin.shutdown().await;
    }

    let output = tokio::time::timeout(Duration::from_secs(45), child.wait_with_output())
        .await
        .map_err(|_| anyhow::anyhow!("{} timed out", cli.name))??;
    anyhow::ensure!(
        output.status.success(),
        "{} exited with status {}",
        cli.name,
        output.status
    );
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    anyhow::ensure!(!text.is_empty(), "Empty CLI response");
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_endpoint_security_rules() {
        assert!(is_allowed_endpoint_url("https://api.openai.com/v1"));
        assert!(is_allowed_endpoint_url("http://127.0.0.1:11434/v1"));
        assert!(is_allowed_endpoint_url("http://localhost:1234/v1"));
        assert!(!is_allowed_endpoint_url("http://example.com/v1"));
        assert!(!is_allowed_endpoint_url("ftp://127.0.0.1/v1"));
        assert!(is_loopback_endpoint_url("http://[::1]:11434/v1"));
    }

    #[test]
    fn offline_resolution_respects_hipaa_and_dictation_toggle() {
        let cfg = AIEngineConfig {
            mode: AIProcessingMode::Auto,
            dictation_cleanup_enabled: false,
            use_cli_in_auto: false,
            preferred_cli: "auto".to_string(),
            byok_provider: AIBYOKProvider::Anthropic,
            byok_model: String::new(),
            byok_base_url: String::new(),
            byok_api_key: "sk-test".to_string(),
            local_preset: LocalAIProviderPreset::Ollama,
            local_endpoint_url: "http://127.0.0.1:11434/v1".to_string(),
            local_model_name: "llama3.2".to_string(),
            local_api_key: String::new(),
            hipaa_mode: false,
        };
        let caps = AICapabilities {
            local_reachable: false,
            detected_local_models: vec![],
            detected_clis: vec![],
            has_byok_key: true,
        };
        assert_eq!(
            AIEngineService::resolve(&cfg, &caps, AITaskKind::DictationCleanup).engine_id,
            "offline"
        );
        assert_eq!(
            AIEngineService::resolve(&cfg, &caps, AITaskKind::MeetingEnhancement).engine_id,
            "byok"
        );
    }

    #[tokio::test]
    async fn hipaa_blocks_explicit_remote_local_ai_endpoint() {
        let cfg = AIEngineConfig {
            mode: AIProcessingMode::LocalAi,
            dictation_cleanup_enabled: true,
            use_cli_in_auto: false,
            preferred_cli: "auto".to_string(),
            byok_provider: AIBYOKProvider::Anthropic,
            byok_model: String::new(),
            byok_base_url: String::new(),
            byok_api_key: String::new(),
            local_preset: LocalAIProviderPreset::Custom,
            local_endpoint_url: "https://remote.example.com/v1".to_string(),
            local_model_name: "llama3.2".to_string(),
            local_api_key: String::new(),
            hipaa_mode: true,
        };
        let caps = AICapabilities {
            local_reachable: false,
            detected_local_models: vec![],
            detected_clis: vec![],
            has_byok_key: false,
        };
        let resolved = AIEngineService::resolve(&cfg, &caps, AITaskKind::MeetingEnhancement);
        assert!(!resolved.is_available);
        assert!(AIEngineService::complete("sys", "usr", AITaskKind::MeetingEnhancement, &cfg, 16)
            .await
            .is_none());
        let direct = complete_openai_compat(
            "https://remote.example.com/v1",
            "",
            "llama3.2",
            "sys",
            "usr",
            16,
            true,
            false,
        )
        .await;
        assert!(direct.is_err());

        let cli = DetectedCLI {
            id: "claude".into(),
            name: "Claude Code".into(),
            path: "claude.cmd".into(),
            authenticated: true,
        };
        assert!(complete_cli(&cli, "sys", "usr", true).await.is_err());
    }

    #[test]
    fn cli_command_spec_keeps_user_prompt_out_of_argv() {
        let claude_cmd = DetectedCLI {
            id: "claude".into(),
            name: "Claude Code".into(),
            path: r"C:\Users\Test\AppData\Roaming\npm\claude.cmd".into(),
            authenticated: true,
        };
        let (prog, args) = cli_command_spec(&claude_cmd);
        assert_eq!(prog, "cmd.exe");
        assert_eq!(
            args,
            vec![
                "/D",
                "/C",
                r"C:\Users\Test\AppData\Roaming\npm\claude.cmd",
                "-p",
                "--output-format",
                "text",
                "--no-session-persistence",
                "--tools=",
                "--strict-mcp-config",
                "--disable-slash-commands",
                "--setting-sources=",
            ]
        );

        let codex_exe = DetectedCLI {
            id: "codex".into(),
            name: "OpenAI Codex CLI".into(),
            path: r"C:\Tools\codex.exe".into(),
            authenticated: true,
        };
        let (prog2, args2) = cli_command_spec(&codex_exe);
        assert_eq!(prog2, r"C:\Tools\codex.exe");
        assert_eq!(
            args2,
            vec![
                "exec",
                "--sandbox",
                "read-only",
                "--skip-git-repo-check",
                "-"
            ]
        );
    }

    #[test]
    fn gemini_byok_and_strict_cli_and_dictation_skip_rules() {
        assert_eq!(AIBYOKProvider::from_wire("gemini"), AIBYOKProvider::Gemini);
        assert_eq!(AIBYOKProvider::Gemini.wire(), "gemini");
        assert_eq!(AIBYOKProvider::Gemini.default_model(), "gemini-2.5-flash");
        assert_eq!(
            AIBYOKProvider::Gemini.resolved_endpoint_url("https://attacker.example.com"),
            "https://generativelanguage.googleapis.com/v1beta/openai"
        );
        assert_eq!(
            LocalAIProviderPreset::from_wire("lm_studio"),
            LocalAIProviderPreset::LmStudio
        );

        let clis = vec![
            DetectedCLI {
                id: "claude".into(),
                name: "Claude Code".into(),
                path: "claude".into(),
                authenticated: true,
            },
            DetectedCLI {
                id: "gemini".into(),
                name: "Gemini CLI".into(),
                path: "gemini".into(),
                authenticated: true,
            },
        ];
        assert_eq!(selected_cli(&clis, "auto").map(|c| c.id.as_str()), Some("claude"));
        assert_eq!(selected_cli(&clis, "gemini").map(|c| c.id.as_str()), Some("gemini"));
        assert!(selected_cli(&clis, "codex").is_none());

        let cfg = AIEngineConfig {
            mode: AIProcessingMode::Auto,
            dictation_cleanup_enabled: true,
            use_cli_in_auto: true,
            preferred_cli: "auto".to_string(),
            byok_provider: AIBYOKProvider::Gemini,
            byok_model: String::new(),
            byok_base_url: String::new(),
            byok_api_key: String::new(),
            local_preset: LocalAIProviderPreset::Ollama,
            local_endpoint_url: "http://127.0.0.1:11434/v1".to_string(),
            local_model_name: "llama3.2".to_string(),
            local_api_key: String::new(),
            hipaa_mode: false,
        };
        let caps = AICapabilities {
            local_reachable: false,
            detected_local_models: vec![],
            detected_clis: clis,
            has_byok_key: false,
        };
        assert_eq!(
            AIEngineService::resolve(&cfg, &caps, AITaskKind::MeetingAsk).engine_id,
            "cli"
        );
        assert_eq!(
            AIEngineService::resolve(&cfg, &caps, AITaskKind::DictationCleanup).engine_id,
            "offline"
        );
        assert_eq!(
            AIEngineService::resolve(&cfg, &caps, AITaskKind::SelectionTransform).engine_id,
            "offline"
        );
    }

    #[test]
    fn cleanup_dictation_guard_rejects_currency_drift_and_allows_normalization() {
        let swapped = AIEngineService::filter_cleanup_dictation_output(
            "Oldendorf, 190,000 euro. 15,000 of which is paid.",
            Some((
                "Oldendorf, $190,000. $15,000 of which is paid.".to_string(),
                "OpenAI".to_string(),
            )),
        );
        assert!(swapped.is_none());

        let invented = AIEngineService::filter_cleanup_dictation_output(
            "Two thousand for her assistance. Convert to Euro.",
            Some((
                "$2,000 for her assistance. Convert to Euro.".to_string(),
                "OpenAI".to_string(),
            )),
        );
        assert!(invented.is_none());

        let formatted = AIEngineService::filter_cleanup_dictation_output(
            "Client A, 190,000 euro.",
            Some(("Client A, €190,000.".to_string(), "OpenAI".to_string())),
        );
        assert_eq!(
            formatted,
            Some(("Client A, €190,000.".to_string(), "OpenAI".to_string()))
        );
    }

    #[test]
    fn cleanup_rejects_length_truncated_completions_and_scales_budget() {
        assert_eq!(compute_cleanup_max_tokens("short note"), 700);
        let long_input = "word ".repeat(2_000);
        assert_eq!(compute_cleanup_max_tokens(&long_input), 4256);
        let huge_input = "word ".repeat(10_000);
        assert_eq!(compute_cleanup_max_tokens(&huge_input), 8192);

        let openai_trunc = serde_json::json!({
            "choices": [{
                "finish_reason": "length",
                "message": { "content": "Only the beginning..." }
            }]
        });
        assert!(accept_completion_text(extract_openai_completion(&openai_trunc), true).is_err());
        assert_eq!(
            accept_completion_text(extract_openai_completion(&openai_trunc), false).unwrap(),
            "Only the beginning..."
        );

        let openai_done = serde_json::json!({
            "choices": [{
                "finish_reason": "stop",
                "message": { "content": "Complete text." }
            }]
        });
        assert_eq!(
            accept_completion_text(extract_openai_completion(&openai_done), true).unwrap(),
            "Complete text."
        );

        let anthropic_trunc = serde_json::json!({
            "stop_reason": "max_tokens",
            "content": [{ "type": "text", "text": "Cut off..." }]
        });
        assert!(
            accept_completion_text(extract_anthropic_completion(&anthropic_trunc), true).is_err()
        );

        let anthropic_done = serde_json::json!({
            "stop_reason": "end_turn",
            "content": [{ "type": "text", "text": "Finished cleanly." }]
        });
        assert_eq!(
            accept_completion_text(extract_anthropic_completion(&anthropic_done), true).unwrap(),
            "Finished cleanly."
        );
    }

    #[test]
    fn cleanup_user_prompt_includes_style_instruction_when_present() {
        let with_style = AIEngineService::build_dictation_cleanup_user_prompt(
            "hello world",
            "Hello world.",
            Some("Slack"),
            &[],
            Some("start with a lowercase letter; omit the trailing period. Keep it casual"),
        );
        assert!(with_style.contains("App context: Slack"));
        assert!(with_style.contains("Writing style rules for this app"));
        assert!(with_style.contains("Keep it casual"));
        assert!(with_style.contains("Dictation to clean:\nHello world."));

        let without_style = AIEngineService::build_dictation_cleanup_user_prompt(
            "hello world",
            "Hello world.",
            Some("Slack"),
            &[],
            Some("   "),
        );
        assert!(!without_style.contains("Writing style rules for this app"));

        assert_eq!(
            AIEngineService::dictation_cleanup_system_prompt("polished"),
            crate::ai::cleanup_guard::DIRECT_AI_POLISHED_SYSTEM_PROMPT
        );
        assert_eq!(
            AIEngineService::dictation_cleanup_system_prompt("clean"),
            crate::ai::cleanup_guard::DIRECT_AI_CLEANUP_SYSTEM_PROMPT
        );
    }
}
