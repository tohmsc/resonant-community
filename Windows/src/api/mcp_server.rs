use crate::api::workspace_tools::WorkspaceTools;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;

#[derive(Debug, Deserialize)]
pub struct JSONRPCRequest {
    #[allow(dead_code)]
    pub jsonrpc: Option<String>,
    pub id: Option<Value>,
    pub method: String,
    pub params: Option<Value>,
}

const SUPPORTED_MCP_PROTOCOL_VERSIONS: [&str; 3] = ["2025-06-18", "2025-03-26", "2024-11-05"];

#[derive(Debug, Serialize)]
pub struct JSONRPCResponse {
    jsonrpc: &'static str,
    id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<Value>,
}

pub struct MCPServer {
    pub db_path: PathBuf,
    pub archive_dir: PathBuf,
    pub settings_path: Option<PathBuf>,
    pub hipaa_mode: bool,
}

impl MCPServer {
    pub fn new(db_path: PathBuf, archive_dir: PathBuf, hipaa_mode: bool) -> Self {
        Self::with_settings_path(db_path, archive_dir, None, hipaa_mode)
    }

    pub fn with_settings_path(
        db_path: PathBuf,
        archive_dir: PathBuf,
        settings_path: Option<PathBuf>,
        hipaa_mode: bool,
    ) -> Self {
        Self {
            db_path,
            archive_dir,
            settings_path,
            hipaa_mode,
        }
    }

