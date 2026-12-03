use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryShape {
    StandardCommand,
    TypedStdio,
    LocalArray,
    CopilotLocal,
    ActiveCommand,
}

#[derive(Debug, Clone)]
pub enum ConfigFormat {
    JsonAt { key_path: Vec<&'static str>, shape: EntryShape },
    CodexToml,
}

#[derive(Debug, Clone)]
pub struct MCPClientDef {
    pub id: &'static str,
    pub name: &'static str,
    pub detect_paths: Vec<String>,
    pub binaries: Vec<&'static str>,
    pub config_path: Option<String>,
    pub format: Option<ConfigFormat>,
    pub manual_note: Option<&'static str>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MCPClientDTO {
    pub id: String,
    pub name: String,
    pub detected: bool,
    pub connected: bool,
    pub supports_auto_connect: bool,
    pub config_path: Option<String>,
    pub manual_note: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MCPSnapshotDTO {
    pub enabled: bool,
    pub active: bool,
    pub command: String,
    pub connected_count: usize,
    pub detected_count: usize,
    pub clients: Vec<MCPClientDTO>,
}

pub struct MCPManager {
    pub server_command: String,
    clients: Vec<MCPClientDef>,
}

impl MCPManager {
    pub fn for_current_exe() -> Self {
        let exe = std::env::current_exe()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|_| "resonant.exe".to_string());
        Self {
            server_command: format!("\"{exe}\" --mcp"),
            clients: build_windows_catalog(),
        }
    }

    pub fn with_command_and_clients(command: String, clients: Vec<MCPClientDef>) -> Self {
        Self {
            server_command: command,
            clients,
        }
    }

    pub fn mcp_exe_path(&self) -> String {
        std::env::current_exe()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|_| "resonant.exe".to_string())
    }

    pub fn clients_snapshot(&self, enabled: bool) -> MCPSnapshotDTO {
        let mut dtos = Vec::with_capacity(self.clients.len());
        let mut connected_count = 0usize;
        let mut detected_count = 0usize;

        for c in &self.clients {
            let detected = is_client_detected(c);
            let connected = is_client_connected(c);
            if detected {
                detected_count += 1;
            }
            if connected {
                connected_count += 1;
            }
            dtos.push(MCPClientDTO {
                id: c.id.to_string(),
                name: c.name.to_string(),
                detected,
                connected,
                supports_auto_connect: c.config_path.is_some() && c.format.is_some(),
                config_path: c.config_path.as_deref().map(expand_env_path).map(|p| p.to_string_lossy().to_string()),
                manual_note: c.manual_note.map(|s| s.replace("<command>", &self.server_command)),
            });
        }

        MCPSnapshotDTO {
            enabled,
            active: enabled || connected_count > 0,
            command: self.server_command.clone(),
            connected_count,
            detected_count,
            clients: dtos,
        }
    }

    pub fn connect_client(&self, id: &str) -> anyhow::Result<()> {
        let client = self
            .clients
            .iter()
            .find(|c| c.id == id)
            .ok_or_else(|| anyhow::anyhow!("Unknown MCP client {id}"))?;
        let Some(raw_path) = &client.config_path else {
            anyhow::bail!("{} requires manual MCP setup.", client.name);
        };
        let path = expand_env_path(raw_path);
        let format = client
            .format
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("No config writer for {}", client.name))?;
        write_client_entry(&path, format, &self.mcp_exe_path())
    }

    pub fn disconnect_client(&self, id: &str) -> anyhow::Result<()> {
        let client = self
            .clients
            .iter()
            .find(|c| c.id == id)
            .ok_or_else(|| anyhow::anyhow!("Unknown MCP client {id}"))?;
        if let (Some(raw_path), Some(format)) = (&client.config_path, &client.format) {
            let path = expand_env_path(raw_path);
            remove_client_entry(&path, format)?;
        }
        Ok(())
    }

    pub fn connect_all_detected(&self) -> usize {
        let mut count = 0;
        for c in &self.clients {
            if is_client_detected(c) && c.config_path.is_some() && self.connect_client(c.id).is_ok() {
                count += 1;
            }
        }
        count
    }

    pub fn disconnect_all(&self) {
        for c in &self.clients {
            let _ = self.disconnect_client(c.id);
        }
    }

    pub fn detected_client_names(&self) -> Vec<String> {
        self.clients
            .iter()
            .filter(|c| is_client_detected(c))
            .map(|c| c.name.to_string())
            .collect()
    }
}

pub fn expand_env_path(raw: &str) -> PathBuf {
    let mut s = raw.to_string();
    if let Ok(home) = std::env::var("USERPROFILE") {
        if let Some(rest) = s.strip_prefix("~/") {
            s = format!("{home}\\{rest}");
        }
        s = s.replace("%USERPROFILE%", &home);
    }
    if let Ok(appdata) = std::env::var("APPDATA") {
        s = s.replace("%APPDATA%", &appdata);
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        s = s.replace("%LOCALAPPDATA%", &local);
    }
    PathBuf::from(s.replace('/', "\\"))
}

