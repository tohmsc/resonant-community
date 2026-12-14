use crate::api::mcp_http::{
    start_mcp_http_server_on, MCPHttpConfig, MCPHttpHandle, DEFAULT_MCP_HTTP_PORT,
};
use crate::api::mcp_oauth::{MCPAuthManager, MCPOAuthClientPublic};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use url::Url;

#[cfg(windows)]
use std::os::windows::process::CommandExt;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const TAILSCALE_HTTPS_PORT: &str = "8443";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RemoteMCPMode {
    #[serde(rename = "local")]
    Local,
    #[serde(rename = "cloudflare_quick")]
    CloudflareQuick,
    #[serde(rename = "cloudflare_named")]
    CloudflareNamed,
    #[serde(rename = "tailscale_funnel")]
    TailscaleFunnel,
    #[serde(rename = "tailscale_serve")]
    TailscaleServe,
}

impl RemoteMCPMode {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::CloudflareQuick => "cloudflare_quick",
            Self::CloudflareNamed => "cloudflare_named",
            Self::TailscaleFunnel => "tailscale_funnel",
            Self::TailscaleServe => "tailscale_serve",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim() {
            "local" => Self::Local,
            "cloudflare_named" => Self::CloudflareNamed,
            "tailscale_funnel" => Self::TailscaleFunnel,
            "tailscale_serve" => Self::TailscaleServe,
            _ => Self::CloudflareQuick,
        }
    }

    pub fn is_tunnel(self) -> bool {
        self != Self::Local
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RemoteMCPTunnelState {
    #[serde(rename = "off")]
    Off,
    #[serde(rename = "starting")]
    Starting,
    #[serde(rename = "ready")]
    Ready,
    #[serde(rename = "error")]
    Error,
    #[serde(rename = "blocked_hipaa")]
    BlockedHipaa,
}

impl RemoteMCPTunnelState {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Starting => "starting",
            Self::Ready => "ready",
            Self::Error => "error",
            Self::BlockedHipaa => "blocked_hipaa",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RemoteMCPStatusDTO {
    pub enabled: bool,
    pub running: bool,
    pub port: Option<u16>,
    pub local_url: String,
    pub mode: String,
    pub tunnel_state: String,
    pub tunnel_detail: Option<String>,
    pub public_url: Option<String>,
    pub active_url: String,
    pub secret_path_enabled: bool,
    pub secret_path_url: Option<String>,
    pub bearer_token: String,
    pub pairing_code: String,
    pub custom_public_url: String,
    pub has_cloudflare_tunnel_token: bool,
    pub cloudflared_installed: bool,
    pub tailscale_installed: bool,
    pub tailscale_running: bool,
    pub tailscale_dns_name: Option<String>,
    pub hipaa_blocked: bool,
    pub oauth_clients: Vec<MCPOAuthClientPublic>,
    pub claude_cli_command: String,
    pub codex_cli_command: String,
    pub http_json_config: String,
}

#[derive(Debug, Clone)]
pub struct RemoteMCPSyncConfig {
    pub dot_resonant_dir: PathBuf,
    pub db_path: PathBuf,
    pub archive_dir: PathBuf,
    pub enabled: bool,
    pub mode: RemoteMCPMode,
    pub custom_public_url: String,
    pub cloudflare_tunnel_token: Option<String>,
    pub secret_path_enabled: bool,
    pub hipaa_mode: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NormalizedPublicUrl {
    pub origin: String,
    pub mcp_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DesiredTunnelSpec {
    mode: RemoteMCPMode,
    local_port: u16,
    custom_public_url: String,
    token_digest: String,
}

#[derive(Debug, Clone)]
struct TunnelRuntimeSnapshot {
    mode: RemoteMCPMode,
    state: RemoteMCPTunnelState,
    detail: Option<String>,
    public_url: Option<String>,
    public_origin: Option<String>,
    hipaa_blocked: bool,
    active_spec: Option<DesiredTunnelSpec>,
}

impl Default for TunnelRuntimeSnapshot {
    fn default() -> Self {
        Self {
            mode: RemoteMCPMode::CloudflareQuick,
            state: RemoteMCPTunnelState::Off,
            detail: None,
            public_url: None,
            public_origin: None,
            hipaa_blocked: false,
            active_spec: None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailscaleStatusInfo {
    pub installed: bool,
    pub running: bool,
    pub dns_name: Option<String>,
}

struct ActiveTunnelProcess {
    mode: RemoteMCPMode,
    child: Option<Child>,
    tailscale_bin: Option<PathBuf>,
}

pub struct RemoteMCPManager {
    pub auth: Arc<MCPAuthManager>,
    tokio_rt: tokio::runtime::Handle,
    http_handle: Mutex<Option<MCPHttpHandle>>,
    process: Mutex<Option<ActiveTunnelProcess>>,
    runtime: RwLock<TunnelRuntimeSnapshot>,
    generation: AtomicU64,
    on_changed: RwLock<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl Drop for RemoteMCPManager {
    fn drop(&mut self) {
        self.stop_tunnel_sync();
        if let Ok(mut guard) = self.http_handle.lock() {
            *guard = None;
        }
    }
}

impl RemoteMCPManager {
    pub fn new(dot_resonant_dir: &Path, tokio_rt: tokio::runtime::Handle) -> anyhow::Result<Self> {
        let auth = Arc::new(MCPAuthManager::new(dot_resonant_dir)?);
        Ok(Self {
            auth,
            tokio_rt,
            http_handle: Mutex::new(None),
            process: Mutex::new(None),
            runtime: RwLock::new(TunnelRuntimeSnapshot::default()),
            generation: AtomicU64::new(1),
            on_changed: RwLock::new(None),
        })
    }

    pub fn set_on_changed(&self, cb: Arc<dyn Fn() + Send + Sync>) {
        if let Ok(mut g) = self.on_changed.write() {
            *g = Some(cb);
        }
    }

    fn emit_changed(&self) {
        if let Ok(g) = self.on_changed.read() {
            if let Some(ref cb) = *g {
                cb();
            }
        }
    }

    pub fn sync(self: &Arc<Self>, cfg: RemoteMCPSyncConfig) {
        if !cfg.enabled {
            self.generation.fetch_add(1, Ordering::SeqCst);
            self.stop_tunnel_sync();
            if let Ok(mut guard) = self.http_handle.lock() {
                *guard = None;
            }
            if let Ok(mut rt) = self.runtime.write() {
                *rt = TunnelRuntimeSnapshot {
                    mode: cfg.mode,
                    state: RemoteMCPTunnelState::Off,
                    detail: None,
                    public_url: None,
                    public_origin: None,
                    hipaa_blocked: false,
                    active_spec: None,
                };
            }
            return;
        }

        let bound_port = match self.ensure_http_started(&cfg) {
            Ok(port) => port,
            Err(err) => {
                self.generation.fetch_add(1, Ordering::SeqCst);
                self.stop_tunnel_sync();
                if let Ok(mut rt) = self.runtime.write() {
                    rt.mode = cfg.mode;
                    rt.state = RemoteMCPTunnelState::Error;
                    rt.detail = Some(format!("Failed to start local MCP HTTP server: {err}"));
                    rt.public_url = None;
                    rt.public_origin = None;
                    rt.hipaa_blocked = false;
                    rt.active_spec = None;
                }
                return;
            }
        };

        if cfg.mode == RemoteMCPMode::Local {
            self.generation.fetch_add(1, Ordering::SeqCst);
            self.stop_tunnel_sync();
            let trimmed_custom = cfg.custom_public_url.trim();
            if trimmed_custom.is_empty() {
                self.set_http_public_origin(None);
                if let Ok(mut rt) = self.runtime.write() {
                    rt.mode = cfg.mode;
                    rt.state = RemoteMCPTunnelState::Off;
                    rt.detail = Some("Local Streamable HTTP server running on 127.0.0.1.".to_string());
                    rt.public_url = None;
                    rt.public_origin = None;
                    rt.hipaa_blocked = false;
                    rt.active_spec = None;
                }
            } else {
                match normalize_public_mcp_url(trimmed_custom) {
                    Ok(norm) => {
                        self.set_http_public_origin(Some(norm.origin.clone()));
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Ready;
                            rt.detail = Some("Using custom public HTTPS URL.".to_string());
                            rt.public_url = Some(norm.mcp_url);
                            rt.public_origin = Some(norm.origin);
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                    }
                    Err(msg) => {
                        self.set_http_public_origin(None);
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Error;
                            rt.detail = Some(msg);
                            rt.public_url = None;
                            rt.public_origin = None;
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                    }
                }
            }
            return;
        }

        if cfg.hipaa_mode {
            self.generation.fetch_add(1, Ordering::SeqCst);
            self.stop_tunnel_sync();
            self.set_http_public_origin(None);
            if let Ok(mut rt) = self.runtime.write() {
                rt.mode = cfg.mode;
                rt.state = RemoteMCPTunnelState::BlockedHipaa;
                rt.detail = Some(
                    "Remote tunnels are blocked while HIPAA Mode is enabled. Local HTTP MCP remains active on 127.0.0.1."
                        .to_string(),
                );
                rt.public_url = None;
                rt.public_origin = None;
                rt.hipaa_blocked = true;
                rt.active_spec = None;
            }
            return;
        }

        let token_digest = cfg
            .cloudflare_tunnel_token
            .as_deref()
            .map(|t| hex::encode(Sha256::digest(t.as_bytes())))
            .unwrap_or_default();
        let desired = DesiredTunnelSpec {
            mode: cfg.mode,
            local_port: bound_port,
            custom_public_url: cfg.custom_public_url.trim().to_string(),
            token_digest,
        };

        let already_healthy = {
            let rt_matches = self
                .runtime
                .read()
                .ok()
                .is_some_and(|rt| {
                    rt.active_spec.as_ref() == Some(&desired)
                        && matches!(
                            rt.state,
                            RemoteMCPTunnelState::Ready | RemoteMCPTunnelState::Starting
                        )
                });
            rt_matches && self.is_tunnel_process_alive(cfg.mode)
        };
        if already_healthy {
            return;
        }

        let epoch = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        self.stop_tunnel_sync();
        self.set_http_public_origin(None);

        if let Ok(mut rt) = self.runtime.write() {
            rt.mode = cfg.mode;
            rt.state = RemoteMCPTunnelState::Starting;
            rt.detail = Some("Starting tunnel…".to_string());
            rt.public_url = None;
            rt.public_origin = None;
            rt.hipaa_blocked = false;
            rt.active_spec = Some(desired.clone());
        }

        let this = Arc::clone(self);
        let cf_token = cfg.cloudflare_tunnel_token.clone();
        self.tokio_rt.spawn(async move {
            this.start_tunnel_async(epoch, desired, cf_token).await;
        });
    }

    fn ensure_http_started(self: &Arc<Self>, cfg: &RemoteMCPSyncConfig) -> anyhow::Result<u16> {
        let mut guard = self
            .http_handle
            .lock()
            .map_err(|_| anyhow::anyhow!("MCP HTTP mutex poisoned"))?;
        if let Some(ref handle) = *guard {
            handle.set_hipaa_mode(cfg.hipaa_mode);
            handle.set_secret_path_enabled(cfg.secret_path_enabled);
            return Ok(handle.port);
        }

        let weak = Arc::downgrade(self);
        let on_clients_changed: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
            if let Some(mgr) = weak.upgrade() {
                mgr.emit_changed();
            }
        });
        let http_cfg = MCPHttpConfig {
            dot_resonant_dir: cfg.dot_resonant_dir.clone(),
            db_path: cfg.db_path.clone(),
            archive_dir: cfg.archive_dir.clone(),
            hipaa_mode: cfg.hipaa_mode,
            secret_path_enabled: cfg.secret_path_enabled,
            public_origin: None,
            port: DEFAULT_MCP_HTTP_PORT,
            auth: Arc::clone(&self.auth),
            on_clients_changed,
        };
        let handle = start_mcp_http_server_on(http_cfg, &self.tokio_rt)?;
        let port = handle.port;
        *guard = Some(handle);
        Ok(port)
    }

    fn set_http_public_origin(&self, origin: Option<String>) {
        if let Ok(guard) = self.http_handle.lock() {
            if let Some(ref handle) = *guard {
                handle.set_public_origin(origin);
            }
        }
    }

    fn is_tunnel_process_alive(&self, mode: RemoteMCPMode) -> bool {
        let Ok(mut guard) = self.process.lock() else {
            return false;
        };
        let Some(ref mut active) = *guard else {
            return false;
        };
        if active.mode != mode {
            return false;
        }
        match active.child {
            Some(ref mut child) => matches!(child.try_wait(), Ok(None)),
            None => matches!(mode, RemoteMCPMode::TailscaleFunnel | RemoteMCPMode::TailscaleServe),
        }
    }

    fn stop_tunnel_sync(&self) {
        let prev = self.process.lock().ok().and_then(|mut g| g.take());
        let Some(mut active) = prev else {
            return;
        };
        if let Some(ref mut child) = active.child {
            let _ = child.kill();
            let _ = child.wait();
        }
        if matches!(
            active.mode,
            RemoteMCPMode::TailscaleFunnel | RemoteMCPMode::TailscaleServe
        ) {
            if let Some(ts_bin) = active.tailscale_bin {
                let sub = if active.mode == RemoteMCPMode::TailscaleFunnel {
                    "funnel"
                } else {
                    "serve"
                };
                let mut cmd = hidden_command(&ts_bin);
                cmd.args([sub, "--https=8443", "off"]);
                let _ = cmd.output();
            }
        }
    }

    async fn start_tunnel_async(
        self: Arc<Self>,
        epoch: u64,
        spec: DesiredTunnelSpec,
        cf_token: Option<String>,
    ) {
        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }
        match spec.mode {
            RemoteMCPMode::Local => {}
            RemoteMCPMode::CloudflareQuick => {
                self.start_cloudflare_quick(epoch, spec.local_port).await;
            }
            RemoteMCPMode::CloudflareNamed => {
                self.start_cloudflare_named(epoch, &spec.custom_public_url, cf_token)
                    .await;
            }
            RemoteMCPMode::TailscaleFunnel | RemoteMCPMode::TailscaleServe => {
                self.start_tailscale(epoch, spec.mode, spec.local_port)
                    .await;
            }
        }
    }

    async fn start_cloudflare_quick(self: Arc<Self>, epoch: u64, local_port: u16) {
        let Some(bin) = detect_cloudflared() else {
            self.fail_tunnel(
                epoch,
                "cloudflared is not installed. Install with winget install Cloudflare.cloudflared and retry.",
            );
            return;
        };

        let mut cmd = hidden_command(&bin);
        cmd.args([
            "tunnel",
            "--no-autoupdate",
            "--url",
            &format!("http://127.0.0.1:{local_port}"),
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                self.fail_tunnel(epoch, &format!("Could not launch cloudflared: {err}"));
                return;
            }
        };

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        if !self.store_active_process(
            epoch,
            ActiveTunnelProcess {
                mode: RemoteMCPMode::CloudflareQuick,
                child: Some(child),
                tailscale_bin: None,
            },
        ) {
            return;
        }

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        for pipe in [stdout.map(|s| Box::new(BufReader::new(s)) as Box<dyn BufRead + Send>), stderr.map(|s| Box::new(BufReader::new(s)) as Box<dyn BufRead + Send>)] {
            if let Some(reader) = pipe {
                let tx_clone = tx.clone();
                std::thread::spawn(move || {
                    for line in reader.lines().map_while(Result::ok) {
                        let _ = tx_clone.send(line);
                    }
                });
            }
        }
        drop(tx);

        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            if self.generation.load(Ordering::SeqCst) != epoch {
                return;
            }
            match tokio::time::timeout_at(deadline, rx.recv()).await {
                Ok(Some(line)) => {
                    if let Some(origin) = extract_trycloudflare_url(&line) {
                        let mcp_url = format!("{origin}/mcp");
                        self.mark_tunnel_ready(
                            epoch,
                            origin,
                            mcp_url,
                            "Cloudflare Quick Tunnel connected.",
                        );
                        self.spawn_child_exit_watcher(epoch);
                        return;
                    }
                }
                Ok(None) => {
                    self.fail_tunnel(epoch, "cloudflared exited before providing a tunnel URL.");
                    return;
                }
                Err(_) => {
                    self.fail_tunnel(
                        epoch,
                        "Timed out waiting for Cloudflare Quick Tunnel URL. Check your network connection.",
                    );
                    return;
                }
            }
        }
    }

    async fn start_cloudflare_named(
        self: Arc<Self>,
        epoch: u64,
        custom_url: &str,
        cf_token: Option<String>,
    ) {
        let Some(bin) = detect_cloudflared() else {
            self.fail_tunnel(
                epoch,
                "cloudflared is not installed. Install with winget install Cloudflare.cloudflared and retry.",
            );
            return;
        };
        let norm = match normalize_public_mcp_url(custom_url) {
            Ok(n) => n,
            Err(msg) => {
                self.fail_tunnel(epoch, &msg);
                return;
            }
        };
        let Some(token) = cf_token.map(|t| t.trim().to_string()).filter(|t| !t.is_empty()) else {
            self.fail_tunnel(epoch, "Enter your Cloudflare Tunnel token.");
            return;
        };

        let mut cmd = hidden_command(&bin);
        // Never pass the tunnel token on argv where process lists can inspect it.
        cmd.args(["tunnel", "--no-autoupdate", "run"])
            .env("TUNNEL_TOKEN", token)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                self.fail_tunnel(epoch, &format!("Could not launch cloudflared: {err}"));
                return;
            }
        };

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        if !self.store_active_process(
            epoch,
            ActiveTunnelProcess {
                mode: RemoteMCPMode::CloudflareNamed,
                child: Some(child),
                tailscale_bin: None,
            },
        ) {
            return;
        }

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        for pipe in [stdout.map(|s| Box::new(BufReader::new(s)) as Box<dyn BufRead + Send>), stderr.map(|s| Box::new(BufReader::new(s)) as Box<dyn BufRead + Send>)] {
            if let Some(reader) = pipe {
                let tx_clone = tx.clone();
                std::thread::spawn(move || {
                    for line in reader.lines().map_while(Result::ok) {
                        let _ = tx_clone.send(line);
                    }
                });
            }
        }
        drop(tx);

        let start = Instant::now();
        let healthy_delay = tokio::time::sleep(Duration::from_millis(2500));
        tokio::pin!(healthy_delay);

        loop {
            if self.generation.load(Ordering::SeqCst) != epoch {
                return;
            }
            tokio::select! {
                _ = &mut healthy_delay => {
                    if self.is_tunnel_process_alive(RemoteMCPMode::CloudflareNamed) {
                        self.mark_tunnel_ready(epoch, norm.origin, norm.mcp_url, "Cloudflare Named Tunnel connected.");
                        self.spawn_child_exit_watcher(epoch);
                    } else {
                        self.fail_tunnel(epoch, "cloudflared named tunnel stopped unexpectedly.");
                    }
                    return;
                }
                msg = rx.recv() => {
                    match msg {
                        Some(line) => {
                            if line.contains("Registered tunnel connection") || line.contains("Connection ") && line.contains("registered") {
                                self.mark_tunnel_ready(epoch, norm.origin, norm.mcp_url, "Cloudflare Named Tunnel connected.");
                                self.spawn_child_exit_watcher(epoch);
                                return;
                            }
                        }
                        None => {
                            if start.elapsed() < Duration::from_secs(10) {
                                self.fail_tunnel(epoch, "cloudflared exited before connecting. Verify your tunnel token and hostname.");
                                return;
                            }
                        }
                    }
                }
            }
        }
    }

    async fn start_tailscale(self: Arc<Self>, epoch: u64, mode: RemoteMCPMode, local_port: u16) {
        let Some(bin) = detect_tailscale() else {
            self.fail_tunnel(
                epoch,
                "Tailscale is not installed. Install Tailscale and sign in to your tailnet.",
            );
            return;
        };

        let bin_clone = bin.clone();
        let ts_status = tokio::task::spawn_blocking(move || query_tailscale_status(&bin_clone))
            .await
            .unwrap_or(TailscaleStatusInfo {
                installed: true,
                running: false,
                dns_name: None,
            });
        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }
        if !ts_status.running {
            self.fail_tunnel(epoch, "Tailscale is installed but not connected to a tailnet.");
            return;
        }
        let Some(dns_name) = ts_status.dns_name else {
            self.fail_tunnel(
                epoch,
                "Tailscale MagicDNS is disabled. Enable MagicDNS and HTTPS certificates in your Tailscale admin console.",
            );
            return;
        };

        let subcommand = if mode == RemoteMCPMode::TailscaleFunnel {
            "funnel"
        } else {
            "serve"
        };
        let target_arg = format!("http://127.0.0.1:{local_port}");
        let bin_exec = bin.clone();
        let res = tokio::task::spawn_blocking(move || {
            let mut cmd = hidden_command(&bin_exec);
            cmd.args([
                subcommand,
                "--bg",
                &format!("--https={TAILSCALE_HTTPS_PORT}"),
                &target_arg,
            ]);
            cmd.output()
        })
        .await;

        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }

        match res {
            Ok(Ok(out)) if out.status.success() => {
                if !self.store_active_process(
                    epoch,
                    ActiveTunnelProcess {
                        mode,
                        child: None,
                        tailscale_bin: Some(bin),
                    },
                ) {
                    return;
                }
                let origin = format!("https://{dns_name}:{TAILSCALE_HTTPS_PORT}");
                let mcp_url = format!("{origin}/mcp");
                let detail = if mode == RemoteMCPMode::TailscaleFunnel {
                    "Tailscale Funnel active (public HTTPS)."
                } else {
                    "Tailscale Serve active (tailnet HTTPS only)."
                };
                self.mark_tunnel_ready(epoch, origin, mcp_url, detail);
            }
            Ok(Ok(out)) => {
                let err_txt = String::from_utf8_lossy(&out.stderr).trim().to_string();
                let msg = if err_txt.is_empty() {
                    format!("tailscale {subcommand} exited with status {}", out.status)
                } else {
                    err_txt
                };
                self.fail_tunnel(epoch, &msg);
            }
            Ok(Err(err)) => {
                self.fail_tunnel(epoch, &format!("Failed to run tailscale {subcommand}: {err}"));
            }
            Err(err) => {
                self.fail_tunnel(epoch, &format!("Tailscale task failed: {err}"));
            }
        }
    }

    fn store_active_process(&self, epoch: u64, mut active: ActiveTunnelProcess) -> bool {
        if self.generation.load(Ordering::SeqCst) != epoch {
            if let Some(ref mut c) = active.child {
                let _ = c.kill();
                let _ = c.wait();
            }
            return false;
        }
        if let Ok(mut guard) = self.process.lock() {
            *guard = Some(active);
            true
        } else {
            false
        }
    }

    pub fn shutdown(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.stop_tunnel_sync();
        if let Ok(mut guard) = self.http_handle.lock() {
            *guard = None;
        }
    }

    fn spawn_child_exit_watcher(self: Arc<Self>, epoch: u64) {
        let weak = Arc::downgrade(&self);
        self.tokio_rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(2)).await;
                let Some(this) = weak.upgrade() else {
                    return;
                };
                if this.generation.load(Ordering::SeqCst) != epoch {
                    return;
                }
                let exited = {
                    let Ok(mut guard) = this.process.lock() else {
                        return;
                    };
                    match guard.as_mut().and_then(|p| p.child.as_mut()) {
                        Some(child) => !matches!(child.try_wait(), Ok(None)),
                        None => false,
                    }
                };
                if exited {
                    this.fail_tunnel(epoch, "Tunnel process exited unexpectedly.");
                    return;
                }
            }
        });
    }

    fn mark_tunnel_ready(&self, epoch: u64, origin: String, mcp_url: String, detail: &str) {
        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }
        self.set_http_public_origin(Some(origin.clone()));
        if let Ok(mut rt) = self.runtime.write() {
            rt.state = RemoteMCPTunnelState::Ready;
            rt.detail = Some(detail.to_string());
            rt.public_origin = Some(origin);
            rt.public_url = Some(mcp_url);
            rt.hipaa_blocked = false;
        }
        self.emit_changed();
    }

    fn fail_tunnel(&self, epoch: u64, message: &str) {
        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }
        self.stop_tunnel_sync();
        self.set_http_public_origin(None);
        if let Ok(mut rt) = self.runtime.write() {
            rt.state = RemoteMCPTunnelState::Error;
            rt.detail = Some(message.to_string());
            rt.public_origin = None;
            rt.public_url = None;
            rt.active_spec = None;
        }
        self.emit_changed();
    }

    pub fn status_dto(
        &self,
        enabled: bool,
        mode: RemoteMCPMode,
        custom_public_url: &str,
        secret_path_enabled: bool,
        has_cloudflare_tunnel_token: bool,
        hipaa_mode: bool,
    ) -> RemoteMCPStatusDTO {
        let port = self.http_handle.lock().ok().and_then(|g| g.as_ref().map(|h| h.port));
        let running = port.is_some();
        let display_port = port.unwrap_or(DEFAULT_MCP_HTTP_PORT);
        let local_url = format!("http://127.0.0.1:{display_port}/mcp");

        let rt = self
            .runtime
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();

        let effective_hipaa_blocked = enabled && mode.is_tunnel() && (hipaa_mode || rt.hipaa_blocked);
        let tunnel_state = if !enabled {
            RemoteMCPTunnelState::Off
        } else if effective_hipaa_blocked {
            RemoteMCPTunnelState::BlockedHipaa
        } else {
            rt.state
        };

        let public_url = if enabled && !effective_hipaa_blocked {
            rt.public_url.clone()
        } else {
            None
        };
        let active_url = public_url.clone().unwrap_or_else(|| local_url.clone());

        let bearer_token = self.auth.bearer_token();
        let pairing_code = self.auth.pairing_code();
        let secret_path_url = if enabled && secret_path_enabled {
            Some(format!("{active_url}/t/{bearer_token}"))
        } else {
            None
        };

        let cloudflared_installed = detect_cloudflared().is_some();
        let ts_info = detect_tailscale()
            .map(|b| query_tailscale_status(&b))
            .unwrap_or(TailscaleStatusInfo {
                installed: false,
                running: false,
                dns_name: None,
            });

        let (claude_cli_command, codex_cli_command, http_json_config) =
            build_remote_snippets(&active_url, &bearer_token);

        RemoteMCPStatusDTO {
            enabled,
            running,
            port,
            local_url,
            mode: mode.as_wire().to_string(),
            tunnel_state: tunnel_state.as_wire().to_string(),
            tunnel_detail: rt.detail,
            public_url,
            active_url,
            secret_path_enabled,
            secret_path_url,
            bearer_token,
            pairing_code,
            custom_public_url: custom_public_url.trim().to_string(),
            has_cloudflare_tunnel_token,
            cloudflared_installed,
            tailscale_installed: ts_info.installed,
            tailscale_running: ts_info.running,
            tailscale_dns_name: ts_info.dns_name,
            hipaa_blocked: effective_hipaa_blocked,
            oauth_clients: self.auth.oauth_clients_public(),
            claude_cli_command,
            codex_cli_command,
            http_json_config,
        }
    }
}