    fn current_hipaa_mode(&self) -> bool {
        if let Some(ref sp) = self.settings_path {
            // Fail closed if policy file cannot be read, parsed, or explicitly cleared.
            let Ok(raw) = std::fs::read_to_string(sp) else {
                return true;
            };
            let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                return true;
            };
            return val
                .get("hipaaMode")
                .and_then(Value::as_bool)
                .unwrap_or(true);
        }
        self.hipaa_mode
    }

    pub fn run_stdio(&self) -> anyhow::Result<()> {
        let stdin = std::io::stdin();
        let stdout = std::io::stdout();
        let mut reader = BufReader::new(stdin.lock());
        let mut writer = stdout.lock();
        self.run_with_io(&mut reader, &mut writer)
    }

    pub fn run_with_io<R: BufRead, W: Write>(
        &self,
        reader: &mut R,
        writer: &mut W,
    ) -> anyhow::Result<()> {
        let mut line = String::new();
        loop {
            line.clear();
            let n = reader.read_line(&mut line)?;
            if n == 0 {
                break;
            }
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let req: JSONRPCRequest = match serde_json::from_str(trimmed) {
                Ok(r) => r,
                Err(_) => {
                    let resp = JSONRPCResponse {
                        jsonrpc: "2.0",
                        id: Value::Null,
                        result: None,
                        error: Some(json!({ "code": -32700, "message": "Parse error" })),
                    };
                    writeln!(writer, "{}", serde_json::to_string(&resp)?)?;
                    writer.flush()?;
                    continue;
                }
            };
            if let Some(resp) = self.dispatch(&req) {
                writeln!(writer, "{}", serde_json::to_string(&resp)?)?;
                writer.flush()?;
            }
        }
        Ok(())
    }

    pub fn dispatch(&self, req: &JSONRPCRequest) -> Option<JSONRPCResponse> {
        self.dispatch_with_protocol(req, "2024-11-05", false)
    }

    pub fn dispatch_http(&self, req: &JSONRPCRequest) -> Option<JSONRPCResponse> {
        self.dispatch_with_protocol(req, "2025-03-26", true)
    }

    fn dispatch_with_protocol(
        &self,
        req: &JSONRPCRequest,
        default_protocol_version: &str,
        negotiate_protocol: bool,
    ) -> Option<JSONRPCResponse> {
        if req.method.starts_with("notifications/") {
            return None;
        }
        let id = req.id.clone().unwrap_or(Value::Null);
        let resp = match req.method.as_str() {
            "initialize" => {
                let requested = req
                    .params
                    .as_ref()
                    .and_then(|v| v.get("protocolVersion"))
                    .and_then(Value::as_str);
                let negotiated = if negotiate_protocol {
                    requested
                        .filter(|v| SUPPORTED_MCP_PROTOCOL_VERSIONS.contains(v))
                        .unwrap_or(default_protocol_version)
                } else {
                    default_protocol_version
                };
                JSONRPCResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(json!({
                        "protocolVersion": negotiated,
                        "capabilities": { "tools": { "listChanged": false } },
                        "serverInfo": { "name": "resonant", "version": "1.0.0" }
                    })),
                    error: None,
                }
            }
            "ping" => JSONRPCResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({})),
                error: None,
            },
            "tools/list" => {
                let tools: Vec<Value> = WorkspaceTools::all_tools()
                    .into_iter()
                    .map(|t| {
                        json!({
                            "name": t.name,
                            "description": t.description,
                            "inputSchema": t.input_schema
                        })
                    })
                    .collect();
                JSONRPCResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(json!({ "tools": tools })),
                    error: None,
                }
            }
            "tools/call" => {
                let Some(params) = req.params.as_ref().and_then(|v| v.as_object()) else {
                    return if req.id.is_none() && negotiate_protocol {
                        None
                    } else {
                        Some(JSONRPCResponse {
                            jsonrpc: "2.0",
                            id,
                            result: None,
                            error: Some(json!({ "code": -32602, "message": "Invalid params" })),
                        })
                    };
                };
                let Some(tool_name) = params.get("name").and_then(|v| v.as_str()) else {
                    return if req.id.is_none() && negotiate_protocol {
                        None
                    } else {
                        Some(JSONRPCResponse {
                            jsonrpc: "2.0",
                            id,
                            result: None,
                            error: Some(json!({ "code": -32602, "message": "Missing tool name" })),
                        })
                    };
                };
                let args = params
                    .get("arguments")
                    .and_then(|v| v.as_object())
                    .cloned()
                    .unwrap_or_default();
                let live_hipaa = self.current_hipaa_mode();
                let res = WorkspaceTools::handle_with_settings(
                    tool_name,
                    &args,
                    &self.db_path,
                    Some(&self.archive_dir),
                    self.settings_path.as_deref(),
                    live_hipaa,
                );
                let formatted = serde_json::to_string_pretty(&res.payload).unwrap_or_default();
                JSONRPCResponse {
                    jsonrpc: "2.0",
                    id,
                    result: Some(json!({
                        "content": [{ "type": "text", "text": formatted }],
                        "isError": res.is_error
                    })),
                    error: None,
                }
            }
            _ => JSONRPCResponse {
                jsonrpc: "2.0",
                id,
                result: None,
                error: Some(json!({ "code": -32601, "message": "Method not found" })),
            },
        };
        if req.id.is_none() && negotiate_protocol {
            return None;
        }
        Some(resp)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn mcp_stdio_initialize_tools_list_and_call_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let srv = MCPServer::new(dir.path().join("db.sqlite"), dir.path().to_path_buf(), false);
        let input = concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch_capabilities\",\"arguments\":{}}}\n"
        );
        let mut reader = Cursor::new(input.as_bytes());
        let mut out = Vec::new();
        srv.run_with_io(&mut reader, &mut out).unwrap();
        let lines: Vec<Value> = String::from_utf8(out)
            .unwrap()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0]["result"]["protocolVersion"], "2024-11-05");
        assert!(!lines[1]["result"]["tools"].as_array().unwrap().is_empty());
        assert_eq!(lines[2]["result"]["isError"], false);
    }

    #[test]
    fn mcp_reloads_live_hipaa_policy_per_tool_call() {
        let dir = tempfile::tempdir().unwrap();
        let settings_path = dir.path().join("settings.json");
        std::fs::write(&settings_path, r#"{"hipaaMode": false}"#).unwrap();
        let srv = MCPServer::with_settings_path(
            dir.path().join("db.sqlite"),
            dir.path().to_path_buf(),
            Some(settings_path.clone()),
            false,
        );
        let req = JSONRPCRequest {
            jsonrpc: Some("2.0".into()),
            id: Some(json!(1)),
            method: "tools/call".into(),
            params: Some(json!({ "name": "get_personalization_memory", "arguments": {} })),
        };
        let r1 = srv.dispatch(&req).unwrap();
        assert_eq!(r1.result.as_ref().unwrap()["isError"], false);

        std::fs::write(&settings_path, r#"{"hipaaMode": true}"#).unwrap();
        let r2 = srv.dispatch(&req).unwrap();
        assert_eq!(r2.result.as_ref().unwrap()["isError"], true);

        // Missing key, corrupt JSON, or removed settings file must fail closed.
        std::fs::write(&settings_path, r#"{}"#).unwrap();
        let r3 = srv.dispatch(&req).unwrap();
        assert_eq!(r3.result.as_ref().unwrap()["isError"], true);

        std::fs::write(&settings_path, b"not-json").unwrap();
        let r4 = srv.dispatch(&req).unwrap();
        assert_eq!(r4.result.as_ref().unwrap()["isError"], true);

        std::fs::remove_file(&settings_path).unwrap();
        let r5 = srv.dispatch(&req).unwrap();
        assert_eq!(r5.result.as_ref().unwrap()["isError"], true);
    }
}