fn is_client_detected(c: &MCPClientDef) -> bool {
    if c.detect_paths.iter().any(|p| expand_env_path(p).exists()) {
        return true;
    }
    if let Some(cfg) = &c.config_path {
        let p = expand_env_path(cfg);
        if p.exists() || p.parent().is_some_and(Path::exists) {
            return true;
        }
    }
    if !c.binaries.is_empty() {
        if let Ok(path_env) = std::env::var("PATH") {
            for dir in std::env::split_paths(&path_env) {
                for bin in &c.binaries {
                    if dir.join(format!("{bin}.exe")).exists()
                        || dir.join(format!("{bin}.cmd")).exists()
                        || dir.join(bin).exists()
                    {
                        return true;
                    }
                }
            }
        }
    }
    false
}

fn is_client_connected(c: &MCPClientDef) -> bool {
    let (Some(raw_path), Some(format)) = (&c.config_path, &c.format) else {
        return false;
    };
    let path = expand_env_path(raw_path);
    let Ok(raw) = std::fs::read_to_string(path) else {
        return false;
    };
    match format {
        ConfigFormat::CodexToml => raw.contains("[mcp_servers.resonant]"),
        ConfigFormat::JsonAt { key_path, .. } => {
            let Ok(mut root) = serde_json::from_str::<Value>(&raw) else {
                return false;
            };
            let mut cur = &mut root;
            for k in key_path {
                cur = &mut cur[*k];
            }
            cur.get("resonant").is_some()
        }
    }
}

fn build_json_entry(exe_path: &str, shape: EntryShape) -> Value {
    match shape {
        EntryShape::StandardCommand => json!({ "command": exe_path, "args": ["--mcp"] }),
        EntryShape::TypedStdio => json!({ "type": "stdio", "command": exe_path, "args": ["--mcp"] }),
        EntryShape::LocalArray => json!({ "type": "local", "command": [exe_path, "--mcp"], "enabled": true }),
        EntryShape::CopilotLocal => json!({ "type": "local", "command": exe_path, "args": ["--mcp"], "tools": ["*"] }),
        EntryShape::ActiveCommand => json!({ "command": exe_path, "args": ["--mcp"], "isActive": true }),
    }
}

fn write_client_entry(path: &Path, format: &ConfigFormat, exe_path: &str) -> anyhow::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match format {
        ConfigFormat::CodexToml => {
            let existing = std::fs::read_to_string(path).unwrap_or_default();
            let cleaned = strip_codex_resonant_section(&existing);
            let escaped = exe_path.replace('\\', "\\\\");
            let block = format!("\n[mcp_servers.resonant]\ncommand = \"{escaped}\"\nargs = [\"--mcp\"]\n");
            std::fs::write(path, format!("{}{block}", cleaned.trim_end()))?;
            Ok(())
        }
        ConfigFormat::JsonAt { key_path, shape } => {
            let mut root = std::fs::read_to_string(path)
                .ok()
                .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                .filter(|v| v.is_object())
                .unwrap_or_else(|| json!({}));

            let mut cur = &mut root;
            for key in key_path {
                if !cur.get(*key).is_some_and(|v| v.is_object()) {
                    cur[*key] = json!({});
                }
                cur = &mut cur[*key];
            }
            if let Some(map) = cur.as_object_mut() {
                map.insert("resonant".to_string(), build_json_entry(exe_path, *shape));
            }
            std::fs::write(path, serde_json::to_string_pretty(&root)?)?;
            Ok(())
        }
    }
}

fn remove_client_entry(path: &Path, format: &ConfigFormat) -> anyhow::Result<()> {
    if !path.exists() {
        return Ok(());
    }
    let raw = std::fs::read_to_string(path)?;
    match format {
        ConfigFormat::CodexToml => {
            let cleaned = strip_codex_resonant_section(&raw);
            std::fs::write(path, cleaned)?;
        }
        ConfigFormat::JsonAt { key_path, .. } => {
            if let Ok(mut root) = serde_json::from_str::<Value>(&raw) {
                let mut cur = &mut root;
                for key in key_path {
                    cur = &mut cur[*key];
                }
                if let Some(map) = cur.as_object_mut() {
                    map.remove("resonant");
                }
                std::fs::write(path, serde_json::to_string_pretty(&root)?)?;
            }
        }
    }
    Ok(())
}