pub fn build_remote_snippets(active_url: &str, bearer_token: &str) -> (String, String, String) {
    let claude = format!("claude mcp add --transport http resonant {active_url}");
    let codex = format!("codex mcp add resonant --url {active_url}");
    let json_cfg = serde_json::to_string_pretty(&json!({
        "mcpServers": {
            "resonant": {
                "type": "http",
                "url": active_url,
                "headers": {
                    "Authorization": format!("Bearer {bearer_token}")
                }
            }
        }
    }))
    .unwrap_or_default();
    (claude, codex, json_cfg)
}

pub fn normalize_public_mcp_url(raw: &str) -> Result<NormalizedPublicUrl, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("Public HTTPS URL is required.".to_string());
    }
    let parsed = Url::parse(trimmed).map_err(|_| "Enter a valid HTTPS URL.".to_string())?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("Public URL must not contain embedded credentials.".to_string());
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("Public URL must not include query parameters or fragments.".to_string());
    }
    let Some(host) = parsed.host_str() else {
        return Err("Public URL must include a host.".to_string());
    };
    let is_local = matches!(host, "localhost" | "127.0.0.1");
    let scheme = parsed.scheme();
    if !(scheme == "https" || (is_local && scheme == "http")) {
        return Err("Public URL must use https:// (or http://localhost for testing).".to_string());
    }

    let mut origin = format!("{scheme}://{host}");
    if let Some(port) = parsed.port() {
        origin.push_str(&format!(":{port}"));
    }
    let clean_path = parsed.path().trim_end_matches('/');
    let mcp_url = if clean_path.is_empty() {
        format!("{origin}/mcp")
    } else if clean_path.ends_with("/mcp") {
        format!("{origin}{clean_path}")
    } else {
        format!("{origin}{clean_path}/mcp")
    };

    Ok(NormalizedPublicUrl { origin, mcp_url })
}

