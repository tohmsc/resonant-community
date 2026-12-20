use crate::api::mcp_http::{
    is_private_or_local_host, is_rfc1918_ipv4, start_mcp_http_server_on, MCPHttpConfig,
    MCPHttpHandle, DEFAULT_MCP_HTTP_PORT,
};
use crate::api::mcp_oauth::{MCPAuthManager, MCPOAuthClientPublic};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::io::{self, BufRead, BufReader, Read};
use std::net::{IpAddr, Ipv4Addr, UdpSocket};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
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
    #[serde(rename = "lan")]
    Lan,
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
            Self::Lan => "lan",
            Self::CloudflareQuick => "cloudflare_quick",
            Self::CloudflareNamed => "cloudflare_named",
            Self::TailscaleFunnel => "tailscale_funnel",
            Self::TailscaleServe => "tailscale_serve",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim() {
            "local" => Self::Local,
            "lan" => Self::Lan,
            "cloudflare_named" => Self::CloudflareNamed,
            "tailscale_funnel" => Self::TailscaleFunnel,
            "tailscale_serve" => Self::TailscaleServe,
            _ => Self::CloudflareQuick,
        }
    }

    pub fn is_tunnel(self) -> bool {
        !matches!(self, Self::Local | Self::Lan)
    }

    pub fn exposes_network(self) -> bool {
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
    pub lan_url: Option<String>,
    pub mode: String,
    pub tunnel_state: String,
    pub tunnel_detail: Option<String>,
    pub cleanup_warning: Option<String>,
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
    pub tailscale_ip: Option<String>,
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
    pub settings_path: Option<PathBuf>,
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
    pub tailscale_ip: Option<String>,
    pub profile_id: Option<String>,
}

struct ActiveTunnelProcess {
    child: Option<Child>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum TailscaleBindingOwnership {
    #[default]
    Verified,
    Uncertain,
}

impl TailscaleBindingOwnership {
    fn is_verified(&self) -> bool {
        matches!(self, Self::Verified)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct TailscaleBinding {
    subcommand: &'static str,
    https_port: &'static str,
    epoch: u64,
    local_port: u16,
    profile_id: String,
    ownership: TailscaleBindingOwnership,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct PersistedTailscaleRecord {
    subcommand: String,
    https_port: String,
    local_port: u16,
    profile_id: String,
    #[serde(default, skip_serializing_if = "TailscaleBindingOwnership::is_verified")]
    ownership: TailscaleBindingOwnership,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct PersistedTailscaleState {
    version: u32,
    records: Vec<PersistedTailscaleRecord>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    retired_ports: Vec<u16>,
}

enum LoadedTailscaleState {
    Missing,
    Loaded {
        bindings: Vec<TailscaleBinding>,
        retired_ports: Vec<u16>,
    },
    Corrupted {
        reason: String,
        recovered_ports: Vec<u16>,
    },
}

#[derive(Debug, Clone)]
pub struct CapturedCommandOutput {
    pub success: bool,
    pub status_desc: String,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

pub trait CommandRunner: Send + Sync {
    fn run(&self, bin: &Path, args: &[&str], timeout: Duration) -> io::Result<CapturedCommandOutput>;
}

struct RealCommandRunner;

impl CommandRunner for RealCommandRunner {
    fn run(&self, bin: &Path, args: &[&str], timeout: Duration) -> io::Result<CapturedCommandOutput> {
        run_command_with_timeout(bin, args, timeout)
    }
}

fn run_command_with_timeout(
    bin: &Path,
    args: &[&str],
    timeout: Duration,
) -> io::Result<CapturedCommandOutput> {
    let mut cmd = hidden_command(bin);
    cmd.args(args)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = cmd.spawn()?;
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let stdout_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut reader) = stdout_pipe {
            let _ = reader.read_to_end(&mut buf);
        }
        buf
    });
    let stderr_thread = std::thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut reader) = stderr_pipe {
            let _ = reader.read_to_end(&mut buf);
        }
        buf
    });
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait()? {
            Some(st) => break st,
            None if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = stdout_thread.join();
                let _ = stderr_thread.join();
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!("command `{}` timed out after {:?}", bin.display(), timeout),
                ));
            }
            None => std::thread::sleep(Duration::from_millis(15)),
        }
    };
    let stdout = stdout_thread.join().unwrap_or_default();
    let stderr = stderr_thread.join().unwrap_or_default();
    Ok(CapturedCommandOutput {
        success: status.success(),
        status_desc: format!("{status}"),
        stdout,
        stderr,
    })
}