fn strip_codex_resonant_section(toml: &str) -> String {
    let mut out = Vec::new();
    let mut skipping = false;
    for line in toml.lines() {
        let trimmed = line.trim();
        if trimmed == "[mcp_servers.resonant]" {
            skipping = true;
            continue;
        }
        if skipping && trimmed.starts_with('[') {
            skipping = false;
        }
        if !skipping {
            out.push(line);
        }
    }
    out.join("\n")
}

fn json_std(path: &str) -> Option<ConfigFormat> {
    let _ = path;
    Some(ConfigFormat::JsonAt {
        key_path: vec!["mcpServers"],
        shape: EntryShape::StandardCommand,
    })
}

fn build_windows_catalog() -> Vec<MCPClientDef> {
    let c = |id: &'static str, name: &'static str, paths: Vec<&str>, bins: Vec<&'static str>, cfg: Option<&str>, fmt: Option<ConfigFormat>, manual: Option<&'static str>| {
        MCPClientDef {
            id,
            name,
            detect_paths: paths.into_iter().map(String::from).collect(),
            binaries: bins,
            config_path: cfg.map(String::from),
            format: fmt,
            manual_note: manual,
        }
    };
    vec![
        c("claude-code", "Claude Code", vec!["~/.claude"], vec!["claude"], Some("~/.claude.json"), json_std(""), None),
        c("claude-desktop", "Claude Desktop", vec!["%LOCALAPPDATA%/Programs/Claude"], vec![], Some("%APPDATA%/Claude/claude_desktop_config.json"), json_std(""), None),
        c("cursor", "Cursor", vec!["~/.cursor", "%LOCALAPPDATA%/Programs/cursor"], vec!["cursor"], Some("~/.cursor/mcp.json"), json_std(""), None),
        c("vscode", "VS Code", vec!["%APPDATA%/Code", "%LOCALAPPDATA%/Programs/Microsoft VS Code"], vec!["code"], Some("%APPDATA%/Code/User/mcp.json"), Some(ConfigFormat::JsonAt { key_path: vec!["servers"], shape: EntryShape::TypedStdio }), None),
        c("codex", "Codex", vec!["~/.codex"], vec!["codex"], Some("~/.codex/config.toml"), Some(ConfigFormat::CodexToml), None),
        c("gemini-cli", "Gemini CLI", vec!["~/.gemini"], vec!["gemini"], Some("~/.gemini/settings.json"), json_std(""), None),
        c("copilot-cli", "GitHub Copilot CLI", vec!["~/.copilot"], vec!["copilot"], Some("~/.copilot/mcp-config.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcpServers"], shape: EntryShape::CopilotLocal }), None),
        c("windsurf", "Windsurf", vec!["~/.codeium/windsurf", "%LOCALAPPDATA%/Programs/Windsurf"], vec!["windsurf"], Some("~/.config/devin/mcp_config.json"), json_std(""), None),
        c("cline", "Cline", vec!["~/.cline"], vec!["cline"], Some("~/.cline/data/settings/cline_mcp_settings.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcpServers"], shape: EntryShape::TypedStdio }), None),
        c("antigravity", "Antigravity", vec!["~/.antigravity", "~/.gemini/config"], vec!["antigravity", "agy"], Some("~/.gemini/config/mcp_config.json"), json_std(""), None),
        c("jetbrains", "JetBrains AI Assistant", vec!["%APPDATA%/JetBrains"], vec![], None, None, Some("In your JetBrains IDE: Settings › Tools › AI Assistant › Model Context Protocol › Add, choose STDIO and paste <command>.")),
        c("junie", "Junie", vec!["~/.junie"], vec!["junie"], Some("~/.junie/mcp/mcp.json"), json_std(""), None),
        c("kiro", "Kiro", vec!["~/.kiro"], vec!["kiro", "kiro-cli"], Some("~/.kiro/settings/mcp.json"), json_std(""), None),
        c("opencode", "OpenCode", vec!["~/.config/opencode"], vec!["opencode"], Some("~/.config/opencode/opencode.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcp"], shape: EntryShape::LocalArray }), None),
        c("zed", "Zed", vec!["%APPDATA%/Zed"], vec!["zed"], None, None, Some("In %APPDATA%\\Zed\\settings.json add under context_servers: resonant.")),
        c("roo-code", "Roo Code", vec!["%APPDATA%/Code/User/globalStorage/rooveterinaryinc.roo-cline"], vec![], Some("%APPDATA%/Code/User/globalStorage/rooveterinaryinc.roo-cline/settings/mcp_settings.json"), json_std(""), None),
        c("kilo-code", "Kilo Code", vec!["~/.kilocode", "~/.config/kilo"], vec!["kilo"], None, None, Some("Add resonant STDIO entry to your Kilo Code config.")),
        c("amp", "Amp", vec!["~/.config/amp"], vec!["amp"], Some("~/.config/amp/settings.json"), Some(ConfigFormat::JsonAt { key_path: vec!["amp.mcpServers"], shape: EntryShape::StandardCommand }), None),
        c("warp", "Warp", vec!["~/.warp"], vec![], Some("~/.warp/.mcp.json"), json_std(""), None),
        c("continue", "Continue", vec!["~/.continue"], vec!["cn"], None, None, Some("In %USERPROFILE%\\.continue\\config.yaml add - name: resonant, command: <command>.")),
        c("lm-studio", "LM Studio", vec!["~/.lmstudio"], vec!["lms"], Some("~/.lmstudio/mcp.json"), json_std(""), None),
        c("trae", "Trae", vec!["%LOCALAPPDATA%/Programs/Trae"], vec!["trae"], None, None, Some("In Trae: Settings › MCP › Add manually with <command>.")),
        c("qwen-code", "Qwen Code", vec!["~/.qwen"], vec!["qwen"], Some("~/.qwen/settings.json"), json_std(""), None),
        c("factory", "Factory Droid", vec!["~/.factory"], vec!["droid"], Some("~/.factory/mcp.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcpServers"], shape: EntryShape::TypedStdio }), None),
        c("auggie", "Augment Auggie", vec!["~/.augment"], vec!["auggie"], Some("~/.augment/settings.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcpServers"], shape: EntryShape::TypedStdio }), None),
        c("goose", "Goose", vec!["~/.config/goose"], vec!["goose"], None, None, Some("Run goose configure › Add Extension with <command>.")),
        c("crush", "Crush", vec!["~/.config/crush"], vec!["crush"], Some("~/.config/crush/crush.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcp"], shape: EntryShape::TypedStdio }), None),
        c("openclaw", "OpenClaw", vec!["~/.openclaw"], vec!["openclaw"], Some("~/.openclaw/openclaw.json"), json_std(""), None),
        c("jan", "Jan", vec!["%APPDATA%/Jan"], vec!["jan"], Some("%APPDATA%/Jan/data/mcp_config.json"), Some(ConfigFormat::JsonAt { key_path: vec!["mcpServers"], shape: EntryShape::ActiveCommand }), None),
        c("anythingllm", "AnythingLLM", vec!["%APPDATA%/anythingllm-desktop"], vec![], Some("%APPDATA%/anythingllm-desktop/storage/plugins/anythingllm_mcp_servers.json"), json_std(""), None),
        c("tabnine", "Tabnine", vec!["~/.tabnine"], vec!["tabnine"], Some("~/.tabnine/agent/settings.json"), json_std(""), None),
        c("pi", "pi", vec!["~/.pi/agent"], vec!["pi"], Some("~/.pi/agent/mcp.json"), json_std(""), None),
        c("amazon-q", "Amazon Q CLI", vec!["~/.aws/amazonq"], vec!["q"], Some("~/.aws/amazonq/mcp.json"), json_std(""), None),
        c("kimi", "Kimi Code", vec!["~/.kimi-code"], vec!["kimi"], Some("~/.kimi-code/mcp.json"), json_std(""), None),
        c("void", "Void", vec!["~/.void-editor"], vec!["void"], Some("~/.void-editor/mcp.json"), json_std(""), None),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_and_removes_json_and_toml_mcp_entries() {
        let dir = tempfile::tempdir().unwrap();
        let json_path = dir.path().join("mcp.json");
        std::fs::write(&json_path, r#"{"other":{"command":"foo"}}"#).unwrap();
        let fmt = ConfigFormat::JsonAt {
            key_path: vec!["mcpServers"],
            shape: EntryShape::StandardCommand,
        };
        write_client_entry(&json_path, &fmt, "C:\\Resonant\\resonant.exe").unwrap();
        let content = std::fs::read_to_string(&json_path).unwrap();
        assert!(content.contains("\"resonant\""));
        assert!(content.contains("\"other\""));
        remove_client_entry(&json_path, &fmt).unwrap();
        let cleaned = std::fs::read_to_string(&json_path).unwrap();
        assert!(!cleaned.contains("\"resonant\""));
        assert!(cleaned.contains("\"other\""));

        let toml_path = dir.path().join("config.toml");
        std::fs::write(&toml_path, "model = \"gpt-5\"\n").unwrap();
        write_client_entry(&toml_path, &ConfigFormat::CodexToml, "C:\\Resonant\\resonant.exe").unwrap();
        let t1 = std::fs::read_to_string(&toml_path).unwrap();
        assert!(t1.contains("[mcp_servers.resonant]"));
        remove_client_entry(&toml_path, &ConfigFormat::CodexToml).unwrap();
        let t2 = std::fs::read_to_string(&toml_path).unwrap();
        assert!(!t2.contains("[mcp_servers.resonant]"));
        assert!(t2.contains("model = \"gpt-5\""));
    }
}