pub fn extract_trycloudflare_url(line: &str) -> Option<String> {
    let marker = "https://";
    let mut rest = line;
    while let Some(idx) = rest.find(marker) {
        let candidate_start = &rest[idx..];
        let token: String = candidate_start
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, ':' | '/' | '.' | '-'))
            .collect();
        if let Ok(parsed) = Url::parse(&token) {
            if parsed.scheme() == "https" {
                if let Some(host) = parsed.host_str() {
                    let lower = host.to_ascii_lowercase();
                    if lower.ends_with(".trycloudflare.com") && lower.len() > ".trycloudflare.com".len() {
                        return Some(format!("https://{lower}"));
                    }
                }
            }
        }
        rest = &candidate_start[marker.len()..];
    }
    None
}

pub fn parse_tailscale_status_json(raw: &str) -> TailscaleStatusInfo {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: None,
        };
    };
    let backend_state = val
        .get("BackendState")
        .and_then(Value::as_str)
        .unwrap_or("");
    let running = backend_state == "Running";
    let dns_name = val
        .get("Self")
        .and_then(|s| s.get("DNSName"))
        .and_then(Value::as_str)
        .map(|s| s.trim().trim_end_matches('.').to_string())
        .filter(|s| !s.is_empty());

    TailscaleStatusInfo {
        installed: true,
        running,
        dns_name,
    }
}