fn serve_config_port_absent(
    root: &serde_json::Map<String, Value>,
    port_str: &str,
    port_suffix: &str,
) -> bool {
    if let Some(raw_tcp) = root.get("TCP").filter(|v| !v.is_null()) {
        let Some(tcp) = raw_tcp.as_object() else {
            return false;
        };
        if tcp.get(port_str).is_some_and(|v| !v.is_null()) {
            return false;
        }
    }
    if let Some(raw_web) = root.get("Web").filter(|v| !v.is_null()) {
        let Some(web) = raw_web.as_object() else {
            return false;
        };
        if web
            .iter()
            .any(|(k, v)| k.ends_with(port_suffix) && !v.is_null())
        {
            return false;
        }
    }
    if let Some(raw_allow_funnel) = root.get("AllowFunnel").filter(|v| !v.is_null()) {
        let Some(allow_funnel) = raw_allow_funnel.as_object() else {
            return false;
        };
        if allow_funnel
            .iter()
            .any(|(k, v)| k.ends_with(port_suffix) && v.as_bool() == Some(true))
        {
            return false;
        }
    }
    if let Some(raw_foreground) = root.get("Foreground").filter(|v| !v.is_null()) {
        let Some(foreground) = raw_foreground.as_object() else {
            return false;
        };
        for entry in foreground.values().filter(|v| !v.is_null()) {
            let Some(child) = entry.as_object() else {
                return false;
            };
            if !serve_config_port_absent(child, port_str, port_suffix) {
                return false;
            }
        }
    }
    true
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ServePortInspection {
    Absent,
    MatchesResonantOnly,
    UnrelatedOnly,
    Unverifiable(String),
}

struct LoopbackProxyTarget {
    port: u16,
    is_exact_root_http: bool,
}

fn parse_loopback_proxy_target(proxy_url: &str) -> Option<LoopbackProxyTarget> {
    let parsed = url::Url::parse(proxy_url.trim()).ok()?;
    let scheme = parsed.scheme();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let host = parsed.host_str()?.to_ascii_lowercase();
    if host != "127.0.0.1" && host != "localhost" && host != "[::1]" && host != "::1" {
        return None;
    }
    let port = parsed.port()?;
    if port == 0 {
        return None;
    }
    let is_exact_root_http = scheme == "http"
        && parsed.username().is_empty()
        && parsed.password().is_none()
        && (parsed.path().is_empty() || parsed.path() == "/")
        && parsed.query().is_none()
        && parsed.fragment().is_none();
    Some(LoopbackProxyTarget {
        port,
        is_exact_root_http,
    })
}

fn inspect_serve_handlers_for_port(
    root: &serde_json::Map<String, Value>,
    https_port: &str,
    port_suffix: &str,
    allowed_ports: &HashSet<u16>,
    matched_handlers: &mut usize,
    unrelated_handlers: &mut usize,
) -> Result<(), ServePortInspection> {
    if let Some(raw_tcp) = root.get("TCP").filter(|v| !v.is_null()) {
        let Some(tcp) = raw_tcp.as_object() else {
            return Err(ServePortInspection::Unverifiable("invalid TCP section".to_string()));
        };
        if let Some(tcp_entry) = tcp.get(https_port).filter(|v| !v.is_null()) {
            let Some(tcp_obj) = tcp_entry.as_object() else {
                return Err(ServePortInspection::Unverifiable("invalid TCP port entry".to_string()));
            };
            if let Some(raw_tcp_fwd) = tcp_obj.get("TCPForward").filter(|v| !v.is_null()) {
                let matches_resonant = raw_tcp_fwd.as_str().is_some_and(|s| {
                    s.trim()
                        .rsplit(':')
                        .next()
                        .and_then(|port_str| port_str.parse::<u16>().ok())
                        .is_some_and(|p| allowed_ports.contains(&p))
                });
                if matches_resonant {
                    *matched_handlers += 1;
                    *unrelated_handlers += 1;
                } else {
                    *unrelated_handlers += 1;
                }
            }
        }
    }
    if let Some(raw_web) = root.get("Web").filter(|v| !v.is_null()) {
        let Some(web) = raw_web.as_object() else {
            return Err(ServePortInspection::Unverifiable("invalid Web section".to_string()));
        };
        for (host, host_val) in web {
            if !host.ends_with(port_suffix) || host_val.is_null() {
                continue;
            }
            let Some(host_obj) = host_val.as_object() else {
                return Err(ServePortInspection::Unverifiable("invalid Web host entry".to_string()));
            };
            let Some(handlers) = host_obj.get("Handlers").and_then(Value::as_object) else {
                return Err(ServePortInspection::Unverifiable("missing Web Handlers object".to_string()));
            };
            for (path, handler_val) in handlers {
                let Some(handler_obj) = handler_val.as_object() else {
                    return Err(ServePortInspection::Unverifiable("invalid Web handler entry".to_string()));
                };
                if handler_obj.is_empty() {
                    continue;
                }
                if let Some(target) = handler_obj
                    .get("Proxy")
                    .and_then(Value::as_str)
                    .and_then(parse_loopback_proxy_target)
                {
                    if allowed_ports.contains(&target.port) {
                        if path == "/" && handler_obj.len() == 1 && target.is_exact_root_http {
                            *matched_handlers += 1;
                        } else {
                            *matched_handlers += 1;
                            *unrelated_handlers += 1;
                        }
                    } else {
                        *unrelated_handlers += 1;
                    }
                } else {
                    *unrelated_handlers += 1;
                }
            }
        }
    }
    if let Some(raw_fg) = root.get("Foreground").filter(|v| !v.is_null()) {
        let Some(fg) = raw_fg.as_object() else {
            return Err(ServePortInspection::Unverifiable("invalid Foreground section".to_string()));
        };
        for entry in fg.values().filter(|v| !v.is_null()) {
            let Some(child) = entry.as_object() else {
                return Err(ServePortInspection::Unverifiable("invalid Foreground entry".to_string()));
            };
            inspect_serve_handlers_for_port(
                child,
                https_port,
                port_suffix,
                allowed_ports,
                matched_handlers,
                unrelated_handlers,
            )?;
        }
    }
    Ok(())
}

fn inspect_tailscale_serve_port(
    runner: &dyn CommandRunner,
    bin: &Path,
    https_port: &str,
    allowed_ports: &HashSet<u16>,
) -> ServePortInspection {
    let Ok(out) = runner.run(bin, &["serve", "status", "--json"], Duration::from_secs(5)) else {
        return ServePortInspection::Unverifiable("failed to execute `tailscale serve status --json`".to_string());
    };
    if !out.success {
        return ServePortInspection::Unverifiable(format!(
            "`tailscale serve status --json` failed ({})",
            out.status_desc
        ));
    }
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(&out.stdout) else {
        return ServePortInspection::Unverifiable("invalid `tailscale serve status --json` output".to_string());
    };
    let port_suffix = format!(":{https_port}");
    if serve_config_port_absent(&root, https_port, &port_suffix) {
        return ServePortInspection::Absent;
    }
    let mut matched_handlers = 0usize;
    let mut unrelated_handlers = 0usize;
    match inspect_serve_handlers_for_port(
        &root,
        https_port,
        &port_suffix,
        allowed_ports,
        &mut matched_handlers,
        &mut unrelated_handlers,
    ) {
        Err(status) => status,
        Ok(()) if matched_handlers > 0 && unrelated_handlers == 0 => {
            ServePortInspection::MatchesResonantOnly
        }
        Ok(()) if matched_handlers == 0 && unrelated_handlers > 0 => {
            ServePortInspection::UnrelatedOnly
        }
        Ok(()) if matched_handlers > 0 && unrelated_handlers > 0 => {
            ServePortInspection::Unverifiable(
                "port 8443 has mixed Resonant and unrelated Tailscale handlers".to_string(),
            )
        }
        Ok(()) => ServePortInspection::Unverifiable(
            "port 8443 is active in Tailscale Serve without an inspectable Resonant handler".to_string(),
        ),
    }
}

fn tailscale_serve_status_port_absent(
    runner: &dyn CommandRunner,
    bin: &Path,
    https_port: &str,
) -> bool {
    matches!(
        inspect_tailscale_serve_port(runner, bin, https_port, &HashSet::new()),
        ServePortInspection::Absent
    )
}

fn tailscale_off_with_runner(
    runner: &dyn CommandRunner,
    bin: &Path,
    subcommand: &str,
    expected_profile_id: Option<&str>,
    verify_target_port: Option<u16>,
) -> Result<(), String> {
    if let Some(expected) = expected_profile_id {
        let status = query_tailscale_status_with(runner, bin, Duration::from_secs(5));
        if status.profile_id.as_deref() != Some(expected) {
            return Err(format!(
                "active Tailscale profile does not match originating profile `{expected}`"
            ));
        }
    }
    if let Some(target_port) = verify_target_port {
        let allowed = HashSet::from([target_port]);
        match inspect_tailscale_serve_port(runner, bin, TAILSCALE_HTTPS_PORT, &allowed) {
            ServePortInspection::Absent | ServePortInspection::UnrelatedOnly => {
                if let Some(expected) = expected_profile_id {
                    let status = query_tailscale_status_with(runner, bin, Duration::from_secs(5));
                    if status.profile_id.as_deref() != Some(expected) {
                        return Err(format!(
                            "active Tailscale profile changed before route absence could be confirmed for `{expected}`"
                        ));
                    }
                }
                return Ok(());
            }
            ServePortInspection::MatchesResonantOnly => {}
            ServePortInspection::Unverifiable(reason) => {
                return Err(format!(
                    "could not verify Tailscale port {TAILSCALE_HTTPS_PORT} forwarding target ({reason})"
                ));
            }
        }
    }
    let https_arg = format!("--https={TAILSCALE_HTTPS_PORT}");
    let out = runner
        .run(bin, &[subcommand, &https_arg, "off"], Duration::from_secs(5))
        .map_err(|err| format!("{err}"))?;
    if out.success {
        if let Some(expected) = expected_profile_id {
            let status = query_tailscale_status_with(runner, bin, Duration::from_secs(5));
            if status.profile_id.as_deref() != Some(expected) {
                return Err(format!(
                    "active Tailscale profile changed during cleanup of `{expected}`"
                ));
            }
        }
        return Ok(());
    }
    // Tailscale's CLI treats `funnel off` and `serve off` via the same handler removal path and
    // returns `handler does not exist` on the second call when already removed. Only accept non-zero
    // exit as clean if `serve status --json` explicitly confirms port 8443 has no active route on
    // the originating Tailscale profile.
    if tailscale_serve_status_port_absent(runner, bin, TAILSCALE_HTTPS_PORT) {
        if let Some(expected) = expected_profile_id {
            let status = query_tailscale_status_with(runner, bin, Duration::from_secs(5));
            if status.profile_id.as_deref() != Some(expected) {
                return Err(format!(
                    "active Tailscale profile changed before route absence could be confirmed for `{expected}`"
                ));
            }
        }
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
    let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let reason = if !stderr.is_empty() {
        stderr
    } else if !stdout.is_empty() {
        stdout
    } else {
        format!("exit status {}", out.status_desc)
    };
    Err(reason)
}

type LanIpDetector = Arc<dyn Fn() -> Option<String> + Send + Sync>;
type TailscaleDetector = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;

pub struct RemoteMCPManager {
    pub auth: Arc<MCPAuthManager>,
    tokio_rt: tokio::runtime::Handle,
    sync_lock: Mutex<()>,
    tailscale_op_lock: Arc<Mutex<()>>,
    state_file_path: PathBuf,
    state_file_lock: Arc<Mutex<()>>,
    http_handle: Mutex<Option<MCPHttpHandle>>,
    process: Mutex<Option<ActiveTunnelProcess>>,
    tailscale_binding: Arc<Mutex<Option<TailscaleBinding>>>,
    pending_tailscale_cleanups: Arc<Mutex<Vec<TailscaleBinding>>>,
    retired_forwarded_ports: Arc<Mutex<HashSet<u16>>>,
    unverified_retired_ports: Arc<Mutex<HashSet<u16>>>,
    tailscale_cleanup_error: Arc<RwLock<Option<String>>>,
    tailscale_state_unreadable: Arc<AtomicBool>,
    pending_sync_after_recovery: Mutex<Option<(u64, RemoteMCPSyncConfig)>>,
    runtime: RwLock<TunnelRuntimeSnapshot>,
    tailscale_cache: Arc<RwLock<(Option<Instant>, TailscaleStatusInfo)>>,
    tailscale_probe_in_flight: Arc<AtomicBool>,
    generation: Arc<AtomicU64>,
    on_changed: Arc<RwLock<Option<Arc<dyn Fn() + Send + Sync>>>>,
    runner: Arc<dyn CommandRunner>,
    lan_detector: LanIpDetector,
    tailscale_detector: TailscaleDetector,
    lan_poll_interval: Duration,
    preferred_http_port: u16,
    #[cfg(test)]
    before_tailscale_publish: Option<Arc<dyn Fn() + Send + Sync>>,
    #[cfg(test)]
    before_fail_tunnel_commit: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl Drop for RemoteMCPManager {
    fn drop(&mut self) {
        let _ = self.advance_generation_and_retire_tailscale_sync(None);
        self.kill_child_sync();
        self.stop_http_sync();
        Self::teardown_stale_tailscale_blocking(
            &self.tailscale_op_lock,
            &self.generation,
            &self.tailscale_binding,
            &self.pending_tailscale_cleanups,
            &self.retired_forwarded_ports,
            &self.unverified_retired_ports,
            &self.tailscale_cleanup_error,
            &self.tailscale_state_unreadable,
            &self.state_file_path,
            &self.state_file_lock,
            &self.tailscale_detector,
            &self.runner,
            None,
        );
    }
}

impl RemoteMCPManager {
    pub fn new(dot_resonant_dir: &Path, tokio_rt: tokio::runtime::Handle) -> anyhow::Result<Self> {
        Self::build(
            dot_resonant_dir,
            tokio_rt,
            Arc::new(RealCommandRunner),
            Arc::new(detect_primary_lan_ipv4),
            Arc::new(detect_tailscale),
            Duration::from_secs(3),
            DEFAULT_MCP_HTTP_PORT,
        )
    }

    #[cfg(test)]
    pub fn new_with_hooks(
        dot_resonant_dir: &Path,
        tokio_rt: tokio::runtime::Handle,
        runner: Arc<dyn CommandRunner>,
        lan_detector: LanIpDetector,
        tailscale_detector: TailscaleDetector,
        lan_poll_interval: Duration,
    ) -> anyhow::Result<Self> {
        Self::build(
            dot_resonant_dir,
            tokio_rt,
            runner,
            lan_detector,
            tailscale_detector,
            lan_poll_interval,
            0,
        )
    }

    fn build(
        dot_resonant_dir: &Path,
        tokio_rt: tokio::runtime::Handle,
        runner: Arc<dyn CommandRunner>,
        lan_detector: LanIpDetector,
        tailscale_detector: TailscaleDetector,
        lan_poll_interval: Duration,
        preferred_http_port: u16,
    ) -> anyhow::Result<Self> {
        let auth = Arc::new(MCPAuthManager::new(dot_resonant_dir)?);
        let state_file_path = dot_resonant_dir.join("mcp-tailscale-state.json");
        let (restored, restored_retired, unreadable, initial_cleanup_warning) =
            match load_persisted_tailscale_state(&state_file_path) {
                LoadedTailscaleState::Missing => (Vec::new(), Vec::new(), false, None),
                LoadedTailscaleState::Loaded {
                    bindings,
                    retired_ports,
                } => {
                    let warn = bindings.first().map(|first| {
                        format!(
                            "Previous Tailscale {} shutdown did not finish; forwarded port {} stays closed until cleanup succeeds.",
                            first.subcommand, first.local_port
                        )
                    });
                    (bindings, retired_ports, false, warn)
                }
                LoadedTailscaleState::Corrupted {
                    reason,
                    recovered_ports,
                } => (
                    Vec::new(),
                    recovered_ports,
                    true,
                    Some(format!(
                        "Saved Tailscale forwarding state is unreadable ({reason}); HTTP MCP startup is paused until Tailscale cleanup succeeds."
                    )),
                ),
            };
        let mut restored_ports = HashSet::new();
        for item in &restored {
            restored_ports.insert(item.local_port);
        }
        let unverified_retired: HashSet<u16> = restored_retired.into_iter().collect();
        restored_ports.extend(unverified_retired.iter().copied());
        Ok(Self {
            auth,
            tokio_rt,
            sync_lock: Mutex::new(()),
            tailscale_op_lock: Arc::new(Mutex::new(())),
            state_file_path,
            state_file_lock: Arc::new(Mutex::new(())),
            http_handle: Mutex::new(None),
            process: Mutex::new(None),
            tailscale_binding: Arc::new(Mutex::new(None)),
            pending_tailscale_cleanups: Arc::new(Mutex::new(restored)),
            retired_forwarded_ports: Arc::new(Mutex::new(restored_ports)),
            unverified_retired_ports: Arc::new(Mutex::new(unverified_retired)),
            tailscale_cleanup_error: Arc::new(RwLock::new(initial_cleanup_warning)),
            tailscale_state_unreadable: Arc::new(AtomicBool::new(unreadable)),
            pending_sync_after_recovery: Mutex::new(None),
            runtime: RwLock::new(TunnelRuntimeSnapshot::default()),
            tailscale_cache: Arc::new(RwLock::new((
                None,
                TailscaleStatusInfo {
                    installed: false,
                    running: false,
                    dns_name: None,
                    tailscale_ip: None,
                    profile_id: None,
                },
            ))),
            tailscale_probe_in_flight: Arc::new(AtomicBool::new(false)),
            generation: Arc::new(AtomicU64::new(1)),
            on_changed: Arc::new(RwLock::new(None)),
            runner,
            lan_detector,
            tailscale_detector,
            lan_poll_interval,
            preferred_http_port,
            #[cfg(test)]
            before_tailscale_publish: None,
            #[cfg(test)]
            before_fail_tunnel_commit: None,
        })
    }

    pub fn is_binding_all_interfaces(&self) -> bool {
        self.http_handle
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|h| h.bind_all_interfaces))
            .unwrap_or(false)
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

    fn stop_http_sync(&self) {
        let prev = self.http_handle.lock().ok().and_then(|mut g| g.take());
        if let Some(mut old_handle) = prev {
            let _ = old_handle.shutdown_and_wait(Duration::from_millis(500));
        }
    }

    fn kill_child_sync(&self) {
        let prev = self.process.lock().ok().and_then(|mut g| g.take());
        if let Some(mut active) = prev {
            if let Some(ref mut child) = active.child {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }

    fn push_unique_pending(list: &mut Vec<TailscaleBinding>, item: TailscaleBinding) {
        if let Some(existing) = list.iter_mut().find(|existing| {
            existing.epoch == item.epoch
                && existing.subcommand == item.subcommand
                && existing.https_port == item.https_port
                && existing.local_port == item.local_port
                && existing.profile_id == item.profile_id
        }) {
            if item.ownership == TailscaleBindingOwnership::Uncertain {
                existing.ownership = TailscaleBindingOwnership::Uncertain;
            }
        } else {
            list.push(item);
        }
    }

    fn enqueue_pending_cleanup(pending: &Mutex<Vec<TailscaleBinding>>, item: TailscaleBinding) {
        if let Ok(mut list) = pending.lock() {
            Self::push_unique_pending(&mut list, item);
        }
    }

    fn persist_tailscale_state_parts(
        state_file_path: &Path,
        state_file_lock: &Mutex<()>,
        state_unreadable: &AtomicBool,
        binding: &Mutex<Option<TailscaleBinding>>,
        pending: &Mutex<Vec<TailscaleBinding>>,
        unverified_retired_ports: &Mutex<HashSet<u16>>,
    ) -> Result<(), String> {
        if state_unreadable.load(Ordering::SeqCst) {
            return Err("Saved Tailscale forwarding state is unreadable; cleanup required first.".to_string());
        }
        let _file_guard = state_file_lock.lock().unwrap_or_else(|e| e.into_inner());
        let active_item = binding.lock().ok().and_then(|g| g.clone());
        let pending_items = pending.lock().ok().map(|p| p.clone()).unwrap_or_default();
        let mut records: Vec<PersistedTailscaleRecord> = Vec::new();
        for item in active_item.into_iter().chain(pending_items.into_iter()) {
            if item.local_port == 0 || item.profile_id.trim().is_empty() {
                continue;
            }
            let record = PersistedTailscaleRecord {
                subcommand: item.subcommand.to_string(),
                https_port: item.https_port.to_string(),
                local_port: item.local_port,
                profile_id: item.profile_id,
                ownership: item.ownership,
            };
            if let Some(existing) = records.iter_mut().find(|r| {
                r.subcommand == record.subcommand
                    && r.https_port == record.https_port
                    && r.local_port == record.local_port
                    && r.profile_id == record.profile_id
            }) {
                if record.ownership == TailscaleBindingOwnership::Uncertain {
                    existing.ownership = TailscaleBindingOwnership::Uncertain;
                }
            } else {
                records.push(record);
            }
        }
        let mut retired_ports: Vec<u16> = unverified_retired_ports
            .lock()
            .ok()
            .map(|s| s.iter().copied().filter(|&p| p > 0).collect())
            .unwrap_or_default();
        retired_ports.sort_unstable();
        retired_ports.dedup();
        if records.is_empty() && retired_ports.is_empty() {
            if state_file_path.exists() {
                std::fs::remove_file(state_file_path)
                    .map_err(|err| format!("Failed to remove Tailscale state file: {err}"))?;
            }
            return Ok(());
        }
        let payload = PersistedTailscaleState {
            version: 1,
            records,
            retired_ports,
        };
        let encoded = serde_json::to_vec_pretty(&payload)
            .map_err(|err| format!("Failed to serialize Tailscale state: {err}"))?;
        crate::paths::atomic_write(state_file_path, &encoded)
            .map_err(|err| format!("Failed to write Tailscale state file: {err}"))?;
        Ok(())
    }

    fn release_port_if_unused(
        retired_ports: &Mutex<HashSet<u16>>,
        unverified_retired_ports: &Mutex<HashSet<u16>>,
        binding: &Mutex<Option<TailscaleBinding>>,
        pending: &Mutex<Vec<TailscaleBinding>>,
        port: u16,
    ) {
        let locked_unverified = unverified_retired_ports
            .lock()
            .ok()
            .is_some_and(|u| u.contains(&port));
        let still_referenced = locked_unverified
            || binding
                .lock()
                .ok()
                .is_some_and(|g| g.as_ref().is_some_and(|b| b.local_port == port))
            || pending
                .lock()
                .ok()
                .is_some_and(|list| list.iter().any(|b| b.local_port == port));
        if !still_referenced {
            if let Ok(mut retired) = retired_ports.lock() {
                retired.remove(&port);
            }
        }
    }

    fn is_port_retired(&self, port: u16) -> bool {
        self.retired_forwarded_ports
            .lock()
            .ok()
            .is_some_and(|retired| retired.contains(&port))
    }

    fn stop_http_if_port_retired(&self) {
        let running_retired = self
            .http_handle
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|h| h.port))
            .is_some_and(|p| self.is_port_retired(p));
        if running_retired {
            self.stop_http_sync();
        }
    }

    fn retire_taken_tailscale_binding(
        &self,
        taken: Option<TailscaleBinding>,
        _next_mode: Option<RemoteMCPMode>,
    ) {
        if let Some(binding) = taken {
            if let Ok(mut retired) = self.retired_forwarded_ports.lock() {
                retired.insert(binding.local_port);
            }
            Self::enqueue_pending_cleanup(&self.pending_tailscale_cleanups, binding);
            let _ = Self::persist_tailscale_state_parts(
                &self.state_file_path,
                &self.state_file_lock,
                &self.tailscale_state_unreadable,
                &self.tailscale_binding,
                &self.pending_tailscale_cleanups,
                &self.unverified_retired_ports,
            );
        }
        self.stop_http_if_port_retired();
    }

    fn advance_generation_and_retire_tailscale_sync(
        &self,
        next_mode: Option<RemoteMCPMode>,
    ) -> u64 {
        let (next_epoch, taken) = {
            let mut g = self
                .tailscale_binding
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let next_epoch = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
            let taken = if g.as_ref().is_some_and(|cur| cur.epoch != next_epoch) {
                g.take()
            } else {
                None
            };
            (next_epoch, taken)
        };
        self.retire_taken_tailscale_binding(taken, next_mode);
        next_epoch
    }

    fn set_tailscale_cleanup_error(
        cleanup_error: &RwLock<Option<String>>,
        warning: Option<String>,
        allow_clear: bool,
    ) -> bool {
        cleanup_error
            .write()
            .ok()
            .map(|mut w| {
                if allow_clear || warning.is_some() {
                    let changed = *w != warning;
                    *w = warning;
                    changed
                } else {
                    false
                }
            })
            .unwrap_or(false)
    }

    fn emit_changed_from(cb_lock: &RwLock<Option<Arc<dyn Fn() + Send + Sync>>>) {
        if let Ok(g) = cb_lock.read() {
            if let Some(ref cb) = *g {
                cb();
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn teardown_stale_tailscale_blocking(
        op_lock: &Mutex<()>,
        generation: &AtomicU64,
        binding: &Mutex<Option<TailscaleBinding>>,
        pending: &Mutex<Vec<TailscaleBinding>>,
        retired_ports: &Mutex<HashSet<u16>>,
        unverified_retired_ports: &Mutex<HashSet<u16>>,
        cleanup_error: &RwLock<Option<String>>,
        state_unreadable: &AtomicBool,
        state_file_path: &Path,
        state_file_lock: &Mutex<()>,
        tailscale_detector: &TailscaleDetector,
        runner: &Arc<dyn CommandRunner>,
        on_changed: Option<&RwLock<Option<Arc<dyn Fn() + Send + Sync>>>>,
    ) -> bool {
        let _guard = op_lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut recovered_from_unreadable = false;
        let mut unrelated_target_warning: Option<String> = None;

        if state_unreadable.load(Ordering::SeqCst) {
            let allowed_ports: HashSet<u16> = unverified_retired_ports
                .lock()
                .ok()
                .map(|s| s.clone())
                .unwrap_or_default();
            let recovered = match (tailscale_detector)() {
                None => Err("Tailscale CLI is unavailable; HTTP MCP stays paused until port 8443 can be inspected.".to_string()),
                Some(bin) => {
                    let mut recovery_result: Result<Option<String>, String> = Ok(None);
                    for subcmd in ["funnel", "serve"] {
                        match inspect_tailscale_serve_port(
                            &**runner,
                            &bin,
                            TAILSCALE_HTTPS_PORT,
                            &allowed_ports,
                        ) {
                            ServePortInspection::Absent => {
                                recovery_result = Ok(None);
                                break;
                            }
                            ServePortInspection::MatchesResonantOnly => {
                                if let Err(err) =
                                    tailscale_off_with_runner(&**runner, &bin, subcmd, None, None)
                                {
                                    recovery_result = Err(err);
                                    break;
                                }
                            }
                            ServePortInspection::UnrelatedOnly => {
                                recovery_result = Ok(Some(format!(
                                    "Tailscale port {TAILSCALE_HTTPS_PORT} currently forwards to another service and was left untouched; retired Resonant ports stay closed."
                                )));
                                break;
                            }
                            ServePortInspection::Unverifiable(reason) => {
                                recovery_result = Err(reason);
                                break;
                            }
                        }
                    }
                    recovery_result.and_then(|warning| {
                        // Unscoped cleanup cannot prove which Tailscale profile owned an unreadable or
                        // legacy state file; keep recovered + default ports retired across restarts.
                        state_unreadable.store(false, Ordering::SeqCst);
                        match Self::persist_tailscale_state_parts(
                            state_file_path,
                            state_file_lock,
                            state_unreadable,
                            binding,
                            pending,
                            unverified_retired_ports,
                        ) {
                            Ok(()) => Ok(warning),
                            Err(err) => {
                                state_unreadable.store(true, Ordering::SeqCst);
                                Err(err)
                            }
                        }
                    })
                }
            };
            match recovered {
                Ok(warning) => {
                    recovered_from_unreadable = true;
                    unrelated_target_warning = warning;
                }
                Err(reason) => {
                    let msg = format!(
                        "Saved Tailscale forwarding state could not be cleared ({reason}); HTTP MCP startup remains blocked."
                    );
                    if Self::set_tailscale_cleanup_error(cleanup_error, Some(msg), true) {
                        if let Some(cb_lock) = on_changed {
                            Self::emit_changed_from(cb_lock);
                        }
                    }
                    return false;
                }
            }
        }

        let (active_https_port, active_profile_id, active_epoch) =
            if let Ok(mut g) = binding.lock() {
                let current_gen = generation.load(Ordering::SeqCst);
                if let Some(cur) = g.as_ref() {
                    if cur.epoch != current_gen {
                        if let Some(stale) = g.take() {
                            if let Ok(mut retired) = retired_ports.lock() {
                                retired.insert(stale.local_port);
                            }
                            Self::enqueue_pending_cleanup(pending, stale);
                        }
                        (None, None, current_gen)
                    } else {
                        (Some(cur.https_port), Some(cur.profile_id.clone()), cur.epoch)
                    }
                } else {
                    (None, None, current_gen)
                }
            } else {
                (None, None, generation.load(Ordering::SeqCst))
            };

        let to_process: Vec<TailscaleBinding> = if let Ok(mut p) = pending.lock() {
            p.drain(..).collect()
        } else {
            Vec::new()
        };

        let current_bin = if to_process.is_empty() {
            None
        } else {
            (tailscale_detector)()
        };

        let mut remaining = Vec::new();
        let mut released_ports = Vec::new();
        let mut latest_err: Option<String> = None;

        for item in to_process {
            if active_https_port == Some(item.https_port)
                && active_profile_id.as_deref() == Some(item.profile_id.as_str())
            {
                // Keep older records protected if an activation is still running on this HTTPS port
                // and originating profile; never invoke `off` while a newer Serve/Funnel owns it.
                if item.epoch < active_epoch {
                    remaining.push(item);
                }
                continue;
            }
            let verify_port = Some(item.local_port);
            let off_result = match current_bin.as_deref() {
                Some(bin) => tailscale_off_with_runner(
                    &**runner,
                    bin,
                    item.subcommand,
                    Some(item.profile_id.as_str()),
                    verify_port,
                ),
                None => Err("Tailscale CLI is unavailable".to_string()),
            };
            match off_result {
                Ok(()) => {
                    released_ports.push(item.local_port);
                }
                Err(msg) => {
                    latest_err = Some(format!(
                        "Failed to disable Tailscale {} ({msg}); forwarded port {} stays closed.",
                        item.subcommand, item.local_port
                    ));
                    if let Ok(mut retired) = retired_ports.lock() {
                        retired.insert(item.local_port);
                    }
                    remaining.push(item);
                }
            }
        }

        if let Ok(mut p) = pending.lock() {
            for item in remaining {
                Self::push_unique_pending(&mut p, item);
            }
        }
        for port in released_ports {
            Self::release_port_if_unused(
                retired_ports,
                unverified_retired_ports,
                binding,
                pending,
                port,
            );
        }
        let _ = Self::persist_tailscale_state_parts(
            state_file_path,
            state_file_lock,
            state_unreadable,
            binding,
            pending,
            unverified_retired_ports,
        );

        let has_pending = pending.lock().ok().is_some_and(|p| !p.is_empty());
        let final_err = if has_pending {
            latest_err
        } else {
            unrelated_target_warning
        };
        let allow_clear = final_err.is_none();
        let err_changed = Self::set_tailscale_cleanup_error(
            cleanup_error,
            final_err,
            allow_clear,
        );
        if err_changed {
            if let Some(cb_lock) = on_changed {
                Self::emit_changed_from(cb_lock);
            }
        }
        recovered_from_unreadable
    }

    fn spawn_stale_tailscale_cleanup(self: &Arc<Self>) {
        let needs_cleanup = self.tailscale_state_unreadable.load(Ordering::SeqCst)
            || self
                .tailscale_binding
                .lock()
                .ok()
                .is_some_and(|g| g.is_some())
            || self
                .pending_tailscale_cleanups
                .lock()
                .ok()
                .is_some_and(|p| !p.is_empty());
        if !needs_cleanup {
            return;
        }
        let weak_mgr = Arc::downgrade(self);
        let op_lock = Arc::clone(&self.tailscale_op_lock);
        let generation = Arc::clone(&self.generation);
        let binding = Arc::clone(&self.tailscale_binding);
        let pending = Arc::clone(&self.pending_tailscale_cleanups);
        let retired_ports = Arc::clone(&self.retired_forwarded_ports);
        let unverified_retired_ports = Arc::clone(&self.unverified_retired_ports);
        let cleanup_error = Arc::clone(&self.tailscale_cleanup_error);
        let state_unreadable = Arc::clone(&self.tailscale_state_unreadable);
        let state_file_path = self.state_file_path.clone();
        let state_file_lock = Arc::clone(&self.state_file_lock);
        let tailscale_detector = Arc::clone(&self.tailscale_detector);
        let runner = Arc::clone(&self.runner);
        let on_changed = Arc::clone(&self.on_changed);
        self.tokio_rt.spawn_blocking(move || {
            let recovered_unreadable = Self::teardown_stale_tailscale_blocking(
                &op_lock,
                &generation,
                &binding,
                &pending,
                &retired_ports,
                &unverified_retired_ports,
                &cleanup_error,
                &state_unreadable,
                &state_file_path,
                &state_file_lock,
                &tailscale_detector,
                &runner,
                Some(&on_changed),
            );
            if let Some(mgr) = weak_mgr.upgrade() {
                mgr.stop_http_if_port_retired();
                if recovered_unreadable {
                    mgr.replay_pending_sync_after_recovery();
                }
            }
        });
    }

    fn empty_tailscale_status(installed: bool) -> TailscaleStatusInfo {
        TailscaleStatusInfo {
            installed,
            running: false,
            dns_name: None,
            tailscale_ip: None,
            profile_id: None,
        }
    }

    fn update_tailscale_cache(&self, fresh: TailscaleStatusInfo) -> bool {
        self.tailscale_cache
            .write()
            .ok()
            .map(|mut w| {
                let prev = w.1.clone();
                *w = (Some(Instant::now()), fresh.clone());
                prev != fresh
            })
            .unwrap_or(false)
    }

    fn read_cached_tailscale(&self) -> (TailscaleStatusInfo, bool) {
        let installed = (self.tailscale_detector)().is_some();
        if !installed {
            return (Self::empty_tailscale_status(false), false);
        }
        let guard = self.tailscale_cache.read().ok();
        match guard.as_deref() {
            Some((Some(at), info)) => {
                let stale = at.elapsed() >= Duration::from_secs(5);
                (info.clone(), stale)
            }
            _ => (Self::empty_tailscale_status(true), true),
        }
    }

    fn refresh_tailscale_cache_async(&self) {
        let Some(bin) = (self.tailscale_detector)() else {
            if let Ok(mut w) = self.tailscale_cache.write() {
                *w = (Some(Instant::now()), Self::empty_tailscale_status(false));
            }
            return;
        };
        if self
            .tailscale_probe_in_flight
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let cache = Arc::clone(&self.tailscale_cache);
        let in_flight = Arc::clone(&self.tailscale_probe_in_flight);
        let runner = Arc::clone(&self.runner);
        let on_changed = Arc::clone(&self.on_changed);
        self.tokio_rt.spawn_blocking(move || {
            let fresh = query_tailscale_status_with(&*runner, &bin, Duration::from_secs(3));
            let changed = cache
                .write()
                .ok()
                .map(|mut w| {
                    let prev = w.1.clone();
                    *w = (Some(Instant::now()), fresh.clone());
                    prev != fresh
                })
                .unwrap_or(false);
            in_flight.store(false, Ordering::SeqCst);
            if changed {
                Self::emit_changed_from(&on_changed);
            }
        });
    }

    pub fn sync(self: &Arc<Self>, cfg: RemoteMCPSyncConfig) {
        let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
        self.sync_locked(cfg);
    }

    fn replay_pending_sync_after_recovery(self: &Arc<Self>) {
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            let pending_cfg = self
                .pending_sync_after_recovery
                .lock()
                .ok()
                .and_then(|mut g| g.take());
            if let Some((saved_epoch, saved_cfg)) = pending_cfg {
                if self.generation.load(Ordering::SeqCst) == saved_epoch
                    && !self.tailscale_state_unreadable.load(Ordering::SeqCst)
                    && saved_cfg.enabled
                    && !saved_cfg.hipaa_mode
                {
                    self.sync_locked(saved_cfg);
                }
            }
        }
        self.emit_changed();
    }

    fn sync_locked(self: &Arc<Self>, cfg: RemoteMCPSyncConfig) {
        if cfg.hipaa_mode {
            if let Ok(mut p) = self.pending_sync_after_recovery.lock() {
                *p = None;
            }
            let _ = self.advance_generation_and_retire_tailscale_sync(None);
            self.kill_child_sync();
            self.spawn_stale_tailscale_cleanup();
            self.stop_http_sync();
            if let Ok(mut rt) = self.runtime.write() {
                *rt = TunnelRuntimeSnapshot {
                    mode: cfg.mode,
                    state: if cfg.enabled {
                        RemoteMCPTunnelState::BlockedHipaa
                    } else {
                        RemoteMCPTunnelState::Off
                    },
                    detail: if cfg.enabled {
                        Some(
                            "Remote MCP URLs and tunnels are disabled while HIPAA mode is enabled."
                                .to_string(),
                        )
                    } else {
                        None
                    },
                    public_url: None,
                    public_origin: None,
                    hipaa_blocked: true,
                    active_spec: None,
                };
            }
            return;
        }

        if !cfg.enabled {
            if let Ok(mut p) = self.pending_sync_after_recovery.lock() {
                *p = None;
            }
            let _ = self.advance_generation_and_retire_tailscale_sync(None);
            self.kill_child_sync();
            self.spawn_stale_tailscale_cleanup();
            self.stop_http_sync();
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

        if self.tailscale_state_unreadable.load(Ordering::SeqCst) {
            let epoch = self.advance_generation_and_retire_tailscale_sync(None);
            self.kill_child_sync();
            self.stop_http_sync();
            if let Ok(mut p) = self.pending_sync_after_recovery.lock() {
                *p = Some((epoch, cfg.clone()));
            }
            if let Ok(mut rt) = self.runtime.write() {
                rt.mode = cfg.mode;
                rt.state = RemoteMCPTunnelState::Error;
                rt.detail = Some(
                    "HTTP MCP is paused until saved Tailscale forwarding state is verified and turned off."
                        .to_string(),
                );
                rt.public_url = None;
                rt.public_origin = None;
                rt.hipaa_blocked = false;
                rt.active_spec = None;
            }
            self.spawn_stale_tailscale_cleanup();
            return;
        }

        if let Ok(mut p) = self.pending_sync_after_recovery.lock() {
            *p = None;
        }

        if cfg.mode == RemoteMCPMode::Lan {
            let epoch = self.advance_generation_and_retire_tailscale_sync(Some(cfg.mode));
            self.kill_child_sync();
            self.spawn_stale_tailscale_cleanup();
            if let Some(ip) = (self.lan_detector)() {
                match self.ensure_http_started(&cfg) {
                    Ok(bound_port) => {
                        let origin = format!("http://{ip}:{bound_port}");
                        let mcp_url = format!("{origin}/mcp");
                        self.set_http_public_origin(Some(origin.clone()));
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Ready;
                            rt.detail =
                                Some("Reachable on your local network (API key required).".to_string());
                            rt.public_url = Some(mcp_url);
                            rt.public_origin = Some(origin);
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                        self.refresh_tailscale_cache_async();
                        Arc::clone(self).spawn_lan_watcher(epoch, cfg);
                    }
                    Err(err) => {
                        self.stop_http_sync();
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Error;
                            rt.detail = Some(format!("Failed to start local MCP HTTP server: {err}"));
                            rt.public_url = None;
                            rt.public_origin = None;
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                    }
                }
                return;
            }

            // No non-Tailscale LAN IPv4 right now: stop wildcard socket first, then probe Tailscale async outside locks.
            self.stop_http_sync();
            if let Ok(mut rt) = self.runtime.write() {
                rt.mode = cfg.mode;
                rt.state = RemoteMCPTunnelState::Starting;
                rt.detail = Some("Checking local network and Tailscale…".to_string());
                rt.public_url = None;
                rt.public_origin = None;
                rt.hipaa_blocked = false;
                rt.active_spec = None;
            }
            let this = Arc::clone(self);
            self.tokio_rt.spawn(async move {
                this.reconcile_lan_async(epoch, cfg).await;
            });
            return;
        }

        if cfg.mode == RemoteMCPMode::Local {
            let _ = self.advance_generation_and_retire_tailscale_sync(Some(RemoteMCPMode::Local));
            self.kill_child_sync();
            self.spawn_stale_tailscale_cleanup();
            if let Err(err) = self.ensure_http_started(&cfg) {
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
            let trimmed_custom = cfg.custom_public_url.trim();
            if trimmed_custom.is_empty() {
                self.set_http_public_origin(None);
                if let Ok(mut rt) = self.runtime.write() {
                    rt.mode = cfg.mode;
                    rt.state = RemoteMCPTunnelState::Ready;
                    rt.detail = Some("Listening locally on loopback only.".to_string());
                    rt.public_url = None;
                    rt.public_origin = None;
                    rt.hipaa_blocked = false;
                    rt.active_spec = None;
                }
            } else {
                match normalize_public_mcp_url_with_options(trimmed_custom, true) {
                    Ok(norm) => {
                        self.set_http_public_origin(Some(norm.origin.clone()));
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Ready;
                            rt.detail = Some("Listening locally with custom URL.".to_string());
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

        let initial_port = match self.ensure_http_started(&cfg) {
            Ok(port) => port,
            Err(err) => {
                let _ = self.advance_generation_and_retire_tailscale_sync(None);
                self.kill_child_sync();
                self.spawn_stale_tailscale_cleanup();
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
        let token_digest = cfg
            .cloudflare_tunnel_token
            .as_deref()
            .map(|t| hex::encode(Sha256::digest(t.as_bytes())))
            .unwrap_or_default();
        let initial_desired = DesiredTunnelSpec {
            mode: cfg.mode,
            local_port: initial_port,
            custom_public_url: cfg.custom_public_url.trim().to_string(),
            token_digest,
        };

        let already_healthy = {
            let rt_matches = self
                .runtime
                .read()
                .ok()
                .is_some_and(|rt| {
                    rt.active_spec.as_ref() == Some(&initial_desired)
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

        let epoch = self.advance_generation_and_retire_tailscale_sync(Some(cfg.mode));
        self.kill_child_sync();
        self.spawn_stale_tailscale_cleanup();
        let bound_port = match self.ensure_http_started(&cfg) {
            Ok(port) => port,
            Err(err) => {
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
        let desired = DesiredTunnelSpec {
            local_port: bound_port,
            ..initial_desired
        };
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

    async fn probe_lan_and_tailscale(
        self: &Arc<Self>,
    ) -> (Option<String>, TailscaleStatusInfo, bool) {
        let this = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let lan_ip = (this.lan_detector)();
            let ts_info = if let Some(bin) = (this.tailscale_detector)() {
                query_tailscale_status_with(&*this.runner, &bin, Duration::from_secs(3))
            } else {
                Self::empty_tailscale_status(false)
            };
            let ts_changed = this.update_tailscale_cache(ts_info.clone());
            (lan_ip, ts_info, ts_changed)
        })
        .await
        .unwrap_or_else(|_| (None, Self::empty_tailscale_status(false), false))
    }

    async fn reconcile_lan_async(self: Arc<Self>, epoch: u64, cfg: RemoteMCPSyncConfig) {
        let (lan_ip, ts_info, _ts_changed) = self.probe_lan_and_tailscale().await;
        let should_watch = {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            if self.generation.load(Ordering::SeqCst) != epoch {
                return;
            }
            if let Some(ip) = resolve_lan_host_ip(lan_ip.as_deref(), &ts_info) {
                match self.ensure_http_started(&cfg) {
                    Ok(bound_port) => {
                        let origin = format!("http://{ip}:{bound_port}");
                        let mcp_url = format!("{origin}/mcp");
                        self.set_http_public_origin(Some(origin.clone()));
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Ready;
                            rt.detail =
                                Some("Reachable on your local network (API key required).".to_string());
                            rt.public_url = Some(mcp_url);
                            rt.public_origin = Some(origin);
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                        true
                    }
                    Err(err) => {
                        self.stop_http_sync();
                        if let Ok(mut rt) = self.runtime.write() {
                            rt.mode = cfg.mode;
                            rt.state = RemoteMCPTunnelState::Error;
                            rt.detail = Some(format!("Failed to start local MCP HTTP server: {err}"));
                            rt.public_url = None;
                            rt.public_origin = None;
                            rt.hipaa_blocked = false;
                            rt.active_spec = None;
                        }
                        false
                    }
                }
            } else {
                self.stop_http_sync();
                if let Ok(mut rt) = self.runtime.write() {
                    rt.mode = cfg.mode;
                    rt.state = RemoteMCPTunnelState::Error;
                    rt.detail = Some(
                        "No active local network interface found. Connect to Wi-Fi or Ethernet and retry."
                            .to_string(),
                    );
                    rt.public_url = None;
                    rt.public_origin = None;
                    rt.hipaa_blocked = false;
                    rt.active_spec = None;
                }
                true
            }
        };
        self.emit_changed();
        if should_watch {
            self.spawn_lan_watcher(epoch, cfg);
        }
    }

    fn spawn_lan_watcher(self: Arc<Self>, epoch: u64, cfg: RemoteMCPSyncConfig) {
        let interval = self.lan_poll_interval;
        let weak = Arc::downgrade(&self);
        self.tokio_rt.spawn(async move {
            loop {
                tokio::time::sleep(interval).await;
                let Some(this) = weak.upgrade() else {
                    return;
                };
                if this.generation.load(Ordering::SeqCst) != epoch {
                    return;
                }
                let (lan_ip, ts_info, ts_changed) = this.probe_lan_and_tailscale().await;
                let mut changed = ts_changed;
                {
                    let _sync_guard = this.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
                    if this.generation.load(Ordering::SeqCst) != epoch {
                        return;
                    }
                    match resolve_lan_host_ip(lan_ip.as_deref(), &ts_info) {
                        None => {
                            let was_ready_or_bound = this.is_binding_all_interfaces()
                                || this
                                    .runtime
                                    .read()
                                    .ok()
                                    .is_some_and(|rt| rt.state != RemoteMCPTunnelState::Error);
                            if was_ready_or_bound {
                                this.stop_http_sync();
                                if let Ok(mut rt) = this.runtime.write() {
                                    rt.mode = cfg.mode;
                                    rt.state = RemoteMCPTunnelState::Error;
                                    rt.detail = Some(
                                        "No active local network interface found. Connect to Wi-Fi or Ethernet and retry."
                                            .to_string(),
                                    );
                                    rt.public_url = None;
                                    rt.public_origin = None;
                                    rt.hipaa_blocked = false;
                                    rt.active_spec = None;
                                }
                                changed = true;
                            }
                        }
                        Some(ip) => {
                            let bound_port = if this.is_binding_all_interfaces() {
                                this.http_handle
                                    .lock()
                                    .ok()
                                    .and_then(|g| g.as_ref().map(|h| h.port))
                            } else {
                                this.ensure_http_started(&cfg).ok()
                            };
                            if let Some(port) = bound_port {
                                let origin = format!("http://{ip}:{port}");
                                let mcp_url = format!("{origin}/mcp");
                                let needs_update = this
                                    .runtime
                                    .read()
                                    .ok()
                                    .is_some_and(|rt| {
                                        rt.state != RemoteMCPTunnelState::Ready
                                            || rt.public_url.as_deref() != Some(mcp_url.as_str())
                                    });
                                if needs_update {
                                    this.set_http_public_origin(Some(origin.clone()));
                                    if let Ok(mut rt) = this.runtime.write() {
                                        rt.mode = cfg.mode;
                                        rt.state = RemoteMCPTunnelState::Ready;
                                        rt.detail = Some(
                                            "Reachable on your local network (API key required)."
                                                .to_string(),
                                        );
                                        rt.public_url = Some(mcp_url);
                                        rt.public_origin = Some(origin);
                                        rt.hipaa_blocked = false;
                                        rt.active_spec = None;
                                    }
                                    changed = true;
                                }
                            }
                        }
                    }
                }
                if changed {
                    this.emit_changed();
                }
            }
        });
    }

    fn ensure_http_started(self: &Arc<Self>, cfg: &RemoteMCPSyncConfig) -> anyhow::Result<u16> {
        if self.tailscale_state_unreadable.load(Ordering::SeqCst) {
            self.stop_http_sync();
            anyhow::bail!(
                "HTTP MCP startup is blocked until unreadable Tailscale forwarding state is cleaned up."
            );
        }
        let want_all_interfaces = cfg.mode == RemoteMCPMode::Lan && !cfg.hipaa_mode;
        let mut guard = self
            .http_handle
            .lock()
            .map_err(|_| anyhow::anyhow!("MCP HTTP mutex poisoned"))?;
        if let Some(ref handle) = *guard {
            if handle.bind_all_interfaces == want_all_interfaces && !self.is_port_retired(handle.port) {
                handle.set_hipaa_mode(cfg.hipaa_mode);
                handle.set_secret_path_enabled(cfg.secret_path_enabled);
                return Ok(handle.port);
            }
        }
        if let Some(mut old_handle) = guard.take() {
            drop(guard);
            let _ = old_handle.shutdown_and_wait(Duration::from_millis(500));
            guard = self
                .http_handle
                .lock()
                .map_err(|_| anyhow::anyhow!("MCP HTTP mutex poisoned"))?;
        }

        let weak = Arc::downgrade(self);
        let on_clients_changed: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
            if let Some(mgr) = weak.upgrade() {
                mgr.emit_changed();
            }
        });
        let initial_requested_port =
            if self.preferred_http_port == 0 || self.is_port_retired(self.preferred_http_port) {
                0
            } else {
                self.preferred_http_port
            };
        let mut requested_port = initial_requested_port;
        for _attempt in 0..4 {
            let http_cfg = MCPHttpConfig {
                dot_resonant_dir: cfg.dot_resonant_dir.clone(),
                db_path: cfg.db_path.clone(),
                archive_dir: cfg.archive_dir.clone(),
                settings_path: cfg.settings_path.clone(),
                hipaa_mode: cfg.hipaa_mode,
                secret_path_enabled: cfg.secret_path_enabled,
                bind_all_interfaces: want_all_interfaces,
                public_origin: None,
                port: requested_port,
                auth: Arc::clone(&self.auth),
                on_clients_changed: Arc::clone(&on_clients_changed),
            };
            let mut handle = start_mcp_http_server_on(http_cfg, &self.tokio_rt)?;
            if !self.is_port_retired(handle.port) {
                let port = handle.port;
                *guard = Some(handle);
                return Ok(port);
            }
            let _ = handle.shutdown_and_wait(Duration::from_millis(500));
            requested_port = 0;
        }
        anyhow::bail!("Unable to bind an HTTP port not retired by pending Tailscale cleanup")
    }

    fn set_http_public_origin(&self, origin: Option<String>) {
        if let Ok(guard) = self.http_handle.lock() {
            if let Some(ref handle) = *guard {
                handle.set_public_origin(origin);
            }
        }
    }

    fn is_tunnel_process_alive(&self, mode: RemoteMCPMode) -> bool {
        if matches!(
            mode,
            RemoteMCPMode::TailscaleFunnel | RemoteMCPMode::TailscaleServe
        ) {
            let sub = if mode == RemoteMCPMode::TailscaleFunnel {
                "funnel"
            } else {
                "serve"
            };
            return self
                .tailscale_binding
                .lock()
                .ok()
                .is_some_and(|g| g.as_ref().is_some_and(|b| b.subcommand == sub));
        }
        let Ok(mut guard) = self.process.lock() else {
            return false;
        };
        let Some(ref mut active) = *guard else {
            return false;
        };
        match active.child {
            Some(ref mut child) => matches!(child.try_wait(), Ok(None)),
            None => false,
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
            RemoteMCPMode::Local | RemoteMCPMode::Lan => {}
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
        if !self.store_active_process(epoch, ActiveTunnelProcess { child: Some(child) }) {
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
        if !self.store_active_process(epoch, ActiveTunnelProcess { child: Some(child) }) {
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
        enum TailscaleStartOutcome {
            Cancelled,
            PreconditionFailed(String),
            Finished {
                cmd_res: io::Result<CapturedCommandOutput>,
                dns_name: String,
                post_mismatch_msg: Option<String>,
            },
        }

        let Some(bin) = (self.tailscale_detector)() else {
            self.fail_tunnel(
                epoch,
                "Tailscale is not installed. Install Tailscale and sign in to your tailnet.",
            );
            return;
        };

        let subcommand = if mode == RemoteMCPMode::TailscaleFunnel {
            "funnel"
        } else {
            "serve"
        };
        let target_arg = format!("http://127.0.0.1:{local_port}");
        let this = Arc::clone(&self);
        let outcome = tokio::task::spawn_blocking(move || -> TailscaleStartOutcome {
            let _op_guard = this
                .tailscale_op_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if this.generation.load(Ordering::SeqCst) != epoch {
                return TailscaleStartOutcome::Cancelled;
            }
            let ts_status =
                query_tailscale_status_with(&*this.runner, &bin, Duration::from_secs(5));
            if this.update_tailscale_cache(ts_status.clone()) {
                this.emit_changed();
            }
            if this.generation.load(Ordering::SeqCst) != epoch {
                return TailscaleStartOutcome::Cancelled;
            }
            if !ts_status.running {
                return TailscaleStartOutcome::PreconditionFailed(
                    "Tailscale is installed but not connected to a tailnet.".to_string(),
                );
            }
            let Some(dns_name) = ts_status.dns_name else {
                return TailscaleStartOutcome::PreconditionFailed(
                    "Tailscale MagicDNS is disabled. Enable MagicDNS and HTTPS certificates in your Tailscale admin console."
                        .to_string(),
                );
            };
            let Some(current_profile_id) = ts_status.profile_id else {
                return TailscaleStartOutcome::PreconditionFailed(
                    "Tailscale node identity is unavailable in `tailscale status --json`."
                        .to_string(),
                );
            };

            let current_active = this.tailscale_binding.lock().ok().and_then(|mut g| {
                let cur = g.as_ref()?;
                if cur.epoch != epoch {
                    g.take()
                } else {
                    None
                }
            });
            let mut to_clean = Vec::new();
            if let Some(old_b) = current_active {
                if let Ok(mut retired) = this.retired_forwarded_ports.lock() {
                    retired.insert(old_b.local_port);
                }
                to_clean.push(old_b);
            }
            if let Ok(mut p) = this.pending_tailscale_cleanups.lock() {
                for item in p.drain(..) {
                    Self::push_unique_pending(&mut to_clean, item);
                }
            }
            let mut deferred_same_port = Vec::new();
            let mut failed_cleanups = Vec::new();
            let mut cleaned_ports = Vec::new();
            let mut blocking_funnel_err: Option<(String, String)> = None;
            let mut latest_cleanup_err: Option<String> = None;
            let mut ran_cleanup = false;
            for item in to_clean {
                if item.profile_id != current_profile_id {
                    latest_cleanup_err = Some(format!(
                        "Previous Tailscale {} from another account (`{}`) is still pending cleanup; forwarded port {} stays closed.",
                        item.subcommand, item.profile_id, item.local_port
                    ));
                    deferred_same_port.push(item);
                    continue;
                }
                let verify_port = Some(item.local_port);
                if item.https_port != TAILSCALE_HTTPS_PORT {
                    ran_cleanup = true;
                    match tailscale_off_with_runner(
                        &*this.runner,
                        &bin,
                        item.subcommand,
                        Some(item.profile_id.as_str()),
                        verify_port,
                    ) {
                        Ok(()) => {
                            cleaned_ports.push(item.local_port);
                        }
                        Err(msg) => {
                            latest_cleanup_err = Some(format!(
                                "Failed to disable Tailscale {} ({msg}); forwarded port {} stays closed.",
                                item.subcommand, item.local_port
                            ));
                            failed_cleanups.push(item);
                        }
                    }
                    continue;
                }
                if subcommand == "serve" && item.subcommand == "funnel" {
                    if blocking_funnel_err.is_some() {
                        failed_cleanups.push(item);
                        continue;
                    }
                    ran_cleanup = true;
                    match tailscale_off_with_runner(
                        &*this.runner,
                        &bin,
                        "funnel",
                        Some(current_profile_id.as_str()),
                        verify_port,
                    ) {
                        Ok(()) => {
                            cleaned_ports.push(item.local_port);
                        }
                        Err(msg) => {
                            let warn = format!(
                                "Failed to disable Tailscale funnel ({msg}); forwarded port {} stays closed.",
                                item.local_port
                            );
                            latest_cleanup_err = Some(warn.clone());
                            blocking_funnel_err = Some((msg, warn));
                            failed_cleanups.push(item);
                        }
                    }
                } else {
                    deferred_same_port.push(item);
                }
            }
            if let Ok(mut p) = this.pending_tailscale_cleanups.lock() {
                for item in &failed_cleanups {
                    Self::push_unique_pending(&mut p, item.clone());
                }
                for item in &deferred_same_port {
                    Self::push_unique_pending(&mut p, item.clone());
                }
            }
            for port in cleaned_ports {
                Self::release_port_if_unused(
                    &this.retired_forwarded_ports,
                    &this.unverified_retired_ports,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    port,
                );
            }
            if let Some((msg, warn)) = blocking_funnel_err {
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
                if Self::set_tailscale_cleanup_error(&this.tailscale_cleanup_error, Some(warn), true)
                {
                    Self::emit_changed_from(&this.on_changed);
                }
                return TailscaleStartOutcome::PreconditionFailed(format!(
                    "Could not disable public Tailscale Funnel before enabling Tailscale Serve ({msg})."
                ));
            }
            if ran_cleanup {
                let pre_status =
                    query_tailscale_status_with(&*this.runner, &bin, Duration::from_secs(5));
                if this.update_tailscale_cache(pre_status.clone()) {
                    this.emit_changed();
                }
                if !pre_status.running
                    || pre_status.profile_id.as_deref() != Some(current_profile_id.as_str())
                    || pre_status.dns_name.is_none()
                {
                    let _ = Self::persist_tailscale_state_parts(
                        &this.state_file_path,
                        &this.state_file_lock,
                        &this.tailscale_state_unreadable,
                        &this.tailscale_binding,
                        &this.pending_tailscale_cleanups,
                        &this.unverified_retired_ports,
                    );
                    let has_pending = this
                        .pending_tailscale_cleanups
                        .lock()
                        .ok()
                        .is_some_and(|p| !p.is_empty());
                    if Self::set_tailscale_cleanup_error(
                        &this.tailscale_cleanup_error,
                        if has_pending { latest_cleanup_err } else { None },
                        !has_pending,
                    ) {
                        Self::emit_changed_from(&this.on_changed);
                    }
                    return TailscaleStartOutcome::PreconditionFailed(
                        "Active Tailscale profile changed before forwarding could start."
                            .to_string(),
                    );
                }
            }
            #[cfg(test)]
            if let Some(ref hook) = this.before_tailscale_publish {
                hook();
            }
            let mut new_binding = TailscaleBinding {
                subcommand,
                https_port: TAILSCALE_HTTPS_PORT,
                epoch,
                local_port,
                profile_id: current_profile_id.clone(),
                ownership: TailscaleBindingOwnership::Uncertain,
            };
            let is_current = {
                let mut g = this
                    .tailscale_binding
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                if this.generation.load(Ordering::SeqCst) != epoch {
                    false
                } else {
                    *g = Some(new_binding.clone());
                    true
                }
            };
            if !is_current {
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
                let has_pending = this
                    .pending_tailscale_cleanups
                    .lock()
                    .ok()
                    .is_some_and(|p| !p.is_empty());
                if Self::set_tailscale_cleanup_error(
                    &this.tailscale_cleanup_error,
                    if has_pending { latest_cleanup_err } else { None },
                    !has_pending,
                ) {
                    Self::emit_changed_from(&this.on_changed);
                }
                return TailscaleStartOutcome::Cancelled;
            }
            if let Err(persist_err) = Self::persist_tailscale_state_parts(
                &this.state_file_path,
                &this.state_file_lock,
                &this.tailscale_state_unreadable,
                &this.tailscale_binding,
                &this.pending_tailscale_cleanups,
                &this.unverified_retired_ports,
            ) {
                if let Ok(mut g) = this.tailscale_binding.lock() {
                    if g.as_ref().is_some_and(|b| b.epoch == epoch) {
                        *g = None;
                    }
                }
                return TailscaleStartOutcome::PreconditionFailed(persist_err);
            }
            let https_arg = format!("--https={TAILSCALE_HTTPS_PORT}");
            let cmd_res = this.runner.run(
                &bin,
                &[subcommand, "--bg", &https_arg, &target_arg],
                Duration::from_secs(10),
            );
            let (still_current, active_same_https_port_and_profile) = {
                let mut g = this
                    .tailscale_binding
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                let current_gen_now = this.generation.load(Ordering::SeqCst);
                let is_curr = current_gen_now == epoch;
                if !is_curr && g.as_ref().is_some_and(|b| b.epoch == epoch) {
                    *g = None;
                }
                let same_port_and_profile = g.as_ref().is_some_and(|b| {
                    b.epoch == current_gen_now
                        && b.https_port == TAILSCALE_HTTPS_PORT
                        && b.profile_id == current_profile_id
                });
                (is_curr, same_port_and_profile)
            };
            if !still_current {
                if let Ok(mut p) = this.pending_tailscale_cleanups.lock() {
                    p.retain(|item| {
                        !(item.epoch == epoch
                            && item.subcommand == subcommand
                            && item.profile_id == current_profile_id)
                    });
                }
                if !active_same_https_port_and_profile {
                    match tailscale_off_with_runner(
                        &*this.runner,
                        &bin,
                        subcommand,
                        Some(new_binding.profile_id.as_str()),
                        Some(new_binding.local_port),
                    ) {
                        Ok(()) => {
                            Self::release_port_if_unused(
                                &this.retired_forwarded_ports,
                                &this.unverified_retired_ports,
                                &this.tailscale_binding,
                                &this.pending_tailscale_cleanups,
                                local_port,
                            );
                        }
                        Err(msg) => {
                            latest_cleanup_err = Some(format!(
                                "Failed to disable Tailscale {subcommand} ({msg}); forwarded port {local_port} stays closed."
                            ));
                            if let Ok(mut retired) = this.retired_forwarded_ports.lock() {
                                retired.insert(local_port);
                            }
                            this.stop_http_if_port_retired();
                            let mut uncertain_orig = new_binding.clone();
                            uncertain_orig.ownership = TailscaleBindingOwnership::Uncertain;
                            Self::enqueue_pending_cleanup(
                                &this.pending_tailscale_cleanups,
                                uncertain_orig,
                            );
                            let post_status = query_tailscale_status_with(
                                &*this.runner,
                                &bin,
                                Duration::from_secs(5),
                            );
                            match post_status.profile_id.as_deref() {
                                Some(other_id) if other_id != current_profile_id => {
                                    Self::enqueue_pending_cleanup(
                                        &this.pending_tailscale_cleanups,
                                        TailscaleBinding {
                                            subcommand,
                                            https_port: TAILSCALE_HTTPS_PORT,
                                            epoch,
                                            local_port,
                                            profile_id: other_id.to_string(),
                                            ownership: TailscaleBindingOwnership::Uncertain,
                                        },
                                    );
                                }
                                None => {
                                    if let Ok(mut u) = this.unverified_retired_ports.lock() {
                                        u.insert(local_port);
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                }
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
                let has_pending = this
                    .pending_tailscale_cleanups
                    .lock()
                    .ok()
                    .is_some_and(|p| !p.is_empty());
                if Self::set_tailscale_cleanup_error(
                    &this.tailscale_cleanup_error,
                    if has_pending { latest_cleanup_err } else { None },
                    !has_pending,
                ) {
                    Self::emit_changed_from(&this.on_changed);
                }
                return TailscaleStartOutcome::Cancelled;
            }

            let post_status =
                query_tailscale_status_with(&*this.runner, &bin, Duration::from_secs(5));
            if this.update_tailscale_cache(post_status.clone()) {
                this.emit_changed();
            }
            let profile_matches = post_status.running
                && post_status.profile_id.as_deref() == Some(current_profile_id.as_str());
            if !profile_matches {
                if let Ok(mut g) = this.tailscale_binding.lock() {
                    if g.as_ref().is_some_and(|b| b.epoch == epoch) {
                        *g = None;
                    }
                }
                if let Ok(mut retired) = this.retired_forwarded_ports.lock() {
                    retired.insert(local_port);
                }
                this.stop_http_if_port_retired();
                let mut uncertain_orig = new_binding.clone();
                uncertain_orig.ownership = TailscaleBindingOwnership::Uncertain;
                Self::enqueue_pending_cleanup(
                    &this.pending_tailscale_cleanups,
                    uncertain_orig,
                );
                match post_status.profile_id.as_deref() {
                    Some(other_id) if other_id != current_profile_id => {
                        Self::enqueue_pending_cleanup(
                            &this.pending_tailscale_cleanups,
                            TailscaleBinding {
                                subcommand,
                                https_port: TAILSCALE_HTTPS_PORT,
                                epoch,
                                local_port,
                                profile_id: other_id.to_string(),
                                ownership: TailscaleBindingOwnership::Uncertain,
                            },
                        );
                    }
                    None => {
                        if let Ok(mut u) = this.unverified_retired_ports.lock() {
                            u.insert(local_port);
                        }
                    }
                    _ => {}
                }
                let mismatch_msg = format!(
                    "Active Tailscale profile changed during {subcommand} startup; forwarded port {local_port} stays closed."
                );
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
                if Self::set_tailscale_cleanup_error(
                    &this.tailscale_cleanup_error,
                    Some(mismatch_msg.clone()),
                    true,
                ) {
                    Self::emit_changed_from(&this.on_changed);
                }
                return TailscaleStartOutcome::Finished {
                    cmd_res,
                    dns_name,
                    post_mismatch_msg: Some(mismatch_msg),
                };
            }

            if matches!(&cmd_res, Ok(out) if out.success) {
                new_binding.ownership = TailscaleBindingOwnership::Verified;
                if let Ok(mut g) = this.tailscale_binding.lock() {
                    if let Some(ref mut cur) = *g {
                        if cur.epoch == epoch {
                            cur.ownership = TailscaleBindingOwnership::Verified;
                        }
                    }
                }
                let mut superseded_ports = Vec::new();
                if let Ok(mut p) = this.pending_tailscale_cleanups.lock() {
                    let mut keep = Vec::new();
                    for item in p.drain(..) {
                        if item.https_port == TAILSCALE_HTTPS_PORT
                            && item.epoch < epoch
                            && item.profile_id == current_profile_id
                        {
                            superseded_ports.push(item.local_port);
                        } else {
                            keep.push(item);
                        }
                    }
                    *p = keep;
                }
                for port in superseded_ports {
                    Self::release_port_if_unused(
                        &this.retired_forwarded_ports,
                        &this.unverified_retired_ports,
                        &this.tailscale_binding,
                        &this.pending_tailscale_cleanups,
                        port,
                    );
                }
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
                let has_pending = this
                    .pending_tailscale_cleanups
                    .lock()
                    .ok()
                    .is_some_and(|p| !p.is_empty());
                if Self::set_tailscale_cleanup_error(
                    &this.tailscale_cleanup_error,
                    if has_pending { latest_cleanup_err } else { None },
                    !has_pending,
                ) {
                    Self::emit_changed_from(&this.on_changed);
                }
            } else {
                if let Ok(mut g) = this.tailscale_binding.lock() {
                    if g.as_ref().is_some_and(|b| b.epoch == epoch) {
                        *g = None;
                    }
                }
                if let Ok(mut retired) = this.retired_forwarded_ports.lock() {
                    retired.insert(local_port);
                }
                this.stop_http_if_port_retired();
                Self::enqueue_pending_cleanup(&this.pending_tailscale_cleanups, new_binding);
                let _ = Self::persist_tailscale_state_parts(
                    &this.state_file_path,
                    &this.state_file_lock,
                    &this.tailscale_state_unreadable,
                    &this.tailscale_binding,
                    &this.pending_tailscale_cleanups,
                    &this.unverified_retired_ports,
                );
            }
            TailscaleStartOutcome::Finished {
                cmd_res,
                dns_name,
                post_mismatch_msg: None,
            }
        })
        .await
        .unwrap_or(TailscaleStartOutcome::Cancelled);

        let (cmd_res, dns_name) = match outcome {
            TailscaleStartOutcome::Cancelled => return,
            TailscaleStartOutcome::PreconditionFailed(msg) => {
                self.fail_tunnel(epoch, &msg);
                return;
            }
            TailscaleStartOutcome::Finished {
                post_mismatch_msg: Some(msg),
                ..
            } => {
                if self.generation.load(Ordering::SeqCst) != epoch {
                    self.spawn_stale_tailscale_cleanup();
                } else {
                    self.fail_tunnel(epoch, &msg);
                }
                return;
            }
            TailscaleStartOutcome::Finished {
                cmd_res,
                dns_name,
                post_mismatch_msg: None,
            } => (cmd_res, dns_name),
        };

        match cmd_res {
            Ok(out) if out.success => {
                if self.generation.load(Ordering::SeqCst) != epoch {
                    self.spawn_stale_tailscale_cleanup();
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
            Ok(out) => {
                let err_txt = String::from_utf8_lossy(&out.stderr).trim().to_string();
                let base = if err_txt.is_empty() {
                    format!("tailscale {subcommand} exited with status {}", out.status_desc)
                } else {
                    err_txt
                };
                let lower = base.to_ascii_lowercase();
                let msg = if lower.contains("https")
                    && (lower.contains("not enabled")
                        || lower.contains("cert")
                        || lower.contains("login.tailscale.com"))
                {
                    format!(
                        "{base} Enable HTTPS certificates in your Tailscale DNS settings, or use Local Network mode over your Tailscale IP."
                    )
                } else {
                    base
                };
                if self.generation.load(Ordering::SeqCst) != epoch {
                    self.spawn_stale_tailscale_cleanup();
                } else {
                    self.fail_tunnel(epoch, &msg);
                }
            }
            Err(err) => {
                if self.generation.load(Ordering::SeqCst) != epoch {
                    self.spawn_stale_tailscale_cleanup();
                } else {
                    self.fail_tunnel(epoch, &format!("Failed to run tailscale {subcommand}: {err}"));
                }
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
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            if let Ok(mut p) = self.pending_sync_after_recovery.lock() {
                *p = None;
            }
            let _ = self.advance_generation_and_retire_tailscale_sync(None);
            self.kill_child_sync();
            self.stop_http_sync();
        }
        Self::teardown_stale_tailscale_blocking(
            &self.tailscale_op_lock,
            &self.generation,
            &self.tailscale_binding,
            &self.pending_tailscale_cleanups,
            &self.retired_forwarded_ports,
            &self.unverified_retired_ports,
            &self.tailscale_cleanup_error,
            &self.tailscale_state_unreadable,
            &self.state_file_path,
            &self.state_file_lock,
            &self.tailscale_detector,
            &self.runner,
            None,
        );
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
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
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
        }
        self.emit_changed();
    }

    fn fail_tunnel(self: &Arc<Self>, epoch: u64, message: &str) {
        if self.generation.load(Ordering::SeqCst) != epoch {
            return;
        }
        #[cfg(test)]
        if let Some(ref hook) = self.before_fail_tunnel_commit {
            hook();
        }
        {
            let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
            let taken = {
                let Ok(mut g) = self.tailscale_binding.lock() else {
                    return;
                };
                if self.generation.load(Ordering::SeqCst) != epoch {
                    return;
                }
                if g.as_ref().is_some_and(|b| b.epoch == epoch) {
                    g.take()
                } else {
                    None
                }
            };
            self.retire_taken_tailscale_binding(taken, None);
            self.kill_child_sync();
            self.spawn_stale_tailscale_cleanup();
            self.set_http_public_origin(None);
            if let Ok(mut rt) = self.runtime.write() {
                rt.state = RemoteMCPTunnelState::Error;
                rt.detail = Some(message.to_string());
                rt.public_origin = None;
                rt.public_url = None;
                rt.active_spec = None;
            }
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
        let _sync_guard = self.sync_lock.lock().unwrap_or_else(|e| e.into_inner());
        let lan_ip = (self.lan_detector)();
        let (ts_info, ts_stale) = self.read_cached_tailscale();
        if ts_stale {
            self.refresh_tailscale_cache_async();
        }

        let port = self.http_handle.lock().ok().and_then(|g| g.as_ref().map(|h| h.port));
        let running = port.is_some() && !hipaa_mode;
        let display_port = port.unwrap_or(DEFAULT_MCP_HTTP_PORT);
        let local_url = format!("http://127.0.0.1:{display_port}/mcp");
        let lan_url = lan_ip.map(|ip| format!("http://{ip}:{display_port}/mcp"));

        let rt = self
            .runtime
            .read()
            .map(|g| g.clone())
            .unwrap_or_default();

        let effective_hipaa_blocked = hipaa_mode || (enabled && rt.hipaa_blocked);
        let tunnel_state = if !enabled {
            RemoteMCPTunnelState::Off
        } else if effective_hipaa_blocked {
            RemoteMCPTunnelState::BlockedHipaa
        } else {
            rt.state
        };

        let endpoint_ready = enabled
            && !effective_hipaa_blocked
            && tunnel_state == RemoteMCPTunnelState::Ready
            && running;
        let public_url = if endpoint_ready {
            rt.public_url.clone()
        } else {
            None
        };
        let active_url = if endpoint_ready {
            public_url.clone().unwrap_or_else(|| local_url.clone())
        } else {
            String::new()
        };

        let bearer_token = self.auth.bearer_token();
        let pairing_code = self.auth.pairing_code();
        let secret_path_url = if endpoint_ready && secret_path_enabled && !active_url.is_empty() {
            let trimmed_base = active_url.strip_suffix("/mcp").unwrap_or(&active_url);
            Some(format!("{trimmed_base}/mcp/t/{bearer_token}"))
        } else {
            None
        };

        let cloudflared_installed = detect_cloudflared().is_some();

        let (claude_cli_command, codex_cli_command, http_json_config) = if endpoint_ready {
            build_remote_snippets(&active_url, &bearer_token)
        } else {
            (String::new(), String::new(), String::new())
        };

        let cleanup_warning = self
            .tailscale_cleanup_error
            .read()
            .ok()
            .and_then(|g| g.clone());

        RemoteMCPStatusDTO {
            enabled,
            running,
            port,
            local_url,
            lan_url,
            mode: mode.as_wire().to_string(),
            tunnel_state: tunnel_state.as_wire().to_string(),
            tunnel_detail: rt.detail,
            cleanup_warning,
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
            tailscale_ip: ts_info.tailscale_ip,
            hipaa_blocked: effective_hipaa_blocked,
            oauth_clients: self.auth.oauth_clients_public(),
            claude_cli_command,
            codex_cli_command,
            http_json_config,
        }
    }
}

pub fn build_remote_snippets(active_url: &str, bearer_token: &str) -> (String, String, String) {
    let claude = format!(
        "claude mcp add --transport http resonant {active_url} --header \"Authorization: Bearer {bearer_token}\""
    );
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
    normalize_public_mcp_url_with_options(raw, false)
}

pub fn normalize_public_mcp_url_with_options(
    raw: &str,
    allow_private_http: bool,
) -> Result<NormalizedPublicUrl, String> {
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
    let is_allowed_private_http = allow_private_http && is_private_or_local_host(host);
    let scheme = parsed.scheme();
    if !(scheme == "https" || ((is_local || is_allowed_private_http) && scheme == "http")) {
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
            tailscale_ip: None,
            profile_id: None,
        };
    };
    let backend_state = val
        .get("BackendState")
        .and_then(Value::as_str)
        .unwrap_or("");
    let running = backend_state == "Running";
    let self_obj = val.get("Self");
    let dns_name = self_obj
        .and_then(|s| s.get("DNSName"))
        .and_then(Value::as_str)
        .map(|s| s.trim().trim_end_matches('.').to_string())
        .filter(|s| !s.is_empty());

    let extract_ipv4 = |arr: Option<&Vec<Value>>| -> Option<String> {
        arr?.iter()
            .filter_map(Value::as_str)
            .find(|s| s.parse::<std::net::Ipv4Addr>().is_ok())
            .map(ToOwned::to_owned)
    };
    let tailscale_ip = extract_ipv4(val.get("TailscaleIPs").and_then(Value::as_array)).or_else(|| {
        extract_ipv4(
            self_obj
                .and_then(|s| s.get("TailscaleIPs"))
                .and_then(Value::as_array),
        )
    });

    let self_id = self_obj
        .and_then(|s| s.get("ID"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let public_key = self_obj
        .and_then(|s| s.get("PublicKey"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let profile_id = if let Some(id) = self_id {
        Some(format!("id:{id}"))
    } else if let Some(pk) = public_key {
        Some(format!("key:{pk}"))
    } else {
        dns_name
            .as_deref()
            .map(|dns| format!("dns:{}", dns.to_ascii_lowercase()))
    };

    TailscaleStatusInfo {
        installed: true,
        running,
        dns_name,
        tailscale_ip,
        profile_id,
    }
}

pub fn resolve_lan_host_ip(lan_ip: Option<&str>, ts: &TailscaleStatusInfo) -> Option<String> {
    if let Some(ip) = lan_ip.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(ip.to_string());
    }
    if ts.running {
        return ts.tailscale_ip.clone().filter(|s| !s.trim().is_empty());
    }
    None
}

pub fn select_lan_ipv4_candidate<I>(ips: I) -> Option<String>
where
    I: IntoIterator<Item = Ipv4Addr>,
{
    ips.into_iter()
        .find(|v4| is_rfc1918_ipv4(*v4))
        .map(|v4| v4.to_string())
}

pub fn detect_primary_lan_ipv4() -> Option<String> {
    let mut candidates = Vec::new();
    for target in ["1.1.1.1:80", "192.168.1.1:80", "10.0.0.1:80", "172.16.0.1:80"] {
        let Ok(sock) = UdpSocket::bind("0.0.0.0:0") else {
            continue;
        };
        if sock.connect(target).is_err() {
            continue;
        }
        let Ok(local_addr) = sock.local_addr() else {
            continue;
        };
        let IpAddr::V4(v4) = local_addr.ip() else {
            continue;
        };
        candidates.push(v4);
        if is_rfc1918_ipv4(v4) {
            break;
        }
    }
    select_lan_ipv4_candidate(candidates)
}

fn query_tailscale_status_with(
    runner: &dyn CommandRunner,
    bin: &Path,
    timeout: Duration,
) -> TailscaleStatusInfo {
    let Ok(out) = runner.run(bin, &["status", "--json"], timeout) else {
        return TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: None,
            tailscale_ip: None,
            profile_id: None,
        };
    };
    if !out.success {
        return TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: None,
            tailscale_ip: None,
            profile_id: None,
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

fn extract_recoverable_ports(bytes: &[u8]) -> Vec<u16> {
    let mut ports = HashSet::new();
    ports.insert(DEFAULT_MCP_HTTP_PORT);
    if let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(bytes) {
        if let Some(records) = root.get("records").and_then(Value::as_array) {
            for rec in records {
                if let Some(p) = rec
                    .get("localPort")
                    .and_then(Value::as_u64)
                    .and_then(|v| u16::try_from(v).ok())
                    .filter(|&p| p > 0)
                {
                    ports.insert(p);
                }
            }
        }
        if let Some(retired) = root.get("retiredPorts").and_then(Value::as_array) {
            for entry in retired {
                if let Some(p) = entry
                    .as_u64()
                    .and_then(|v| u16::try_from(v).ok())
                    .filter(|&p| p > 0)
                {
                    ports.insert(p);
                }
            }
        }
    }
    if let Ok(text) = std::str::from_utf8(bytes) {
        let mut rest = text;
        while let Some(idx) = rest.find("\"localPort\"") {
            rest = &rest[idx + "\"localPort\"".len()..];
            let trimmed = rest.trim_start();
            if let Some(after_colon) = trimmed.strip_prefix(':') {
                let digits_start = after_colon.trim_start();
                let digits: String = digits_start
                    .chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect();
                if let Ok(p) = digits.parse::<u16>() {
                    if p > 0 {
                        ports.insert(p);
                    }
                }
            }
        }
        scan_retired_ports_text(text, &mut ports);
    }
    let mut sorted: Vec<u16> = ports.into_iter().collect();
    sorted.sort_unstable();
    sorted
}

fn scan_retired_ports_text(text: &str, ports: &mut HashSet<u16>) {
    let mut rest = text;
    while let Some(idx) = rest.find("\"retiredPorts\"") {
        rest = &rest[idx + "\"retiredPorts\"".len()..];
        let Some(after_colon) = rest.trim_start().strip_prefix(':') else {
            continue;
        };
        let Some(mut inner) = after_colon.trim_start().strip_prefix('[') else {
            continue;
        };
        loop {
            inner = inner.trim_start_matches(|c: char| c.is_ascii_whitespace() || c == ',');
            let digit_len = inner
                .bytes()
                .take_while(|b| b.is_ascii_digit())
                .count();
            if digit_len == 0 {
                break;
            }
            if let Ok(p) = inner[..digit_len].parse::<u16>() {
                if p > 0 {
                    ports.insert(p);
                }
            }
            inner = &inner[digit_len..];
            if !inner.trim_start().starts_with(',') {
                break;
            }
        }
    }
}

fn load_persisted_tailscale_state(state_file_path: &Path) -> LoadedTailscaleState {
    let bytes = match std::fs::read(state_file_path) {
        Ok(b) => b,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return LoadedTailscaleState::Missing;
        }
        Err(err) => {
            return LoadedTailscaleState::Corrupted {
                reason: format!("read failed: {err}"),
                recovered_ports: vec![DEFAULT_MCP_HTTP_PORT],
            };
        }
    };
    let decoded: PersistedTailscaleState = match serde_json::from_slice(&bytes) {
        Ok(d) => d,
        Err(err) => {
            return LoadedTailscaleState::Corrupted {
                reason: format!("invalid JSON: {err}"),
                recovered_ports: extract_recoverable_ports(&bytes),
            };
        }
    };
    if decoded.version != 1 {
        return LoadedTailscaleState::Corrupted {
            reason: format!("unsupported version {}", decoded.version),
            recovered_ports: extract_recoverable_ports(&bytes),
        };
    }
    if decoded.retired_ports.contains(&0) {
        return LoadedTailscaleState::Corrupted {
            reason: "invalid retired port 0".to_string(),
            recovered_ports: extract_recoverable_ports(&bytes),
        };
    }
    let mut records = Vec::new();
    for rec in decoded.records {
        let subcommand: &'static str = match rec.subcommand.as_str() {
            "funnel" => "funnel",
            "serve" => "serve",
            other => {
                return LoadedTailscaleState::Corrupted {
                    reason: format!("unsupported subcommand `{other}`"),
                    recovered_ports: extract_recoverable_ports(&bytes),
                };
            }
        };
        if rec.https_port != TAILSCALE_HTTPS_PORT {
            return LoadedTailscaleState::Corrupted {
                reason: format!("unsupported httpsPort `{}`", rec.https_port),
                recovered_ports: extract_recoverable_ports(&bytes),
            };
        }
        if rec.local_port == 0 || rec.profile_id.trim().is_empty() {
            return LoadedTailscaleState::Corrupted {
                reason: "invalid persisted port or profileId".to_string(),
                recovered_ports: extract_recoverable_ports(&bytes),
            };
        }
        records.push(TailscaleBinding {
            subcommand,
            https_port: TAILSCALE_HTTPS_PORT,
            epoch: 0,
            local_port: rec.local_port,
            profile_id: rec.profile_id.trim().to_string(),
            ownership: rec.ownership,
        });
    }
    let mut retired_ports = decoded.retired_ports;
    retired_ports.sort_unstable();
    retired_ports.dedup();
    LoadedTailscaleState::Loaded {
        bindings: records,
        retired_ports,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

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
            settings_path: None,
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
        assert!(!dto.running);
        assert!(dto.hipaa_blocked);
        assert_eq!(dto.tunnel_state, "blocked_hipaa");
        assert!(dto.public_url.is_none());

        // Start Local mode with custom URL without HIPAA first to prove the HTTP handle actually clears on HIPAA activation.
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: "https://proxy.example.com/mcp".to_string(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: true,
            hipaa_mode: false,
        });
        assert!(mgr.http_handle.lock().unwrap().is_some());
        let active_local = mgr.status_dto(
            true,
            RemoteMCPMode::Local,
            "https://proxy.example.com/mcp",
            true,
            false,
            false,
        );
        assert!(active_local.running);

        // Local mode with a custom reverse-proxy URL must stop the listener and stay blocked when HIPAA turns on.
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: "https://proxy.example.com/mcp".to_string(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: true,
            hipaa_mode: true,
        });
        assert!(mgr.http_handle.lock().unwrap().is_none());
        let local_dto = mgr.status_dto(
            true,
            RemoteMCPMode::Local,
            "https://proxy.example.com/mcp",
            true,
            false,
            true,
        );
        assert!(!local_dto.running);
        assert!(local_dto.hipaa_blocked);
        assert_eq!(local_dto.tunnel_state, "blocked_hipaa");
        assert!(local_dto.public_url.is_none());
        assert!(local_dto.secret_path_url.is_none());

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

    #[test]
    fn lan_mode_snippets_tailscale_ip_and_local_ready_state() {
        assert_eq!(RemoteMCPMode::from_wire("lan"), RemoteMCPMode::Lan);
        assert_eq!(RemoteMCPMode::Lan.as_wire(), "lan");
        assert!(!RemoteMCPMode::Lan.is_tunnel());
        assert!(RemoteMCPMode::Lan.exposes_network());

        let ts_top = parse_tailscale_status_json(
            r#"{"BackendState":"Running","TailscaleIPs":["fd7a:115c:a1e0::1","100.122.15.2"],"Self":{"DNSName":"box.tailadddfd.ts.net."}}"#,
        );
        assert!(ts_top.running);
        assert_eq!(ts_top.tailscale_ip.as_deref(), Some("100.122.15.2"));
        assert_eq!(ts_top.dns_name.as_deref(), Some("box.tailadddfd.ts.net"));

        let ts_node = parse_tailscale_status_json(
            r#"{"BackendState":"Running","Self":{"DNSName":"mac.tailnet.ts.net.","TailscaleIPs":["100.99.88.77"]}}"#,
        );
        assert_eq!(ts_node.tailscale_ip.as_deref(), Some("100.99.88.77"));

        let lan_norm =
            normalize_public_mcp_url_with_options("http://192.168.1.50:19223", true).unwrap();
        assert_eq!(lan_norm.origin, "http://192.168.1.50:19223");
        assert_eq!(lan_norm.mcp_url, "http://192.168.1.50:19223/mcp");
        assert!(normalize_public_mcp_url("http://192.168.1.50:19223").is_err());

        let (claude, codex, json_cfg) =
            build_remote_snippets("http://192.168.1.50:19223/mcp", "rsk_secret_123");
        assert!(claude.contains(r#"--header "Authorization: Bearer rsk_secret_123""#));
        assert!(codex.contains("http://192.168.1.50:19223/mcp"));
        assert!(json_cfg.contains("Bearer rsk_secret_123"));

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let mgr = Arc::new(RemoteMCPManager::new(dir.path(), rt.handle().clone()).unwrap());
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: true,
            hipaa_mode: false,
        });
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", true, false, false);
        assert!(local_dto.running);
        assert_eq!(local_dto.tunnel_state, "ready");
        let secret_url = local_dto.secret_path_url.as_deref().unwrap();
        assert!(secret_url.contains("/mcp/t/"));
        assert!(!secret_url.contains("/mcp/mcp/"));

        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Lan,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: true,
        });
        let hipaa_lan = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, true);
        assert!(hipaa_lan.hipaa_blocked);
        assert_eq!(hipaa_lan.tunnel_state, "blocked_hipaa");
        assert!(hipaa_lan.secret_path_url.is_none());
        assert!(hipaa_lan.claude_cli_command.is_empty());
        assert!(hipaa_lan.codex_cli_command.is_empty());
        assert!(hipaa_lan.http_json_config.is_empty());

        let stopped_ts = TailscaleStatusInfo {
            installed: true,
            running: false,
            dns_name: Some("box.tailnet.ts.net".to_string()),
            tailscale_ip: Some("100.122.15.2".to_string()),
            profile_id: None,
        };
        assert_eq!(resolve_lan_host_ip(None, &stopped_ts), None);
        let running_ts = TailscaleStatusInfo {
            running: true,
            ..stopped_ts
        };
        assert_eq!(
            resolve_lan_host_ip(None, &running_ts).as_deref(),
            Some("100.122.15.2")
        );
        assert_eq!(
            resolve_lan_host_ip(Some("192.168.1.42"), &running_ts).as_deref(),
            Some("192.168.1.42")
        );
        mgr.shutdown();
    }

    #[test]
    fn retired_http_socket_aborts_incomplete_requests_across_mode_and_hipaa_transitions() {
        use std::io::{Read, Write};
        use std::net::TcpStream as StdTcpStream;

        let rt = tokio::runtime::Runtime::new().unwrap();
        let make_cfg = |dir: &Path, enabled: bool, mode: RemoteMCPMode, hipaa_mode: bool| {
            RemoteMCPSyncConfig {
                dot_resonant_dir: dir.to_path_buf(),
                db_path: dir.join("db.sqlite"),
                archive_dir: dir.to_path_buf(),
                settings_path: None,
                enabled,
                mode,
                custom_public_url: String::new(),
                cloudflare_tunnel_token: None,
                secret_path_enabled: false,
                hipaa_mode,
            }
        };

        let transitions = [
            ("local", RemoteMCPMode::Local, true, false),
            ("disabled", RemoteMCPMode::Local, false, false),
            ("hipaa", RemoteMCPMode::CloudflareQuick, true, true),
        ];
        for (_label, next_mode, next_enabled, next_hipaa) in transitions {
            let dir = tempfile::tempdir().unwrap();
            let mgr = Arc::new(RemoteMCPManager::new(dir.path(), rt.handle().clone()).unwrap());
            let mut handle_guard = mgr.http_handle.lock().unwrap();
            let handle = start_mcp_http_server_on(
                MCPHttpConfig {
                    dot_resonant_dir: dir.path().to_path_buf(),
                    db_path: dir.path().join("db.sqlite"),
                    archive_dir: dir.path().to_path_buf(),
                    settings_path: None,
                    hipaa_mode: false,
                    secret_path_enabled: false,
                    bind_all_interfaces: true,
                    public_origin: None,
                    port: 0,
                    auth: Arc::clone(&mgr.auth),
                    on_clients_changed: Arc::new(|| {}),
                },
                rt.handle(),
            )
            .unwrap();
            let port = handle.port;
            *handle_guard = Some(handle);
            drop(handle_guard);

            // Positive control: complete authenticated request returns 200 before transition.
            let control_body = br#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#;
            let mut control = StdTcpStream::connect(("127.0.0.1", port)).unwrap();
            control
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let control_req = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-API-Key: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                mgr.auth.bearer_token(),
                control_body.len()
            );
            control.write_all(control_req.as_bytes()).unwrap();
            control.write_all(control_body).unwrap();
            control.flush().unwrap();
            let mut control_buf = [0u8; 512];
            let n_control = control.read(&mut control_buf).unwrap();
            let control_reply = String::from_utf8_lossy(&control_buf[..n_control]);
            assert!(
                control_reply.starts_with("HTTP/1.1 200"),
                "expected positive control 200 before transition, got: {control_reply}"
            );

            let part1 = r#"{"jsonrpc":"2.0","id":1,"#;
            let part2 = r#""method":"tools/list"}"#;
            let total_len = part1.len() + part2.len();
            let mut client = StdTcpStream::connect(("127.0.0.1", port)).unwrap();
            client
                .set_read_timeout(Some(Duration::from_millis(500)))
                .unwrap();
            let partial = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-API-Key: {}\r\nContent-Type: application/json\r\nContent-Length: {total_len}\r\n\r\n{part1}",
                mgr.auth.bearer_token()
            );
            client.write_all(partial.as_bytes()).unwrap();
            client.flush().unwrap();
            std::thread::sleep(Duration::from_millis(30));

            mgr.sync(make_cfg(dir.path(), next_enabled, next_mode, next_hipaa));

            let _ = client.write_all(part2.as_bytes());
            let _ = client.flush();
            let mut buf = [0u8; 256];
            let read_res = client.read(&mut buf);
            let reply = match read_res {
                Ok(n) => String::from_utf8_lossy(&buf[..n]).to_string(),
                Err(_) => String::new(),
            };
            assert!(
                !reply.starts_with("HTTP/1.1 200"),
                "old wildcard socket must not serve 200 after transition, got: {reply}"
            );
            mgr.shutdown();
        }
    }

    fn mock_serve_status_stdout(proxy_url: Option<&str>) -> Vec<u8> {
        match proxy_url {
            Some(url) => format!(
                r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"box.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"{url}"}}}}}}}}}}"#
            )
            .into_bytes(),
            None => br#"{}"#.to_vec(),
        }
    }

    struct ResetBoolOnDrop(Arc<std::sync::atomic::AtomicBool>, bool);
    impl Drop for ResetBoolOnDrop {
        fn drop(&mut self) {
            self.0.store(self.1, Ordering::SeqCst);
        }
    }

    #[test]
    fn delayed_tailscale_activation_tears_down_when_superseded_by_local_or_serve() {
        use std::sync::atomic::AtomicBool;

        struct FakeRunner {
            commands: Arc<Mutex<Vec<Vec<String>>>>,
            hold_funnel: Arc<AtomicBool>,
            funnel_entered: Arc<AtomicBool>,
            proxy_url: Arc<Mutex<Option<String>>>,
        }

        impl CommandRunner for FakeRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                self.commands
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                }
                if args.first().copied() == Some("funnel") && args.contains(&"--bg") {
                    self.funnel_entered.store(true, Ordering::SeqCst);
                    while self.hold_funnel.load(Ordering::SeqCst) {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                }
                if args.last().copied() == Some("off") {
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let make_cfg = |dir: &Path, mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.to_path_buf(),
            db_path: dir.join("db.sqlite"),
            archive_dir: dir.to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        // Case 1: Funnel -> Local while `funnel --bg` is running in the background.
        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir1 = tempfile::tempdir().unwrap();
        let runner1 = Arc::new(FakeRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            hold_funnel: Arc::new(AtomicBool::new(true)),
            funnel_entered: Arc::new(AtomicBool::new(false)),
            proxy_url: Arc::new(Mutex::new(None)),
        });
        let mgr1 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir1.path(),
                rt.handle().clone(),
                runner1.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let _hold1_guard = ResetBoolOnDrop(Arc::clone(&runner1.hold_funnel), false);
        mgr1.sync(make_cfg(dir1.path(), RemoteMCPMode::TailscaleFunnel));
        for _ in 0..500 {
            if runner1.funnel_entered.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(runner1.funnel_entered.load(Ordering::SeqCst));

        mgr1.sync(make_cfg(dir1.path(), RemoteMCPMode::Local));
        runner1.hold_funnel.store(false, Ordering::SeqCst);
        for _ in 0..500 {
            if runner1.commands.lock().unwrap().len() >= 2 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let cmds1 = runner1.commands.lock().unwrap().clone();
        assert_eq!(cmds1.len(), 2, "expected funnel --bg then funnel off, got {cmds1:?}");
        assert_eq!(cmds1[0][0], "funnel");
        assert!(cmds1[0].contains(&"--bg".to_string()));
        assert_eq!(cmds1[1], vec!["funnel", "--https=8443", "off"]);
        let dto1 = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(dto1.tunnel_state, "ready");
        mgr1.shutdown();

        // Case 2: Funnel -> Serve while `funnel --bg` is running in the background.
        let dir2 = tempfile::tempdir().unwrap();
        let runner2 = Arc::new(FakeRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            hold_funnel: Arc::new(AtomicBool::new(true)),
            funnel_entered: Arc::new(AtomicBool::new(false)),
            proxy_url: Arc::new(Mutex::new(None)),
        });
        let mgr2 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir2.path(),
                rt.handle().clone(),
                runner2.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let _hold2_guard = ResetBoolOnDrop(Arc::clone(&runner2.hold_funnel), false);
        mgr2.sync(make_cfg(dir2.path(), RemoteMCPMode::TailscaleFunnel));
        for _ in 0..500 {
            if runner2.funnel_entered.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(runner2.funnel_entered.load(Ordering::SeqCst));
        mgr2.sync(make_cfg(dir2.path(), RemoteMCPMode::TailscaleServe));
        runner2.hold_funnel.store(false, Ordering::SeqCst);
        for _ in 0..500 {
            let ready = mgr2
                .status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false)
                .tunnel_state
                == "ready";
            if runner2.commands.lock().unwrap().len() >= 3 && ready {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let cmds2 = runner2.commands.lock().unwrap().clone();
        assert_eq!(cmds2.len(), 3, "expected funnel --bg, funnel off, serve --bg, got {cmds2:?}");
        assert_eq!(cmds2[0][0], "funnel");
        assert_eq!(cmds2[1], vec!["funnel", "--https=8443", "off"]);
        assert_eq!(cmds2[2][0], "serve");
        mgr2.shutdown();
    }

    #[test]
    fn slow_tailscale_probe_does_not_block_hipaa_or_disable_from_revoking_lan_socket() {
        use std::sync::atomic::AtomicBool;

        struct HangingProbeRunner {
            probe_entered: Arc<AtomicBool>,
            release_probe: Arc<AtomicBool>,
        }

        impl CommandRunner for HangingProbeRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    self.probe_entered.store(true, Ordering::SeqCst);
                    while !self.release_probe.load(Ordering::SeqCst) {
                        std::thread::sleep(Duration::from_millis(10));
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let runner = Arc::new(HangingProbeRunner {
            probe_entered: Arc::new(AtomicBool::new(false)),
            release_probe: Arc::new(AtomicBool::new(false)),
        });
        let has_lan = Arc::new(AtomicBool::new(true));
        let lan_flag = Arc::clone(&has_lan);
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(move || {
                    if lan_flag.load(Ordering::SeqCst) {
                        Some("192.168.1.42".to_string())
                    } else {
                        None
                    }
                }),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let _probe_guard = ResetBoolOnDrop(Arc::clone(&runner.release_probe), true);

        let make_cfg = |enabled: bool, mode: RemoteMCPMode, hipaa_mode: bool| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode,
        };

        // Start LAN while LAN interface exists (wildcard socket active + background Tailscale probe starts & hangs).
        mgr.sync(make_cfg(true, RemoteMCPMode::Lan, false));
        assert!(mgr.is_binding_all_interfaces());
        for _ in 0..50 {
            if runner.probe_entered.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(runner.probe_entered.load(Ordering::SeqCst));

        // Enabling HIPAA or disabling must complete rapidly without waiting for the stalled probe and revoke wildcard immediately.
        let t0 = Instant::now();
        mgr.sync(make_cfg(true, RemoteMCPMode::Lan, true));
        assert!(t0.elapsed() < Duration::from_secs(2));
        assert!(!mgr.is_binding_all_interfaces());

        let t1 = Instant::now();
        mgr.sync(make_cfg(false, RemoteMCPMode::Lan, false));
        assert!(t1.elapsed() < Duration::from_secs(2));
        assert!(!mgr.is_binding_all_interfaces());

        runner.release_probe.store(true, Ordering::SeqCst);
        mgr.shutdown();
    }

    #[test]
    fn lan_watcher_handles_disconnect_ip_change_and_reconnect() {
        use std::sync::atomic::AtomicUsize;

        struct NoTailscaleRunner;
        impl CommandRunner for NoTailscaleRunner {
            fn run(
                &self,
                _bin: &Path,
                _args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                Ok(CapturedCommandOutput {
                    success: false,
                    status_desc: "exit code: 1".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let current_ip = Arc::new(Mutex::new(Some("192.168.1.42".to_string())));
        let ip_reader = Arc::clone(&current_ip);
        let notify_count = Arc::new(AtomicUsize::new(0));
        let notify_counter = Arc::clone(&notify_count);
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                Arc::new(NoTailscaleRunner),
                Arc::new(move || ip_reader.lock().unwrap().clone()),
                Arc::new(|| None),
                Duration::from_millis(30),
            )
            .unwrap(),
        );
        mgr.set_on_changed(Arc::new(move || {
            notify_counter.fetch_add(1, Ordering::SeqCst);
        }));

        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Lan,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        assert!(mgr.is_binding_all_interfaces());
        let initial = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert!(initial.active_url.contains("192.168.1.42"));

        // Address replacement (e.g., DHCP swap) updates URL and emits change notification without status polling.
        notify_count.store(0, Ordering::SeqCst);
        *current_ip.lock().unwrap() = Some("192.168.1.99".to_string());
        for _ in 0..100 {
            if notify_count.load(Ordering::SeqCst) >= 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(notify_count.load(Ordering::SeqCst) >= 1);
        let replaced = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert!(replaced.active_url.contains("192.168.1.99"));

        // Disconnection closes wildcard socket, enters Error, and suppresses credentials.
        let before_disconnect = notify_count.load(Ordering::SeqCst);
        *current_ip.lock().unwrap() = None;
        for _ in 0..100 {
            if !mgr.is_binding_all_interfaces()
                && notify_count.load(Ordering::SeqCst) > before_disconnect
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(!mgr.is_binding_all_interfaces());
        assert!(notify_count.load(Ordering::SeqCst) > before_disconnect);
        let disconnected = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert_eq!(disconnected.tunnel_state, "error");
        assert!(disconnected.active_url.is_empty());
        assert!(disconnected.claude_cli_command.is_empty());

        // Reconnection re-binds wildcard, returns Ready, and publishes the new address.
        let before_reconnect = notify_count.load(Ordering::SeqCst);
        *current_ip.lock().unwrap() = Some("10.0.5.7".to_string());
        for _ in 0..100 {
            if mgr.is_binding_all_interfaces()
                && notify_count.load(Ordering::SeqCst) > before_reconnect
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(mgr.is_binding_all_interfaces());
        assert!(notify_count.load(Ordering::SeqCst) > before_reconnect);
        let reconnected = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert_eq!(reconnected.tunnel_state, "ready");
        assert!(reconnected.active_url.contains("10.0.5.7"));
        mgr.shutdown();
    }

    #[test]
    fn funnel_teardown_retires_forwarded_port_across_delayed_failed_and_timed_out_off() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::atomic::AtomicBool;

        enum OffBehavior {
            Hold,
            FailExit,
            Timeout,
            Ok,
        }

        struct FunnelRunner {
            commands: Arc<Mutex<Vec<Vec<String>>>>,
            hold_off: Arc<AtomicBool>,
            off_behavior: Arc<Mutex<OffBehavior>>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for FunnelRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                self.commands
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                }
                if args.last().copied() == Some("off") {
                    let mode = match *self.off_behavior.lock().unwrap() {
                        OffBehavior::Hold => 0,
                        OffBehavior::FailExit => 1,
                        OffBehavior::Timeout => 2,
                        OffBehavior::Ok => 3,
                    };
                    match mode {
                        0 => {
                            while self.hold_off.load(Ordering::SeqCst) {
                                std::thread::sleep(Duration::from_millis(5));
                            }
                        }
                        1 => {
                            return Ok(CapturedCommandOutput {
                                success: false,
                                status_desc: "exit code: 1".to_string(),
                                stdout: Vec::new(),
                                stderr: b"tailscaled unreachable".to_vec(),
                            });
                        }
                        2 => {
                            return Err(io::Error::new(
                                io::ErrorKind::TimedOut,
                                "tailscale off timed out",
                            ));
                        }
                        _ => {}
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let make_cfg = |dir: &Path, mode: RemoteMCPMode, hipaa: bool| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.to_path_buf(),
            db_path: dir.join("db.sqlite"),
            archive_dir: dir.to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: hipaa,
        };

        let rt = tokio::runtime::Runtime::new().unwrap();

        // 1. Delayed `funnel off` when switching Funnel -> Local immediately kills forwarded port and moves Local to a new port.
        let dir1 = tempfile::tempdir().unwrap();
        let fixed_port = {
            let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let runner1 = Arc::new(FunnelRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            hold_off: Arc::new(AtomicBool::new(true)),
            off_behavior: Arc::new(Mutex::new(OffBehavior::Hold)),
            proxy_url: Mutex::new(None),
        });
        let mgr1 = Arc::new(
            RemoteMCPManager::build(
                dir1.path(),
                rt.handle().clone(),
                runner1.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );
        let _hold_off_guard = ResetBoolOnDrop(Arc::clone(&runner1.hold_off), false);
        mgr1.sync(make_cfg(dir1.path(), RemoteMCPMode::TailscaleFunnel, false));
        let mut forwarded_port = None;
        for _ in 0..100 {
            let s = mgr1.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "ready" {
                forwarded_port = s.port;
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let forwarded_port = forwarded_port.expect("funnel should become ready with bound port");
        assert_eq!(forwarded_port, fixed_port);
        assert!(StdTcpStream::connect(("127.0.0.1", forwarded_port)).is_ok());

        // Switching to Local while `funnel off` is blocked retires `forwarded_port` immediately.
        mgr1.sync(make_cfg(dir1.path(), RemoteMCPMode::Local, false));
        assert!(
            StdTcpStream::connect(("127.0.0.1", forwarded_port)).is_err(),
            "old Funnel target port {forwarded_port} must be closed immediately even before `off` completes"
        );
        let local_dto = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(local_dto.tunnel_state, "ready");
        assert_ne!(local_dto.port, Some(forwarded_port));
        runner1.hold_off.store(false, Ordering::SeqCst);
        for _ in 0..100 {
            if runner1
                .commands
                .lock()
                .unwrap()
                .iter()
                .any(|c| c.last().map(String::as_str) == Some("off"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        mgr1.shutdown();

        // 2. Unsuccessful (exit 1) `funnel off` on Funnel -> Local surfaces warning, retains cleanup ownership, and retries on shutdown.
        let dir2 = tempfile::tempdir().unwrap();
        let runner2 = Arc::new(FunnelRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            hold_off: Arc::new(AtomicBool::new(false)),
            off_behavior: Arc::new(Mutex::new(OffBehavior::FailExit)),
            proxy_url: Mutex::new(None),
        });
        let mgr2 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir2.path(),
                rt.handle().clone(),
                runner2.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr2.sync(make_cfg(dir2.path(), RemoteMCPMode::TailscaleFunnel, false));
        for _ in 0..100 {
            if mgr2
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let port2 = mgr2
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .unwrap();
        mgr2.sync(make_cfg(dir2.path(), RemoteMCPMode::Local, false));
        assert!(StdTcpStream::connect(("127.0.0.1", port2)).is_err());
        let mut warn_seen = false;
        for _ in 0..100 {
            let s = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.cleanup_warning
                .as_deref()
                .is_some_and(|d| d.contains("tailscaled unreachable"))
            {
                warn_seen = true;
                assert_ne!(s.port, Some(port2));
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(warn_seen, "expected failed tailscale off warning in status_dto");

        // Recovering tailscale CLI lets shutdown retry and finish retained cleanup.
        *runner2.off_behavior.lock().unwrap() = OffBehavior::Ok;
        mgr2.shutdown();
        let off_count = runner2
            .commands
            .lock()
            .unwrap()
            .iter()
            .filter(|c| c.last().map(String::as_str) == Some("off"))
            .count();
        assert!(off_count >= 2, "expected retained failed cleanup to be retried, got {off_count}");

        // 3. Timed-out `funnel off` on Funnel -> HIPAA retires old port and surfaces warning.
        let dir3 = tempfile::tempdir().unwrap();
        let runner3 = Arc::new(FunnelRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            hold_off: Arc::new(AtomicBool::new(false)),
            off_behavior: Arc::new(Mutex::new(OffBehavior::Timeout)),
            proxy_url: Mutex::new(None),
        });
        let mgr3 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir3.path(),
                rt.handle().clone(),
                runner3.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr3.sync(make_cfg(dir3.path(), RemoteMCPMode::TailscaleFunnel, false));
        for _ in 0..100 {
            if mgr3
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let port3 = mgr3
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .unwrap();
        mgr3.sync(make_cfg(dir3.path(), RemoteMCPMode::Local, true));
        assert!(StdTcpStream::connect(("127.0.0.1", port3)).is_err());
        let mut timeout_warn_seen = false;
        for _ in 0..100 {
            let s = mgr3.status_dto(true, RemoteMCPMode::Local, "", false, false, true);
            if s.cleanup_warning
                .as_deref()
                .is_some_and(|d| d.contains("timed out"))
            {
                timeout_warn_seen = true;
                assert_ne!(s.port, Some(port3));
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(timeout_warn_seen, "expected timed-out off warning in HIPAA status_dto");
        mgr3.shutdown();
    }

    #[test]
    fn stale_queued_tailscale_cleanup_after_newer_serve_does_not_disable_newer_serve() {
        struct RecordingRunner {
            commands: Arc<Mutex<Vec<Vec<String>>>>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for RecordingRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                self.commands
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                }
                if args.last().copied() == Some("off") {
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let runner = Arc::new(RecordingRunner {
            commands: Arc::new(Mutex::new(Vec::new())),
            proxy_url: Mutex::new(None),
        });
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::TailscaleServe,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let current_epoch = mgr.generation.load(Ordering::SeqCst);
        let cmd_count_before = runner.commands.lock().unwrap().len();

        // Simulate stale cleanup queued from an older generation of `serve` running after newer `serve` is ready.
        RemoteMCPManager::enqueue_pending_cleanup(
            &mgr.pending_tailscale_cleanups,
            TailscaleBinding {
                subcommand: "serve",
                https_port: TAILSCALE_HTTPS_PORT,
                epoch: current_epoch.saturating_sub(1),
                local_port: 19223,
                profile_id: "dns:win.tailnet.ts.net".to_string(),
                ownership: TailscaleBindingOwnership::Verified,
            },
        );
        RemoteMCPManager::teardown_stale_tailscale_blocking(
            &mgr.tailscale_op_lock,
            &mgr.generation,
            &mgr.tailscale_binding,
            &mgr.pending_tailscale_cleanups,
            &mgr.retired_forwarded_ports,
            &mgr.unverified_retired_ports,
            &mgr.tailscale_cleanup_error,
            &mgr.tailscale_state_unreadable,
            &mgr.state_file_path,
            &mgr.state_file_lock,
            &mgr.tailscale_detector,
            &mgr.runner,
            None,
        );

        let cmd_count_after = runner.commands.lock().unwrap().len();
        assert_eq!(
            cmd_count_after, cmd_count_before,
            "stale cleanup for same subcommand must not execute `serve off` against newer active Serve"
        );
        assert!(mgr.is_tunnel_process_alive(RemoteMCPMode::TailscaleServe));
        mgr.shutdown();
    }

    #[test]
    fn select_lan_ipv4_candidate_rejects_public_and_prefers_private_on_mixed_hosts() {
        assert_eq!(
            select_lan_ipv4_candidate(["8.8.8.8".parse().unwrap(), "198.51.100.10".parse().unwrap()]),
            None
        );
        assert_eq!(
            select_lan_ipv4_candidate([
                "127.0.0.1".parse().unwrap(),
                "169.254.1.2".parse().unwrap(),
                "100.122.15.2".parse().unwrap(),
            ]),
            None
        );
        assert_eq!(
            select_lan_ipv4_candidate(["8.8.8.8".parse().unwrap(), "192.168.1.42".parse().unwrap()]),
            Some("192.168.1.42".to_string())
        );
        assert_eq!(
            select_lan_ipv4_candidate(["1.1.1.1".parse().unwrap(), "10.0.2.15".parse().unwrap()]),
            Some("10.0.2.15".to_string())
        );
        assert_eq!(
            select_lan_ipv4_candidate(["203.0.113.5".parse().unwrap(), "172.16.4.8".parse().unwrap()]),
            Some("172.16.4.8".to_string())
        );
    }

    #[test]
    fn lan_watcher_emits_change_on_tailscale_updates_even_with_constant_lan_ip() {
        use std::sync::atomic::AtomicUsize;

        struct DynamicTailscaleRunner {
            status_json: Arc<Mutex<String>>,
        }

        impl CommandRunner for DynamicTailscaleRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = self.status_json.lock().unwrap().clone();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let status_json = Arc::new(Mutex::new(
            r#"{"BackendState":"Running","TailscaleIPs":["100.64.0.10"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#
                .to_string(),
        ));
        let notify_count = Arc::new(AtomicUsize::new(0));
        let notify_counter = Arc::clone(&notify_count);
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                Arc::new(DynamicTailscaleRunner {
                    status_json: Arc::clone(&status_json),
                }),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_millis(30),
            )
            .unwrap(),
        );
        mgr.set_on_changed(Arc::new(move || {
            notify_counter.fetch_add(1, Ordering::SeqCst);
        }));

        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Lan,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::Lan, "", false, false, false)
                .tailscale_ip
                .as_deref()
                == Some("100.64.0.10")
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }

        // Replace Tailscale IP while constant LAN IP 192.168.1.42 stays connected.
        let before_swap = notify_count.load(Ordering::SeqCst);
        *status_json.lock().unwrap() =
            r#"{"BackendState":"Running","TailscaleIPs":["100.64.0.22"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#
                .to_string();
        for _ in 0..100 {
            if notify_count.load(Ordering::SeqCst) > before_swap {
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(notify_count.load(Ordering::SeqCst) > before_swap);
        let swapped = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert_eq!(swapped.tailscale_ip.as_deref(), Some("100.64.0.22"));
        assert!(swapped.active_url.contains("192.168.1.42"));

        // Disconnect Tailscale while constant LAN IP stays connected.
        let before_disconnect = notify_count.load(Ordering::SeqCst);
        *status_json.lock().unwrap() = r#"{"BackendState":"Stopped"}"#.to_string();
        for _ in 0..100 {
            if notify_count.load(Ordering::SeqCst) > before_disconnect {
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(notify_count.load(Ordering::SeqCst) > before_disconnect);
        let disconnected = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert!(!disconnected.tailscale_running);
        assert_eq!(disconnected.tailscale_ip, None);

        // Reconnect Tailscale with new IP while constant LAN IP stays connected.
        let before_reconnect = notify_count.load(Ordering::SeqCst);
        *status_json.lock().unwrap() =
            r#"{"BackendState":"Running","TailscaleIPs":["100.64.0.33"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#
                .to_string();
        for _ in 0..100 {
            if notify_count.load(Ordering::SeqCst) > before_reconnect {
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(notify_count.load(Ordering::SeqCst) > before_reconnect);
        let reconnected = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);
        assert!(reconnected.tailscale_running);
        assert_eq!(reconnected.tailscale_ip.as_deref(), Some("100.64.0.33"));
        mgr.shutdown();
    }

    #[test]
    fn persisted_tailscale_cleanup_survives_manager_restart_and_avoids_rebinding_port() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::atomic::AtomicUsize;

        struct PersistRunner {
            fail_off: AtomicBool,
            off_calls: AtomicUsize,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for PersistRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    if self.fail_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"tailscale off failed before restart".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let fixed_port = {
            let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let runner = Arc::new(PersistRunner {
            fail_off: AtomicBool::new(true),
            off_calls: AtomicUsize::new(0),
            proxy_url: Mutex::new(None),
        });
        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        let mgr1 = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );
        mgr1.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..100 {
            if mgr1
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            mgr1.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .port,
            Some(fixed_port)
        );
        mgr1.sync(make_cfg(RemoteMCPMode::Local));
        for _ in 0..100 {
            if runner.off_calls.load(Ordering::SeqCst) >= 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        mgr1.shutdown();
        drop(mgr1);

        let state_file = dir.path().join("mcp-tailscale-state.json");
        assert!(state_file.exists(), "expected persisted tailscale state file");

        // Fresh manager on same dir must load retired port before binding Local on `fixed_port`.
        let offs_before_restart = runner.off_calls.load(Ordering::SeqCst);
        let mgr2 = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );
        let initial_dto = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(initial_dto.cleanup_warning.is_some());
        mgr2.sync(make_cfg(RemoteMCPMode::Local));
        assert!(StdTcpStream::connect(("127.0.0.1", fixed_port)).is_err());
        for _ in 0..200 {
            let s = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if runner.off_calls.load(Ordering::SeqCst) > offs_before_restart
                && s.tunnel_state == "ready"
                && s.cleanup_warning
                    .as_deref()
                    .is_some_and(|w| w.contains("tailscale off failed"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let local_dto = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(local_dto.tunnel_state, "ready");
        assert_ne!(local_dto.port, Some(fixed_port));
        assert!(local_dto
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("tailscale off failed")));

        runner.fail_off.store(false, Ordering::SeqCst);
        mgr2.shutdown();
        assert!(
            !state_file.exists(),
            "persisted tailscale state file should be removed after successful cleanup"
        );
    }

    #[test]
    fn tailscale_activation_timeout_closes_listener_and_retains_cleanup() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::atomic::AtomicUsize;

        struct TimeoutActivationRunner {
            off_calls: AtomicUsize,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for TimeoutActivationRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    return Ok(CapturedCommandOutput {
                        success: false,
                        status_desc: "exit code: 1".to_string(),
                        stdout: Vec::new(),
                        stderr: b"off cleanup denied".to_vec(),
                    });
                }
                if args.first().copied() == Some("funnel") && args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "activation timed out",
                    ));
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let fixed_port = {
            let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let runner = Arc::new(TimeoutActivationRunner {
            off_calls: AtomicUsize::new(0),
            proxy_url: Mutex::new(None),
        });
        let mgr = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );

        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..100 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "error"
                && s.cleanup_warning
                    .as_deref()
                    .is_some_and(|w| w.contains("off cleanup denied"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let err_dto = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
        assert_eq!(err_dto.tunnel_state, "error");
        assert!(!err_dto.running, "forwarded HTTP listener must stop after activation timeout");
        assert!(StdTcpStream::connect(("127.0.0.1", fixed_port)).is_err());
        assert!(err_dto
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("off cleanup denied")));

        mgr.sync(make_cfg(RemoteMCPMode::Local));
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(local_dto.tunnel_state, "ready");
        assert_ne!(local_dto.port, Some(fixed_port));
        mgr.shutdown();
    }

    #[test]
    fn tailscale_activation_nonzero_exit_closes_listener_and_retains_cleanup() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::atomic::AtomicUsize;

        struct NonzeroActivationRunner {
            fail_off: AtomicBool,
            off_calls: AtomicUsize,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for NonzeroActivationRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"ID":"node-nz","DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    if self.fail_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"off cleanup denied".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: Vec::new(),
                        stderr: Vec::new(),
                    });
                }
                if args.first().copied() == Some("funnel") && args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                    return Ok(CapturedCommandOutput {
                        success: false,
                        status_desc: "exit code: 1".to_string(),
                        stdout: Vec::new(),
                        stderr: b"funnel background exited nonzero".to_vec(),
                    });
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let fixed_port = {
            let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let runner = Arc::new(NonzeroActivationRunner {
            fail_off: AtomicBool::new(true),
            off_calls: AtomicUsize::new(0),
            proxy_url: Mutex::new(None),
        });
        let mgr = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );

        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..200 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "error"
                && s.cleanup_warning
                    .as_deref()
                    .is_some_and(|w| w.contains("off cleanup denied"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let err_dto = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
        assert_eq!(err_dto.tunnel_state, "error");
        assert!(
            !err_dto.running,
            "forwarded HTTP listener must stop after nonzero activation exit"
        );
        assert!(StdTcpStream::connect(("127.0.0.1", fixed_port)).is_err());
        assert!(err_dto
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("off cleanup denied")));
        let state_file = dir.path().join("mcp-tailscale-state.json");
        let persisted = std::fs::read_to_string(&state_file).unwrap();
        assert!(persisted.contains("\"uncertain\""));

        mgr.sync(make_cfg(RemoteMCPMode::Local));
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(local_dto.tunnel_state, "ready");
        assert_ne!(local_dto.port, Some(fixed_port));

        runner.fail_off.store(false, Ordering::SeqCst);
        mgr.shutdown();
        assert!(!state_file.exists());
    }

    #[test]
    fn tailscale_activation_boundary_race_rejects_stale_publish() {
        use std::sync::Condvar;

        struct Gate {
            lock: Mutex<(bool, bool)>,
            cv: Condvar,
        }

        struct ReleaseGateOnDrop(Arc<Gate>);
        impl Drop for ReleaseGateOnDrop {
            fn drop(&mut self) {
                if let Ok(mut st) = self.0.lock.lock() {
                    st.1 = true;
                    self.0.cv.notify_all();
                }
            }
        }

        struct NoActivationRunner {
            cmds: Arc<Mutex<Vec<Vec<String>>>>,
        }

        impl CommandRunner for NoActivationRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                self.cmds
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let cmds = Arc::new(Mutex::new(Vec::new()));
        let gate = Arc::new(Gate {
            lock: Mutex::new((false, false)),
            cv: Condvar::new(),
        });
        let _gate_release = ReleaseGateOnDrop(Arc::clone(&gate));
        let hook_gate = Arc::clone(&gate);

        let mut mgr_inner = RemoteMCPManager::new_with_hooks(
            dir.path(),
            rt.handle().clone(),
            Arc::new(NoActivationRunner {
                cmds: Arc::clone(&cmds),
            }),
            Arc::new(|| Some("192.168.1.42".to_string())),
            Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
            Duration::from_secs(60),
        )
        .unwrap();
        mgr_inner.before_tailscale_publish = Some(Arc::new(move || {
            let mut st = hook_gate.lock.lock().unwrap();
            st.0 = true;
            hook_gate.cv.notify_all();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.1 {
                let rem = deadline.saturating_duration_since(Instant::now());
                if rem.is_zero() {
                    break;
                }
                let (next, _) = hook_gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }));
        let mgr = Arc::new(mgr_inner);

        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));

        // Wait until start_tailscale has passed its pre-lock generation check and reached the publish lock boundary.
        {
            let mut st = gate.lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.0 {
                let rem = deadline.saturating_duration_since(Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for before_tailscale_publish hook");
                let (next, _) = gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }

        // Switch to Local while start_tailscale sits at the publish boundary, then release it.
        mgr.sync(make_cfg(RemoteMCPMode::Local));
        {
            let mut st = gate.lock.lock().unwrap();
            st.1 = true;
            gate.cv.notify_all();
        }

        // Acquire/release tailscale_op_lock to confirm the blocked worker exited cleanly.
        {
            let _op = mgr.tailscale_op_lock.lock().unwrap();
        }
        assert!(
            cmds.lock().unwrap().is_empty(),
            "stale funnel worker must not launch tailscale after Local superseded generation"
        );
        assert!(
            mgr.tailscale_binding.lock().unwrap().is_none(),
            "stale worker must not publish tailscale_binding"
        );
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(local_dto.tunnel_state, "ready");
        assert!(local_dto.running);
        mgr.shutdown();
    }

    #[test]
    fn corrupted_or_unsupported_tailscale_state_blocks_http_until_recovered() {
        use std::sync::atomic::AtomicUsize;

        struct RecoveryRunner {
            allow_off: AtomicBool,
            off_cleared: AtomicBool,
            off_calls: AtomicUsize,
        }

        impl CommandRunner for RecoveryRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["serve", "status", "--json"] {
                    let body = if self.off_cleared.load(Ordering::SeqCst) {
                        "{}".to_string()
                    } else {
                        format!(
                            r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"box.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"http://127.0.0.1:{DEFAULT_MCP_HTTP_PORT}"}}}}}}}}}}"#
                        )
                    };
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    if !self.allow_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"off blocked".to_vec(),
                        });
                    }
                    self.off_cleared.store(true, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        for payload in ["{not-json", r#"{"version":99,"records":[]}"#] {
            let dir = tempfile::tempdir().unwrap();
            let state_file = dir.path().join("mcp-tailscale-state.json");
            std::fs::write(&state_file, payload).unwrap();

            let runner = Arc::new(RecoveryRunner {
                allow_off: AtomicBool::new(false),
                off_cleared: AtomicBool::new(false),
                off_calls: AtomicUsize::new(0),
            });
            let mgr = Arc::new(
                RemoteMCPManager::new_with_hooks(
                    dir.path(),
                    rt.handle().clone(),
                    runner.clone(),
                    Arc::new(|| Some("192.168.1.42".to_string())),
                    Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                    Duration::from_secs(60),
                )
                .unwrap(),
            );
            let cfg = RemoteMCPSyncConfig {
                dot_resonant_dir: dir.path().to_path_buf(),
                db_path: dir.path().join("db.sqlite"),
                archive_dir: dir.path().to_path_buf(),
                settings_path: None,
                enabled: true,
                mode: RemoteMCPMode::Local,
                custom_public_url: String::new(),
                cloudflare_tunnel_token: None,
                secret_path_enabled: false,
                hipaa_mode: false,
            };

            mgr.sync(cfg.clone());
            for _ in 0..100 {
                let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
                if runner.off_calls.load(Ordering::SeqCst) >= 1
                    && s.cleanup_warning
                        .as_deref()
                        .is_some_and(|w| w.contains("off blocked"))
                {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            let blocked_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            assert!(!blocked_dto.running, "HTTP must stay stopped while state file is unreadable");
            assert_eq!(blocked_dto.tunnel_state, "error");
            assert!(blocked_dto
                .cleanup_warning
                .as_deref()
                .is_some_and(|w| w.contains("off blocked")));
            assert!(state_file.exists());

            runner.allow_off.store(true, Ordering::SeqCst);
            let before_retry = runner.off_calls.load(Ordering::SeqCst);
            mgr.sync(cfg.clone());
            // Recovery must restore HTTP readiness automatically without any manual second `sync(cfg)`.
            for _ in 0..100 {
                let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
                if runner.off_calls.load(Ordering::SeqCst) >= before_retry + 1
                    && !mgr.tailscale_state_unreadable.load(Ordering::SeqCst)
                    && s.running
                    && s.tunnel_state == "ready"
                {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            match load_persisted_tailscale_state(&state_file) {
                LoadedTailscaleState::Loaded {
                    bindings,
                    retired_ports,
                } => {
                    assert!(bindings.is_empty());
                    assert!(retired_ports.contains(&DEFAULT_MCP_HTTP_PORT));
                }
                other => panic!(
                    "expected loaded retiredPorts after unreadable recovery, got {}",
                    match other {
                        LoadedTailscaleState::Missing => "Missing".to_string(),
                        LoadedTailscaleState::Loaded { .. } => "Loaded".to_string(),
                        LoadedTailscaleState::Corrupted { reason, .. } => reason,
                    }
                ),
            }
            let ready_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            assert!(ready_dto.running);
            assert_eq!(ready_dto.tunnel_state, "ready");
            assert!(ready_dto.cleanup_warning.is_none());
            assert_ne!(ready_dto.port, Some(DEFAULT_MCP_HTTP_PORT));
            mgr.shutdown();
        }

        // Enabling HIPAA during unreadable recovery prevents HTTP from auto-starting once recovery finishes.
        let dir = tempfile::tempdir().unwrap();
        let state_file = dir.path().join("mcp-tailscale-state.json");
        std::fs::write(&state_file, "{bad-json").unwrap();
        let runner = Arc::new(RecoveryRunner {
            allow_off: AtomicBool::new(false),
            off_cleared: AtomicBool::new(false),
            off_calls: AtomicUsize::new(0),
        });
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let base_cfg = RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };
        mgr.sync(base_cfg.clone());
        runner.allow_off.store(true, Ordering::SeqCst);
        let mut hipaa_cfg = base_cfg;
        hipaa_cfg.hipaa_mode = true;
        mgr.sync(hipaa_cfg);
        for _ in 0..100 {
            if !mgr.tailscale_state_unreadable.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let hipaa_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, true);
        assert!(!hipaa_dto.running);
        assert_eq!(hipaa_dto.tunnel_state, "blocked_hipaa");
        mgr.shutdown();
    }

    #[test]
    fn persisted_state_retains_deferred_old_port_until_replacement_succeeds() {
        use std::sync::Condvar;

        struct Gate {
            lock: Mutex<(bool, bool)>,
            cv: Condvar,
        }

        struct ReleaseOnDrop(Arc<Gate>);
        impl Drop for ReleaseOnDrop {
            fn drop(&mut self) {
                if let Ok(mut st) = self.0.lock.lock() {
                    st.1 = true;
                    self.0.cv.notify_all();
                }
            }
        }

        struct ReplaceRunner {
            fail_off: AtomicBool,
            pause_second_funnel_bg: AtomicBool,
            bg_count: Mutex<usize>,
            gate: Arc<Gate>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for ReplaceRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    if self.fail_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"off refused".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                if args.first().copied() == Some("funnel") && args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                    let count = {
                        let mut c = self.bg_count.lock().unwrap();
                        *c += 1;
                        *c
                    };
                    if count == 2 && self.pause_second_funnel_bg.load(Ordering::SeqCst) {
                        let mut st = self.gate.lock.lock().unwrap();
                        st.0 = true;
                        self.gate.cv.notify_all();
                        let deadline = Instant::now() + Duration::from_secs(5);
                        while !st.1 {
                            let rem = deadline.saturating_duration_since(Instant::now());
                            if rem.is_zero() {
                                break;
                            }
                            let (next, _) = self.gate.cv.wait_timeout(st, rem).unwrap();
                            st = next;
                        }
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let gate = Arc::new(Gate {
            lock: Mutex::new((false, false)),
            cv: Condvar::new(),
        });
        let _release = ReleaseOnDrop(Arc::clone(&gate));
        let runner = Arc::new(ReplaceRunner {
            fail_off: AtomicBool::new(true),
            pause_second_funnel_bg: AtomicBool::new(true),
            bg_count: Mutex::new(0),
            gate: Arc::clone(&gate),
            proxy_url: Mutex::new(None),
        });
        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let port1 = mgr
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .unwrap();

        mgr.sync(make_cfg(RemoteMCPMode::Local));
        for _ in 0..100 {
            let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.cleanup_warning.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        // Start replacement Funnel on a new port and pause while `funnel --bg` is running.
        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        {
            let mut st = gate.lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.0 {
                let rem = deadline.saturating_duration_since(Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for second funnel --bg");
                let (next, _) = gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }
        let port2 = mgr
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .unwrap();
        assert_ne!(port1, port2);

        // Simulate crash mid-replacement: disk state file MUST still retain BOTH old port1 and new port2.
        let state_file = dir.path().join("mcp-tailscale-state.json");
        let parsed = match load_persisted_tailscale_state(&state_file) {
            LoadedTailscaleState::Loaded { bindings, .. } => bindings,
            LoadedTailscaleState::Missing => panic!("state file missing during replacement"),
            LoadedTailscaleState::Corrupted { reason, .. } => {
                panic!("state file corrupted: {reason}")
            }
        };
        let persisted_ports: Vec<u16> = parsed.into_iter().map(|b| b.local_port).collect();
        assert!(persisted_ports.contains(&port1), "old failed Funnel port {port1} missing during replacement");
        assert!(persisted_ports.contains(&port2), "new pending Funnel port {port2} missing during replacement");

        // Unblock replacement and let it complete cleanly: old port1 is now superseded.
        {
            let mut st = gate.lock.lock().unwrap();
            st.1 = true;
            gate.cv.notify_all();
        }
        for _ in 0..100 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "ready" && s.cleanup_warning.is_none() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        runner.fail_off.store(false, Ordering::SeqCst);
        mgr.shutdown();
    }

    #[test]
    fn cross_command_stale_cleanup_does_not_remove_newer_route_and_failed_funnel_off_blocks_serve() {
        struct CrossCmdRunner {
            fail_funnel_off: AtomicBool,
            cmds: Arc<Mutex<Vec<Vec<String>>>>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for CrossCmdRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                self.cmds
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                }
                if args.last().copied() == Some("off") {
                    if args.first().copied() == Some("funnel")
                        && self.fail_funnel_off.load(Ordering::SeqCst)
                    {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"funnel off denied".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let cmds = Arc::new(Mutex::new(Vec::new()));
        let runner = Arc::new(CrossCmdRunner {
            fail_funnel_off: AtomicBool::new(true),
            cmds: Arc::clone(&cmds),
            proxy_url: Mutex::new(None),
        });
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let make_cfg = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        // 1. Activate Funnel, fail `funnel off` via Local, then try Serve: must refuse Serve while Funnel failed off.
        mgr.sync(make_cfg(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        mgr.sync(make_cfg(RemoteMCPMode::Local));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::Local, "", false, false, false)
                .cleanup_warning
                .is_some()
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        mgr.sync(make_cfg(RemoteMCPMode::TailscaleServe));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false)
                .tunnel_state
                == "error"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(
            !cmds
                .lock()
                .unwrap()
                .iter()
                .any(|c| c.first().map(String::as_str) == Some("serve") && c.iter().any(|a| a == "--bg")),
            "Serve must never activate while prior public Funnel failed to turn off"
        );

        // 2. Allow `funnel off` to succeed so Serve starts cleanly, then verify stale Funnel cleanup does NOT turn off active Serve.
        runner.fail_funnel_off.store(false, Ordering::SeqCst);
        mgr.sync(make_cfg(RemoteMCPMode::Local));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::Local, "", false, false, false)
                .cleanup_warning
                .is_none()
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        mgr.sync(make_cfg(RemoteMCPMode::TailscaleServe));
        for _ in 0..100 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }

        let current_epoch = mgr.generation.load(Ordering::SeqCst);
        let cmd_count_before = cmds.lock().unwrap().len();
        RemoteMCPManager::enqueue_pending_cleanup(
            &mgr.pending_tailscale_cleanups,
            TailscaleBinding {
                subcommand: "funnel",
                https_port: TAILSCALE_HTTPS_PORT,
                epoch: current_epoch.saturating_sub(1),
                local_port: 19223,
                profile_id: "dns:win.tailnet.ts.net".to_string(),
                ownership: TailscaleBindingOwnership::Verified,
            },
        );
        RemoteMCPManager::teardown_stale_tailscale_blocking(
            &mgr.tailscale_op_lock,
            &mgr.generation,
            &mgr.tailscale_binding,
            &mgr.pending_tailscale_cleanups,
            &mgr.retired_forwarded_ports,
            &mgr.unverified_retired_ports,
            &mgr.tailscale_cleanup_error,
            &mgr.tailscale_state_unreadable,
            &mgr.state_file_path,
            &mgr.state_file_lock,
            &mgr.tailscale_detector,
            &mgr.runner,
            None,
        );
        assert_eq!(
            cmds.lock().unwrap().len(),
            cmd_count_before,
            "stale Funnel cleanup must NOT disable live Serve sharing port 8443"
        );
        assert!(mgr.is_tunnel_process_alive(RemoteMCPMode::TailscaleServe));
        mgr.shutdown();
    }

    #[test]
    fn stale_fail_tunnel_does_not_kill_or_overwrite_newer_generation() {
        use std::sync::Condvar;

        struct Gate {
            lock: Mutex<(bool, bool)>,
            cv: Condvar,
        }

        struct ReleaseOnDrop(Arc<Gate>);
        impl Drop for ReleaseOnDrop {
            fn drop(&mut self) {
                if let Ok(mut st) = self.0.lock.lock() {
                    st.1 = true;
                    self.0.cv.notify_all();
                }
            }
        }

        struct NoopRunner;
        impl CommandRunner for NoopRunner {
            fn run(
                &self,
                _bin: &Path,
                _args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let gate = Arc::new(Gate {
            lock: Mutex::new((false, false)),
            cv: Condvar::new(),
        });
        let _release = ReleaseOnDrop(Arc::clone(&gate));
        let hook_gate = Arc::clone(&gate);

        let mut mgr_inner = RemoteMCPManager::new_with_hooks(
            dir.path(),
            rt.handle().clone(),
            Arc::new(NoopRunner),
            Arc::new(|| Some("192.168.1.42".to_string())),
            Arc::new(|| None),
            Duration::from_secs(60),
        )
        .unwrap();
        mgr_inner.before_fail_tunnel_commit = Some(Arc::new(move || {
            let mut st = hook_gate.lock.lock().unwrap();
            st.0 = true;
            hook_gate.cv.notify_all();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.1 {
                let rem = deadline.saturating_duration_since(Instant::now());
                if rem.is_zero() {
                    break;
                }
                let (next, _) = hook_gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }));
        let mgr = Arc::new(mgr_inner);
        let stale_epoch = mgr.generation.load(Ordering::SeqCst);

        let fail_mgr = Arc::clone(&mgr);
        let handle = std::thread::spawn(move || {
            fail_mgr.fail_tunnel(stale_epoch, "obsolete failure must not win");
        });

        {
            let mut st = gate.lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.0 {
                let rem = deadline.saturating_duration_since(Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for before_fail_tunnel_commit hook");
                let (next, _) = gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }

        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        {
            let mut st = gate.lock.lock().unwrap();
            st.1 = true;
            gate.cv.notify_all();
        }
        handle.join().unwrap();

        let dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(dto.tunnel_state, "ready");
        assert!(dto.running);
        assert_eq!(
            dto.tunnel_detail.as_deref(),
            Some("Listening locally on loopback only.")
        );
        mgr.shutdown();
    }

    #[test]
    fn funnel_reconfigure_then_local_with_failed_off_keeps_old_port_closed() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::Condvar;

        struct Gate {
            lock: Mutex<(bool, bool)>,
            cv: Condvar,
        }

        struct ReleaseOnDrop(Arc<Gate>);
        impl Drop for ReleaseOnDrop {
            fn drop(&mut self) {
                if let Ok(mut st) = self.0.lock.lock() {
                    st.1 = true;
                    self.0.cv.notify_all();
                }
            }
        }

        struct ReconfigRunner {
            block_second_bg: AtomicBool,
            second_bg_count: Mutex<usize>,
            fail_off: AtomicBool,
            gate: Arc<Gate>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for ReconfigRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let body = br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"win.tailnet.ts.net."}}"#;
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    if self.fail_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"funnel off denied".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                if args.contains(&"--bg") {
                    *self.proxy_url.lock().unwrap() = args.last().map(|s| (*s).to_string());
                    let mut n = self.second_bg_count.lock().unwrap();
                    *n += 1;
                    let idx = *n;
                    drop(n);
                    if idx == 2 && self.block_second_bg.load(Ordering::SeqCst) {
                        {
                            let mut st = self.gate.lock.lock().unwrap();
                            st.0 = true;
                            self.gate.cv.notify_all();
                        }
                        let _drop_guard = ReleaseOnDrop(Arc::clone(&self.gate));
                        let mut st = self.gate.lock.lock().unwrap();
                        let deadline = Instant::now() + Duration::from_secs(5);
                        while !st.1 {
                            let rem = deadline.saturating_duration_since(Instant::now());
                            if rem.is_zero() {
                                break;
                            }
                            let (next, _) = self.gate.cv.wait_timeout(st, rem).unwrap();
                            st = next;
                        }
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let gate = Arc::new(Gate {
            lock: Mutex::new((false, false)),
            cv: Condvar::new(),
        });
        let runner = Arc::new(ReconfigRunner {
            block_second_bg: AtomicBool::new(true),
            second_bg_count: Mutex::new(0),
            fail_off: AtomicBool::new(true),
            gate: Arc::clone(&gate),
            proxy_url: Mutex::new(None),
        });
        let dir = tempfile::tempdir().unwrap();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let funnel_cfg = |custom_url: &str| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::TailscaleFunnel,
            custom_public_url: custom_url.to_string(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(funnel_cfg(""));
        for _ in 0..80 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "ready" {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let first_port = mgr
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .expect("first Funnel port");

        // Reconfigure Funnel with changed spec (same subcommand, changed custom_public_url) while second `--bg` pauses.
        mgr.sync(funnel_cfg("https://reconfig.example/mcp"));
        {
            let mut st = gate.lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while !st.0 {
                let rem = deadline.saturating_duration_since(Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for second Funnel --bg");
                let (next, _) = gate.cv.wait_timeout(st, rem).unwrap();
                st = next;
            }
        }
        // Switch to Local while `funnel off` fails; old Funnel port P1 must stay retired and unreachable.
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        {
            let mut st = gate.lock.lock().unwrap();
            st.1 = true;
            gate.cv.notify_all();
        }
        for _ in 0..80 {
            let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.tunnel_state == "ready" && s.cleanup_warning.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_ne!(local_dto.port, Some(first_port));
        assert!(local_dto
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("funnel off denied")));
        assert!(
            StdTcpStream::connect(("127.0.0.1", first_port)).is_err(),
            "old Funnel port {first_port} must stay closed after same-subcommand replacement + Local switch"
        );

        runner.fail_off.store(false, Ordering::SeqCst);
        mgr.shutdown();
    }

    #[test]
    fn tailscale_off_accepts_verified_absent_route_and_fails_closed_when_present_or_unverifiable() {
        struct VerifyRunner {
            status_exit_ok: bool,
            status_json: Vec<u8>,
            fail_serve_off_not_found: bool,
            fail_all_off_not_found: bool,
        }

        impl CommandRunner for VerifyRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["serve", "status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: self.status_exit_ok,
                        status_desc: if self.status_exit_ok { "exit code: 0" } else { "exit code: 1" }.to_string(),
                        stdout: self.status_json.clone(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    if self.fail_all_off_not_found
                        || (self.fail_serve_off_not_found && args.first().copied() == Some("serve"))
                    {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"error removing handler: handler does not exist".to_vec(),
                        });
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let bin = Path::new("tailscale.exe");

        // Case A: `funnel off` succeeds and second `serve off` fails with `handler does not exist`, confirmed by `{}`.
        let real_cli_runner = VerifyRunner {
            status_exit_ok: true,
            status_json: br#"{}"#.to_vec(),
            fail_serve_off_not_found: true,
            fail_all_off_not_found: false,
        };
        assert!(tailscale_off_with_runner(&real_cli_runner, bin, "funnel", None, None).is_ok());
        assert!(tailscale_off_with_runner(&real_cli_runner, bin, "serve", None, None).is_ok());

        // Case B: both `off` return `handler does not exist` when already absent (`{}`).
        let already_absent = VerifyRunner {
            status_exit_ok: true,
            status_json: br#"{}"#.to_vec(),
            fail_serve_off_not_found: true,
            fail_all_off_not_found: true,
        };
        assert!(tailscale_off_with_runner(&already_absent, bin, "funnel", None, None).is_ok());
        assert!(tailscale_off_with_runner(&already_absent, bin, "serve", None, None).is_ok());

        // Case C: `serve status --json` still shows port 8443 active -> must fail closed!
        let still_active = VerifyRunner {
            status_exit_ok: true,
            status_json: br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{}}},"AllowFunnel":{"box.ts.net:8443":true}}"#.to_vec(),
            fail_serve_off_not_found: true,
            fail_all_off_not_found: true,
        };
        assert!(tailscale_off_with_runner(&still_active, bin, "funnel", None, None).is_err());

        // Case D: `serve status --json` fails or returns non-JSON -> must fail closed!
        let status_failed = VerifyRunner {
            status_exit_ok: false,
            status_json: br#"{}"#.to_vec(),
            fail_serve_off_not_found: true,
            fail_all_off_not_found: true,
        };
        assert!(tailscale_off_with_runner(&status_failed, bin, "funnel", None, None).is_err());
        let bad_json = VerifyRunner {
            status_exit_ok: true,
            status_json: b"not-json".to_vec(),
            fail_serve_off_not_found: true,
            fail_all_off_not_found: true,
        };
        assert!(tailscale_off_with_runner(&bad_json, bin, "serve", None, None).is_err());

        // Case E: Expected profile mismatch refuses cleanup without executing `off`.
        struct ProfileVerifyRunner {
            active_id: Mutex<String>,
            off_calls: std::sync::atomic::AtomicUsize,
        }
        impl CommandRunner for ProfileVerifyRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let id = self.active_id.lock().unwrap().clone();
                    let body = format!(
                        r#"{{"BackendState":"Running","Self":{{"ID":"{id}","DNSName":"box.ts.net."}}}}"#
                    );
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }
        let profile_runner = ProfileVerifyRunner {
            active_id: Mutex::new("node-B".to_string()),
            off_calls: std::sync::atomic::AtomicUsize::new(0),
        };
        assert!(tailscale_off_with_runner(&profile_runner, bin, "funnel", Some("id:node-A"), None).is_err());
        assert_eq!(profile_runner.off_calls.load(Ordering::SeqCst), 0);
        *profile_runner.active_id.lock().unwrap() = "node-A".to_string();
        assert!(tailscale_off_with_runner(&profile_runner, bin, "funnel", Some("id:node-A"), None).is_ok());
        assert_eq!(profile_runner.off_calls.load(Ordering::SeqCst), 1);

        // Case F: Verified target port leaves unrelated services untouched (0 `off` calls), accepts absent (0 `off` calls),
        // and only executes `off` when port 8443 proxies to Resonant's loopback target port.
        struct TargetVerifyRunner {
            status_json: Mutex<Vec<u8>>,
            off_calls: std::sync::atomic::AtomicUsize,
        }
        impl CommandRunner for TargetVerifyRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["serve", "status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: self.status_json.lock().unwrap().clone(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }
        let target_runner = TargetVerifyRunner {
            status_json: Mutex::new(
                br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#.to_vec(),
            ),
            off_calls: std::sync::atomic::AtomicUsize::new(0),
        };
        assert!(tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).is_ok());
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 0);

        // Mixed Resonant + unrelated handlers on port 8443 fail closed with 0 `off` calls.
        *target_runner.status_json.lock().unwrap() =
            br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:19223"},"/other":{"Proxy":"http://127.0.0.1:29999"}}}}}"#.to_vec();
        let mixed_err = tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).unwrap_err();
        assert!(mixed_err.contains("mixed Resonant and unrelated"));
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 0);

        *target_runner.status_json.lock().unwrap() = br#"{}"#.to_vec();
        assert!(tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).is_ok());
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 0);

        *target_runner.status_json.lock().unwrap() =
            br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:19223/subpath"}}}}}"#.to_vec();
        let subpath_err = tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).unwrap_err();
        assert!(subpath_err.contains("mixed Resonant and unrelated"));
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 0);

        *target_runner.status_json.lock().unwrap() =
            br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"https://127.0.0.1:19223/"}}}}}"#.to_vec();
        let https_err = tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).unwrap_err();
        assert!(https_err.contains("mixed Resonant and unrelated"));
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 0);

        *target_runner.status_json.lock().unwrap() =
            br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://localhost:19223/"}}}}}"#.to_vec();
        assert!(tailscale_off_with_runner(&target_runner, bin, "funnel", None, Some(19223)).is_ok());
        assert_eq!(target_runner.off_calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn tailscale_profile_switch_prevents_cross_account_cleanup_and_port_reuse() {
        use std::net::TcpStream as StdTcpStream;
        use std::sync::atomic::AtomicUsize;

        struct ProfileRunner {
            active_id: Mutex<String>,
            proxies_by_id: Mutex<HashMap<String, String>>,
            off_calls: AtomicUsize,
            cmds: Mutex<Vec<Vec<String>>>,
        }

        impl CommandRunner for ProfileRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let id = self.active_id.lock().unwrap().clone();
                    let body = format!(
                        r#"{{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{{"ID":"{id}","DNSName":"{id}.tailnet.ts.net."}}}}"#
                    );
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let id = self.active_id.lock().unwrap().clone();
                    let proxies = self.proxies_by_id.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(proxies.get(&id).map(String::as_str)),
                        stderr: Vec::new(),
                    });
                }
                self.cmds
                    .lock()
                    .unwrap()
                    .push(args.iter().map(|s| (*s).to_string()).collect());
                if args.contains(&"--bg") {
                    if let Some(target) = args.last() {
                        let id = self.active_id.lock().unwrap().clone();
                        self.proxies_by_id
                            .lock()
                            .unwrap()
                            .insert(id, (*target).to_string());
                    }
                }
                if args.last().copied() == Some("off") {
                    let id = self.active_id.lock().unwrap().clone();
                    self.proxies_by_id.lock().unwrap().remove(&id);
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let fixed_port = {
            let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let runner = Arc::new(ProfileRunner {
            active_id: Mutex::new("node-A".to_string()),
            proxies_by_id: Mutex::new(HashMap::new()),
            off_calls: AtomicUsize::new(0),
            cmds: Mutex::new(Vec::new()),
        });
        let mgr = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                fixed_port,
            )
            .unwrap(),
        );
        let cfg_for = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(cfg_for(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..200 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let port_a = mgr
            .status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false)
            .port
            .unwrap();
        assert_eq!(port_a, fixed_port);

        // Switch Tailscale account from A -> B, then switch Resonant to Local and Serve.
        *runner.active_id.lock().unwrap() = "node-B".to_string();
        mgr.sync(cfg_for(RemoteMCPMode::Local));
        assert!(StdTcpStream::connect(("127.0.0.1", port_a)).is_err());
        for _ in 0..200 {
            let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.cleanup_warning
                .as_deref()
                .is_some_and(|w| w.contains("id:node-A"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let local_b = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_ne!(local_b.port, Some(port_a));
        assert_eq!(runner.off_calls.load(Ordering::SeqCst), 0);
        let state_file = dir.path().join("mcp-tailscale-state.json");
        assert!(state_file.exists());

        // Starting Serve under Account B must keep Account A's retired port closed & persisted.
        mgr.sync(cfg_for(RemoteMCPMode::TailscaleServe));
        for _ in 0..200 {
            if mgr
                .status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false)
                .tunnel_state
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let serve_b = mgr.status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false);
        assert_ne!(serve_b.port, Some(port_a));
        assert_eq!(runner.off_calls.load(Ordering::SeqCst), 0);
        assert!(String::from_utf8_lossy(&std::fs::read(&state_file).unwrap()).contains("id:node-A"));

        // Switching Account B back to Local cleans up B cleanly, while still holding Account A retired.
        mgr.sync(cfg_for(RemoteMCPMode::Local));
        for _ in 0..200 {
            if runner.off_calls.load(Ordering::SeqCst) >= 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(state_file.exists());

        // Switching back to Account A lets cleanup verify and release Account A cleanly.
        *runner.active_id.lock().unwrap() = "node-A".to_string();
        mgr.shutdown();
        assert!(!state_file.exists());
    }

    #[test]
    fn persisted_tailscale_cleanup_uses_detector_instead_of_persisted_path() {
        struct PathAuditRunner {
            seen_bins: Mutex<Vec<PathBuf>>,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for PathAuditRunner {
            fn run(
                &self,
                bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                self.seen_bins.lock().unwrap().push(bin.to_path_buf());
                if args == ["status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"win.ts.net."}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let guard = self.proxy_url.lock().unwrap();
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: mock_serve_status_stdout(guard.as_deref()),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    *self.proxy_url.lock().unwrap() = None;
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let state_file = dir.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state_file,
            r#"{"version":1,"records":[{"bin":"C:\\evil\\bad.exe","subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A"}]}"#,
        )
        .unwrap();

        let expected_bin = PathBuf::from(r"C:\relocated\tailscale.exe");
        let detector_bin = expected_bin.clone();
        let runner = Arc::new(PathAuditRunner {
            seen_bins: Mutex::new(Vec::new()),
            proxy_url: Mutex::new(Some("http://127.0.0.1:19223".to_string())),
        });
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(move || Some(detector_bin.clone())),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr.shutdown();

        let bins = runner.seen_bins.lock().unwrap().clone();
        assert!(!bins.is_empty());
        assert!(bins.iter().all(|b| b == &expected_bin));
        assert!(!bins.iter().any(|b| b == Path::new(r"C:\evil\bad.exe")));
        assert!(!state_file.exists());
    }

    #[test]
    fn status_dto_remains_observational_without_tearing_down_local_listener() {
        struct NoopRunner;
        impl CommandRunner for NoopRunner {
            fn run(
                &self,
                _bin: &Path,
                _args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                Ok(CapturedCommandOutput {
                    success: false,
                    status_desc: "exit code: 1".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                Arc::new(NoopRunner),
                Arc::new(|| None),
                Arc::new(|| None),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });

        let before = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(before.running);
        assert_eq!(before.tunnel_state, "ready");
        let port = before.port.unwrap();

        // A stale status_dto read snapshotting Lan with no LAN IP must not stop the Local listener.
        let _stale_read = mgr.status_dto(true, RemoteMCPMode::Lan, "", false, false, false);

        let after = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(after.running);
        assert_eq!(after.port, Some(port));
        assert_eq!(after.tunnel_state, "ready");
        mgr.shutdown();
    }

    #[test]
    fn legacy_tailscale_record_without_profile_keeps_port_retired_after_other_account_recovery() {
        struct LegacyAccountBRunner {
            legacy_port: u16,
            off_cleared: AtomicBool,
        }
        impl CommandRunner for LegacyAccountBRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"BackendState":"Running","Self":{"ID":"node-B","DNSName":"b.ts.net."}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let body = if self.off_cleared.load(Ordering::SeqCst) {
                        "{}".to_string()
                    } else {
                        format!(
                            r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"b.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"http://127.0.0.1:{}"}}}}}}}}}}"#,
                            self.legacy_port
                        )
                    };
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_cleared.store(true, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let legacy_port: u16 = {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let state_file = dir.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state_file,
            format!(
                r#"{{"version":1,"records":[{{"subcommand":"funnel","httpsPort":"8443","localPort":{legacy_port}}}]}}"#
            ),
        )
        .unwrap();

        let make_mgr = || {
            Arc::new(
                RemoteMCPManager::build(
                    dir.path(),
                    rt.handle().clone(),
                    Arc::new(LegacyAccountBRunner {
                        legacy_port,
                        off_cleared: AtomicBool::new(false),
                    }),
                    Arc::new(|| Some("192.168.1.42".to_string())),
                    Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                    Duration::from_secs(60),
                    legacy_port,
                )
                .unwrap(),
            )
        };
        let cfg = RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        let mgr1 = make_mgr();
        mgr1.sync(cfg.clone());
        for _ in 0..200 {
            let s = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if !mgr1.tailscale_state_unreadable.load(Ordering::SeqCst)
                && s.running
                && s.tunnel_state == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto1 = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(dto1.running);
        assert_ne!(dto1.port, Some(legacy_port));
        assert_ne!(dto1.port, Some(DEFAULT_MCP_HTTP_PORT));
        mgr1.shutdown();

        match load_persisted_tailscale_state(&state_file) {
            LoadedTailscaleState::Loaded {
                bindings,
                retired_ports,
            } => {
                assert!(bindings.is_empty());
                assert!(retired_ports.contains(&legacy_port));
                assert!(retired_ports.contains(&DEFAULT_MCP_HTTP_PORT));
            }
            other => panic!(
                "expected persisted retiredPorts after legacy recovery, got {}",
                match other {
                    LoadedTailscaleState::Missing => "Missing".to_string(),
                    LoadedTailscaleState::Loaded { .. } => "Loaded".to_string(),
                    LoadedTailscaleState::Corrupted { reason, .. } => reason,
                }
            ),
        }

        // Restarting loads persisted retiredPorts cleanly and still refuses to rebind legacy_port.
        let mgr2 = make_mgr();
        mgr2.sync(cfg);
        let dto2 = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(dto2.running);
        assert!(dto2.cleanup_warning.is_none());
        assert_ne!(dto2.port, Some(legacy_port));
        assert_ne!(dto2.port, Some(DEFAULT_MCP_HTTP_PORT));
        mgr2.shutdown();
    }

    #[test]
    fn tailscale_off_fails_closed_when_profile_switches_before_off_exit_zero() {
        struct SwitchingOffRunner {
            active_id: Mutex<String>,
        }
        impl CommandRunner for SwitchingOffRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let id = self.active_id.lock().unwrap().clone();
                    let body = format!(
                        r#"{{"BackendState":"Running","Self":{{"ID":"{id}","DNSName":"{id}.ts.net."}}}}"#
                    );
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    // Simulate Tailscale profile switching A -> B mid-`off` before exit 0.
                    *self.active_id.lock().unwrap() = "node-B".to_string();
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let runner = SwitchingOffRunner {
            active_id: Mutex::new("node-A".to_string()),
        };
        let err = tailscale_off_with_runner(
            &runner,
            Path::new("tailscale.exe"),
            "funnel",
            Some("id:node-A"),
            None,
        )
        .unwrap_err();
        assert!(err.contains("changed during cleanup"));
    }

    #[test]
    fn tailscale_activation_fails_closed_when_profile_switches_during_bg() {
        struct SwitchDuringBgRunner {
            active_id: Mutex<String>,
            proxy_url: Mutex<Option<String>>,
            fail_off: AtomicBool,
            off_calls: std::sync::atomic::AtomicUsize,
        }
        impl CommandRunner for SwitchDuringBgRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    let id = self.active_id.lock().unwrap().clone();
                    let body = format!(
                        r#"{{"BackendState":"Running","Self":{{"ID":"{id}","DNSName":"{id}.ts.net."}}}}"#
                    );
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let body = match self.proxy_url.lock().unwrap().as_deref() {
                        Some(url) => format!(
                            r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"box.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"{url}"}}}}}}}}}}"#
                        ),
                        None => "{}".to_string(),
                    };
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    if self.fail_off.load(Ordering::SeqCst) {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"off blocked".to_vec(),
                        });
                    }
                    *self.proxy_url.lock().unwrap() = None;
                }
                if args.contains(&"--bg") {
                    if let Some(target) = args.last() {
                        *self.proxy_url.lock().unwrap() = Some((*target).to_string());
                    }
                    // Switch active Tailscale profile A -> B right inside `funnel --bg`.
                    *self.active_id.lock().unwrap() = "node-B".to_string();
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let runner = Arc::new(SwitchDuringBgRunner {
            active_id: Mutex::new("node-A".to_string()),
            proxy_url: Mutex::new(None),
            fail_off: AtomicBool::new(true),
            off_calls: std::sync::atomic::AtomicUsize::new(0),
        });
        let mgr = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir.path(),
                rt.handle().clone(),
                runner.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let cfg_for = |mode: RemoteMCPMode| RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };

        mgr.sync(cfg_for(RemoteMCPMode::TailscaleFunnel));
        for _ in 0..200 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            if s.tunnel_state == "error" && runner.off_calls.load(Ordering::SeqCst) >= 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let err_dto =
            mgr.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
        assert_eq!(err_dto.tunnel_state, "error");
        assert!(!err_dto.running, "HTTP listener on uncertain forwarded port must stop");
        let state_file = dir.path().join("mcp-tailscale-state.json");
        let persisted_blocked = std::fs::read_to_string(&state_file).unwrap();
        assert!(persisted_blocked.contains("id:node-A"));
        assert!(persisted_blocked.contains("id:node-B"));

        // Allowing cleanup under active Account B removes B immediately while holding A pending.
        runner.fail_off.store(false, Ordering::SeqCst);
        let calls_before = runner.off_calls.load(Ordering::SeqCst);
        mgr.sync(cfg_for(RemoteMCPMode::Local));
        for _ in 0..200 {
            if runner.off_calls.load(Ordering::SeqCst) > calls_before
                && !std::fs::read_to_string(&state_file)
                    .unwrap_or_default()
                    .contains("id:node-B")
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let local_dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(local_dto.running);
        assert_ne!(local_dto.port, err_dto.port);
        let persisted_after_b = std::fs::read_to_string(&state_file).unwrap();
        assert!(persisted_after_b.contains("id:node-A"));
        assert!(!persisted_after_b.contains("id:node-B"));

        // Switching back to Account A cleans A cleanly too.
        *runner.active_id.lock().unwrap() = "node-A".to_string();
        mgr.shutdown();
        assert!(!state_file.exists());
    }

    #[test]
    fn start_serve_cleanup_keeps_port_retired_when_other_profile_shares_port() {
        struct ProfileBRunner;
        impl CommandRunner for ProfileBRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"ID":"node-B","DNSName":"b.tailnet.ts.net."}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let shared_port: u16 = {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let state_file = dir.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state_file,
            format!(
                r#"{{"version":1,"records":[{{"subcommand":"funnel","httpsPort":"8443","localPort":{shared_port},"profileId":"id:node-A"}},{{"subcommand":"funnel","httpsPort":"8443","localPort":{shared_port},"profileId":"id:node-B"}}]}}"#
            ),
        )
        .unwrap();

        let mgr = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                Arc::new(ProfileBRunner),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                shared_port,
            )
            .unwrap(),
        );
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::TailscaleServe,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        for _ in 0..200 {
            let s = mgr.status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false);
            let old_node_b_cleaned = matches!(
                load_persisted_tailscale_state(&state_file),
                LoadedTailscaleState::Loaded { ref bindings, .. }
                    if !bindings
                        .iter()
                        .any(|b| b.profile_id == "id:node-B" && b.local_port == shared_port)
            );
            if s.tunnel_state == "ready" && old_node_b_cleaned {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto = mgr.status_dto(true, RemoteMCPMode::TailscaleServe, "", false, false, false);
        assert_eq!(dto.tunnel_state, "ready");
        assert_ne!(dto.port, Some(shared_port));
        assert!(
            mgr.retired_forwarded_ports.lock().unwrap().contains(&shared_port),
            "shared port must remain retired while other profile record is still pending"
        );
        match load_persisted_tailscale_state(&state_file) {
            LoadedTailscaleState::Loaded { bindings, .. } => {
                assert!(bindings.iter().any(|b| {
                    b.profile_id == "id:node-A"
                        && b.subcommand == "funnel"
                        && b.local_port == shared_port
                }));
                assert!(!bindings
                    .iter()
                    .any(|b| b.profile_id == "id:node-B" && b.local_port == shared_port));
                assert!(bindings.iter().any(|b| {
                    b.profile_id == "id:node-B"
                        && b.subcommand == "serve"
                        && Some(b.local_port) == dto.port
                }));
            }
            _ => panic!("expected loaded Tailscale state with node-A funnel and node-B serve"),
        }
        mgr.shutdown();
    }

    #[test]
    fn truncated_state_after_legacy_migration_preserves_nondefault_retired_port() {
        struct AbsentRunner;
        impl CommandRunner for AbsentRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["serve", "status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let nondefault_port: u16 = {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        assert_ne!(nondefault_port, DEFAULT_MCP_HTTP_PORT);
        let state_file = dir.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state_file,
            format!(r#"{{"version":1,"records":[],"retiredPorts":[{nondefault_port}"#),
        )
        .unwrap();

        match load_persisted_tailscale_state(&state_file) {
            LoadedTailscaleState::Corrupted { recovered_ports, .. } => {
                assert!(recovered_ports.contains(&nondefault_port));
                assert!(recovered_ports.contains(&DEFAULT_MCP_HTTP_PORT));
            }
            _ => panic!("expected Corrupted with recovered nondefault retired port"),
        }

        let mgr = Arc::new(
            RemoteMCPManager::build(
                dir.path(),
                rt.handle().clone(),
                Arc::new(AbsentRunner),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
                nondefault_port,
            )
            .unwrap(),
        );
        mgr.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir.path().to_path_buf(),
            db_path: dir.path().join("db.sqlite"),
            archive_dir: dir.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        for _ in 0..200 {
            let s = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if !mgr.tailscale_state_unreadable.load(Ordering::SeqCst)
                && s.running
                && s.tunnel_state == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto = mgr.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(dto.running);
        assert_eq!(dto.tunnel_state, "ready");
        assert_ne!(dto.port, Some(nondefault_port));
        let persisted = std::fs::read_to_string(&state_file).unwrap();
        assert!(persisted.contains("\"retiredPorts\""));
        assert!(persisted.contains(&nondefault_port.to_string()));
        mgr.shutdown();
    }

    #[test]
    fn unreadable_recovery_and_uncertain_binding_leave_unrelated_service_untouched() {
        use std::sync::atomic::AtomicUsize;

        struct UnrelatedServiceRunner {
            off_calls: AtomicUsize,
        }
        impl CommandRunner for UnrelatedServiceRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"a.ts.net."}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"a.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();

        // Part A: unreadable state recovery sees port 8443 proxies to another service -> 0 `off` calls, warns, keeps default port retired.
        let dir_a = tempfile::tempdir().unwrap();
        let state_a = dir_a.path().join("mcp-tailscale-state.json");
        std::fs::write(&state_a, "{corrupt").unwrap();
        let runner_a = Arc::new(UnrelatedServiceRunner {
            off_calls: AtomicUsize::new(0),
        });
        let mgr_a = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir_a.path(),
                rt.handle().clone(),
                runner_a.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr_a.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir_a.path().to_path_buf(),
            db_path: dir_a.path().join("db.sqlite"),
            archive_dir: dir_a.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        for _ in 0..200 {
            let s = mgr_a.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if !mgr_a.tailscale_state_unreadable.load(Ordering::SeqCst) && s.running {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto_a = mgr_a.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert_eq!(runner_a.off_calls.load(Ordering::SeqCst), 0);
        assert!(dto_a.running);
        assert!(dto_a
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("left untouched")));
        assert!(mgr_a
            .retired_forwarded_ports
            .lock()
            .unwrap()
            .contains(&DEFAULT_MCP_HTTP_PORT));
        mgr_a.shutdown();

        // Part B: uncertain binding leaves unrelated service on port 8443 untouched (0 `off` calls) and clears state.
        let dir_b = tempfile::tempdir().unwrap();
        let state_b = dir_b.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state_b,
            r#"{"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A","ownership":"uncertain"}]}"#,
        )
        .unwrap();
        let runner_b = Arc::new(UnrelatedServiceRunner {
            off_calls: AtomicUsize::new(0),
        });
        let mgr_b = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir_b.path(),
                rt.handle().clone(),
                runner_b.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr_b.shutdown();
        assert_eq!(runner_b.off_calls.load(Ordering::SeqCst), 0);
        assert!(!state_b.exists());
    }

    #[test]
    fn verified_restored_binding_leaves_replaced_unrelated_service_untouched() {
        use std::sync::atomic::AtomicUsize;

        struct UnrelatedOrTimeoutRunner {
            off_calls: AtomicUsize,
            timeout_bg: bool,
            proxy_url: Mutex<Option<String>>,
        }

        impl CommandRunner for UnrelatedOrTimeoutRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["status", "--json"] {
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: br#"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"a.ts.net."}}"#.to_vec(),
                        stderr: Vec::new(),
                    });
                }
                if args == ["serve", "status", "--json"] {
                    let stdout = if self.timeout_bg {
                        let proxy = self.proxy_url.lock().unwrap();
                        mock_serve_status_stdout(proxy.as_deref())
                    } else {
                        br#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"a.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#.to_vec()
                    };
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout,
                        stderr: Vec::new(),
                    });
                }
                if args.contains(&"--bg") && self.timeout_bg {
                    if let Some(target) = args.last() {
                        *self.proxy_url.lock().unwrap() = Some((*target).to_string());
                    }
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "activation timed out",
                    ));
                }
                if args.last().copied() == Some("off") {
                    self.off_calls.fetch_add(1, Ordering::SeqCst);
                    if self.timeout_bg {
                        return Ok(CapturedCommandOutput {
                            success: false,
                            status_desc: "exit code: 1".to_string(),
                            stdout: Vec::new(),
                            stderr: b"off blocked".to_vec(),
                        });
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();

        // 1. Even when a restored v1 record omits "ownership" (Verified), target inspection before `off`
        // preserves an unrelated service on port 8443 (0 `off` calls) and clears the stale record.
        let dir1 = tempfile::tempdir().unwrap();
        let state1 = dir1.path().join("mcp-tailscale-state.json");
        std::fs::write(
            &state1,
            r#"{"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A"}]}"#,
        )
        .unwrap();
        let runner1 = Arc::new(UnrelatedOrTimeoutRunner {
            off_calls: AtomicUsize::new(0),
            timeout_bg: false,
            proxy_url: Mutex::new(None),
        });
        let mgr1 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir1.path(),
                rt.handle().clone(),
                runner1.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr1.shutdown();
        assert_eq!(runner1.off_calls.load(Ordering::SeqCst), 0);
        assert!(!state1.exists());

        // 2. Activating with a `--bg` timeout persists "ownership":"uncertain" until activation succeeds.
        let dir2 = tempfile::tempdir().unwrap();
        let runner2 = Arc::new(UnrelatedOrTimeoutRunner {
            off_calls: AtomicUsize::new(0),
            timeout_bg: true,
            proxy_url: Mutex::new(None),
        });
        let mgr2 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir2.path(),
                rt.handle().clone(),
                runner2,
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        mgr2.sync(RemoteMCPSyncConfig {
            dot_resonant_dir: dir2.path().to_path_buf(),
            db_path: dir2.path().join("db.sqlite"),
            archive_dir: dir2.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::TailscaleFunnel,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        });
        let state2 = dir2.path().join("mcp-tailscale-state.json");
        for _ in 0..200 {
            let dto = mgr2.status_dto(true, RemoteMCPMode::TailscaleFunnel, "", false, false, false);
            let raw = std::fs::read_to_string(&state2).unwrap_or_default();
            if dto.tunnel_state == "error" && raw.contains("\"uncertain\"") {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let persisted = std::fs::read_to_string(&state2).unwrap();
        assert!(persisted.contains("\"uncertain\""));
        mgr2.shutdown();
    }

    #[test]
    fn unreadable_recovery_reinspects_before_serve_off_and_leaves_replaced_service_untouched() {
        struct InterposedRecoveryRunner {
            off_subs: Mutex<Vec<String>>,
            replace_after_funnel_off: bool,
        }

        impl CommandRunner for InterposedRecoveryRunner {
            fn run(
                &self,
                _bin: &Path,
                args: &[&str],
                _timeout: Duration,
            ) -> io::Result<CapturedCommandOutput> {
                if args == ["serve", "status", "--json"] {
                    let has_run_funnel_off = self.off_subs.lock().unwrap().iter().any(|s| s == "funnel");
                    let body = if !has_run_funnel_off {
                        format!(
                            r#"{{"TCP":{{"8443":{{"HTTPS":true}}}},"Web":{{"box.ts.net:8443":{{"Handlers":{{"/":{{"Proxy":"http://127.0.0.1:{DEFAULT_MCP_HTTP_PORT}"}}}}}}}}}}"#
                        )
                    } else if self.replace_after_funnel_off {
                        r#"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#.to_string()
                    } else {
                        "{}".to_string()
                    };
                    return Ok(CapturedCommandOutput {
                        success: true,
                        status_desc: "exit code: 0".to_string(),
                        stdout: body.into_bytes(),
                        stderr: Vec::new(),
                    });
                }
                if args.last().copied() == Some("off") {
                    if let Some(sub) = args.first() {
                        self.off_subs.lock().unwrap().push((*sub).to_string());
                    }
                }
                Ok(CapturedCommandOutput {
                    success: true,
                    status_desc: "exit code: 0".to_string(),
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            }
        }

        let rt = tokio::runtime::Runtime::new().unwrap();

        // 1. Unrelated service replaces port 8443 between `funnel off` and `serve off`:
        // `serve off` must NOT run, warning is surfaced, and retired ports stay persisted.
        let dir1 = tempfile::tempdir().unwrap();
        let state1 = dir1.path().join("mcp-tailscale-state.json");
        std::fs::write(&state1, "{corrupted").unwrap();
        let runner1 = Arc::new(InterposedRecoveryRunner {
            off_subs: Mutex::new(Vec::new()),
            replace_after_funnel_off: true,
        });
        let mgr1 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir1.path(),
                rt.handle().clone(),
                runner1.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let cfg1 = RemoteMCPSyncConfig {
            dot_resonant_dir: dir1.path().to_path_buf(),
            db_path: dir1.path().join("db.sqlite"),
            archive_dir: dir1.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };
        mgr1.sync(cfg1);
        for _ in 0..100 {
            let s = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.running
                && s.cleanup_warning
                    .as_deref()
                    .is_some_and(|w| w.contains("left untouched"))
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto1 = mgr1.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(dto1.running);
        assert!(dto1
            .cleanup_warning
            .as_deref()
            .is_some_and(|w| w.contains("left untouched")));
        assert_eq!(*runner1.off_subs.lock().unwrap(), vec!["funnel".to_string()]);
        assert_ne!(dto1.port, Some(DEFAULT_MCP_HTTP_PORT));
        mgr1.shutdown();

        // 2. Port 8443 becomes absent right after `funnel off`: `serve off` is skipped cleanly.
        let dir2 = tempfile::tempdir().unwrap();
        let state2 = dir2.path().join("mcp-tailscale-state.json");
        std::fs::write(&state2, "{corrupted").unwrap();
        let runner2 = Arc::new(InterposedRecoveryRunner {
            off_subs: Mutex::new(Vec::new()),
            replace_after_funnel_off: false,
        });
        let mgr2 = Arc::new(
            RemoteMCPManager::new_with_hooks(
                dir2.path(),
                rt.handle().clone(),
                runner2.clone(),
                Arc::new(|| Some("192.168.1.42".to_string())),
                Arc::new(|| Some(PathBuf::from("tailscale.exe"))),
                Duration::from_secs(60),
            )
            .unwrap(),
        );
        let cfg2 = RemoteMCPSyncConfig {
            dot_resonant_dir: dir2.path().to_path_buf(),
            db_path: dir2.path().join("db.sqlite"),
            archive_dir: dir2.path().to_path_buf(),
            settings_path: None,
            enabled: true,
            mode: RemoteMCPMode::Local,
            custom_public_url: String::new(),
            cloudflare_tunnel_token: None,
            secret_path_enabled: false,
            hipaa_mode: false,
        };
        mgr2.sync(cfg2);
        for _ in 0..100 {
            let s = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
            if s.running && s.tunnel_state == "ready" && s.cleanup_warning.is_none() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let dto2 = mgr2.status_dto(true, RemoteMCPMode::Local, "", false, false, false);
        assert!(dto2.running);
        assert!(dto2.cleanup_warning.is_none());
        assert_eq!(*runner2.off_subs.lock().unwrap(), vec!["funnel".to_string()]);
        mgr2.shutdown();
    }
}