fn query_tailscale_status(bin: &Path) -> TailscaleStatusInfo {
    let mut cmd = hidden_command(bin);
    cmd.args(["status", "--json"]);
    let Ok(out) = cmd.output() else {
        return TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: None,
        };
    };
    if !out.status.success() {
        return TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: None,
        };
    }
    let raw = String::from_utf8_lossy(&out.stdout);
    parse_tailscale_status_json(&raw)
}

fn hidden_command(bin: &Path) -> Command {
    let mut cmd = Command::new(bin);
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

pub fn detect_cloudflared() -> Option<PathBuf> {
    find_binary(
        &["cloudflared.exe", "cloudflared"],
        &[
            r"%ProgramFiles%\cloudflared\cloudflared.exe",
            r"%ProgramFiles(x86)%\cloudflared\cloudflared.exe",
            r"%LOCALAPPDATA%\Microsoft\WinGet\Links\cloudflared.exe",
            r"%USERPROFILE%\scoop\shims\cloudflared.exe",
        ],
    )
}

pub fn detect_tailscale() -> Option<PathBuf> {
    find_binary(
        &["tailscale.exe", "tailscale"],
        &[
            r"%ProgramFiles%\Tailscale\tailscale.exe",
            r"%ProgramFiles(x86)%\Tailscale\tailscale.exe",
            r"%LOCALAPPDATA%\Microsoft\WinGet\Links\tailscale.exe",
            r"%USERPROFILE%\scoop\shims\tailscale.exe",
        ],
    )
}

fn find_binary(names: &[&str], fallback_templates: &[&str]) -> Option<PathBuf> {
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            for name in names {
                let candidate = dir.join(name);
                if candidate.is_file() {
                    return Some(candidate);
                }
            }
        }
    }
    for tmpl in fallback_templates {
        let expanded = expand_win_env(tmpl);
        if expanded.is_file() {
            return Some(expanded);
        }
    }
    None
}

fn expand_win_env(raw: &str) -> PathBuf {
    let mut out = raw.to_string();
    for var in ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA", "USERPROFILE"] {
        if let Ok(val) = std::env::var(var) {
            out = out.replace(&format!("%{var}%"), &val);
        }
    }
    PathBuf::from(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_trycloudflare_url_and_normalizes_custom_urls() {
        let log_line =
            "2026-12-10T08:00:00Z INF +---------------------------------------------+ https://bright-meadow-42.trycloudflare.com  |";
        assert_eq!(
            extract_trycloudflare_url(log_line).as_deref(),
            Some("https://bright-meadow-42.trycloudflare.com")
        );
        assert_eq!(
            extract_trycloudflare_url("https://evil.example.com/fake.trycloudflare.com"),
            None
        );

        let n1 = normalize_public_mcp_url("https://voice.example.com/").unwrap();
        assert_eq!(n1.origin, "https://voice.example.com");
        assert_eq!(n1.mcp_url, "https://voice.example.com/mcp");

        let n2 = normalize_public_mcp_url("https://voice.example.com:8443/mcp").unwrap();
        assert_eq!(n2.origin, "https://voice.example.com:8443");
        assert_eq!(n2.mcp_url, "https://voice.example.com:8443/mcp");

        assert!(normalize_public_mcp_url("http://remote.example.com").is_err());
        assert!(normalize_public_mcp_url("https://user:pass@example.com").is_err());
    }

    #[test]
    fn parses_tailscale_status_json_and_blocks_tunnels_under_hipaa() {
        let ts = parse_tailscale_status_json(
            r#"{"BackendState":"Running","Self":{"DNSName":"workstation.tail1234.ts.net."}}"#,
        );
        assert!(ts.running);
        assert_eq!(ts.dns_name.as_deref(), Some("workstation.tail1234.ts.net"));

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let mgr = Arc::new(RemoteMCPManager::new(dir.path(), rt.handle().clone()).unwrap());
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            enabled: true,
            mode: RemoteMCPMode::CloudflareQuick,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: true,
        });
        let dto = mgr.status_dto(
            true,
            RemoteMCPMode::CloudflareQuick,
            "",
            false,
            false,
            true,
        );
        assert!(dto.running);
        assert!(dto.hipaa_blocked);
        assert_eq!(dto.tunnel_state, "blocked_hipaa");
        assert!(dto.public_url.is_none());

        mgr.shutdown();
        let after = mgr.status_dto(
            false,
            RemoteMCPMode::CloudflareQuick,
            "",
            false,
            false,
            true,
        );
        assert!(!after.running);
    }
}
