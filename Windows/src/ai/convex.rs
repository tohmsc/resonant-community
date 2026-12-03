use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OAuthProvider {
    Google,
    Github,
    Apple,
}

impl OAuthProvider {
    pub fn from_wire(raw: &str) -> Option<Self> {
        match raw.to_ascii_lowercase().as_str() {
            "google" => Some(Self::Google),
            "github" => Some(Self::Github),
            "apple" => Some(Self::Apple),
            _ => None,
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Self::Google => "google",
            Self::Github => "github",
            Self::Apple => "apple",
        }
    }
}

#[derive(Debug, Clone)]
pub struct AuthEnvironmentConfig {
    pub convex_url: String,
    pub auth_base_url: String,
}

impl AuthEnvironmentConfig {
    pub fn from_env() -> Self {
        Self {
            convex_url: std::env::var("RESONANT_CONVEX_URL")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_default(),
            auth_base_url: std::env::var("RESONANT_AUTH_URL")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_default(),
        }
    }

    pub fn account_url(&self) -> String {
        let base = self.auth_base_url.trim().trim_end_matches('/');
        if base.is_empty() {
            String::new()
        } else {
            format!("{base}/account")
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConvexUserProfile {
    pub user_id: Option<String>,
    pub email: Option<String>,
    pub name: Option<String>,
    pub avatar_url: Option<String>,
    pub subscription_tier: Option<String>,
}

#[derive(Debug, Clone)]
pub enum EmailSignInOutcome {
    SignedIn { token: String },
    NeedsEmailVerification,
}

#[derive(Debug, Clone)]
pub struct ConvexClient {
    config: AuthEnvironmentConfig,
    http: reqwest::Client,
}

impl ConvexClient {
    pub fn new(config: AuthEnvironmentConfig) -> Self {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .build()
            .unwrap_or_default();
        Self { config, http }
    }

    pub fn config(&self) -> &AuthEnvironmentConfig {
        &self.config
    }

    pub async fn call_function(
        &self,
        kind: &str, // "query" | "mutation" | "action"
        path: &str,
        args: serde_json::Value,
        bearer_token: Option<&str>,
    ) -> anyhow::Result<serde_json::Value> {
        let convex_url = self.config.convex_url.trim();
        if convex_url.is_empty() {
            anyhow::bail!("Hosted authentication service is not configured.");
        }
        let url = format!("{}/api/{kind}", convex_url.trim_end_matches('/'));
        let mut req = self.http.post(&url).json(&serde_json::json!({
            "path": path,
            "args": args,
            "format": "json"
        }));
        if let Some(tok) = bearer_token.filter(|s| !s.trim().is_empty()) {
            req = req.bearer_auth(tok.trim());
        }
        let resp = req.send().await?;
        let status = resp.status();
        let body: serde_json::Value = resp.json().await?;
        if !status.is_success() || body["status"].as_str() == Some("error") {
            let msg = body["errorMessage"]
                .as_str()
                .or_else(|| body["message"].as_str())
                .unwrap_or("Authentication request failed.");
            anyhow::bail!("{msg}");
        }
        Ok(body["value"].clone())
    }

    pub async fn fetch_current_user(
        &self,
        bearer_token: &str,
    ) -> anyhow::Result<ConvexUserProfile> {
        let val = self
            .call_function(
                "query",
                "users:getCurrentUser",
                serde_json::json!({}),
                Some(bearer_token),
            )
            .await?;
        Ok(ConvexUserProfile {
            user_id: val["_id"].as_str().map(String::from),
            email: val["email"].as_str().map(String::from),
            name: val["name"].as_str().map(String::from),
            avatar_url: val["image"].as_str().map(String::from),
            subscription_tier: val["subscriptionTier"].as_str().map(String::from),
        })
    }

    pub async fn sign_in_with_password(
        &self,
        email: &str,
        password: &str,
    ) -> anyhow::Result<EmailSignInOutcome> {
        let val = self
            .call_function(
                "action",
                "auth:signIn",
                serde_json::json!({
                    "provider": "password",
                    "params": { "email": email, "password": password, "flow": "signIn" }
                }),
                None,
            )
            .await?;
        if let Some(tok) = val["tokens"]["token"].as_str() {
            return Ok(EmailSignInOutcome::SignedIn {
                token: tok.to_string(),
            });
        }
        Ok(EmailSignInOutcome::NeedsEmailVerification)
    }

    pub async fn verify_code(&self, email: &str, code: &str) -> anyhow::Result<String> {
        let val = self
            .call_function(
                "action",
                "auth:signIn",
                serde_json::json!({
                    "provider": "email-otp",
                    "params": { "email": email, "code": code }
                }),
                None,
            )
            .await?;
        val["tokens"]["token"]
            .as_str()
            .map(String::from)
            .ok_or_else(|| anyhow::anyhow!("Invalid or expired verification code."))
    }

    pub async fn send_sign_in_code(&self, email: &str) -> anyhow::Result<()> {
        let _ = self
            .call_function(
                "action",
                "auth:signIn",
                serde_json::json!({
                    "provider": "email-otp",
                    "params": { "email": email }
                }),
                None,
            )
            .await?;
        Ok(())
    }

    pub async fn record_dictation_usage(
        &self,
        bearer_token: &str,
        word_count: usize,
        duration_seconds: f64,
    ) -> anyhow::Result<()> {
        let _ = self
            .call_function(
                "mutation",
                "usage:recordDictation",
                serde_json::json!({
                    "wordCount": word_count,
                    "durationSeconds": duration_seconds,
                    "platform": "windows"
                }),
                Some(bearer_token),
            )
            .await?;
        Ok(())
    }
}

enum OAuthHttpOutcome {
    Accepted(String),
    NotFound,
    BadRequest,
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (x, y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn evaluate_oauth_request(http_req: &str, expected_state: &str) -> OAuthHttpOutcome {
    let Some(first_line) = http_req.lines().next() else {
        return OAuthHttpOutcome::BadRequest;
    };
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("");
    if !method.eq_ignore_ascii_case("GET") {
        return OAuthHttpOutcome::BadRequest;
    }
    let (path_only, query_opt) = match target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (target, None),
    };
    if path_only != "/callback" {
        return OAuthHttpOutcome::NotFound;
    }
    let Some(query) = query_opt else {
        return OAuthHttpOutcome::BadRequest;
    };
    let mut params = HashMap::new();
    for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
        params.insert(k.into_owned(), v.into_owned());
    }
    let Some(state_val) = params.get("state") else {
        return OAuthHttpOutcome::BadRequest;
    };
    if expected_state.is_empty() || !constant_time_eq(state_val, expected_state) {
        return OAuthHttpOutcome::BadRequest;
    }
    let Some(token) = params
        .get("token")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    else {
        return OAuthHttpOutcome::BadRequest;
    };
    OAuthHttpOutcome::Accepted(token)
}

/// Runs a loopback HTTP server on 127.0.0.1:0 to capture desktop OAuth callback redirects.
pub async fn run_oauth_loopback<F>(
    auth_base_url: &str,
    provider: OAuthProvider,
    open_browser: F,
    mut cancel_rx: tokio::sync::oneshot::Receiver<()>,
) -> anyhow::Result<String>
where
    F: FnOnce(&str) -> anyhow::Result<()>,
{
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let expected_state = uuid::Uuid::new_v4().simple().to_string();
    let redirect = format!("http://127.0.0.1:{port}/callback");
    let auth_url = format!(
        "{}/signin?provider={}&redirect_uri={}&state={}&source=desktop",
        auth_base_url.trim_end_matches('/'),
        provider.wire(),
        url::form_urlencoded::byte_serialize(redirect.as_bytes()).collect::<String>(),
        expected_state
    );
    open_browser(&auth_url)?;

    let timeout = tokio::time::sleep(Duration::from_secs(300));
    tokio::pin!(timeout);

    loop {
        tokio::select! {
            _ = &mut cancel_rx => {
                anyhow::bail!("Sign-in was cancelled.");
            }
            _ = &mut timeout => {
                anyhow::bail!("Sign-in timed out waiting for OAuth callback.");
            }
            accept_res = listener.accept() => {
                let (mut socket, _) = accept_res?;
                let mut buf = vec![0u8; 8192];
                let read_deadline = tokio::time::sleep(Duration::from_secs(10));
                tokio::pin!(read_deadline);
                let n_opt = tokio::select! {
                    _ = &mut cancel_rx => {
                        anyhow::bail!("Sign-in was cancelled.");
                    }
                    _ = &mut timeout => {
                        anyhow::bail!("Sign-in timed out waiting for OAuth callback.");
                    }
                    _ = &mut read_deadline => {
                        None
                    }
                    read_res = socket.read(&mut buf) => {
                        Some(read_res.unwrap_or(0))
                    }
                };
                let Some(n) = n_opt else {
                    continue;
                };
                let req_text = String::from_utf8_lossy(&buf[..n]);
                match evaluate_oauth_request(&req_text, &expected_state) {
                    OAuthHttpOutcome::Accepted(token) => {
                        let html = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<html><body style=\"font-family:system-ui;background:#111;color:#fff;display:grid;place-items:center;height:100vh\"><div><h2>Signed in to Resonant</h2><p>You can close this browser tab and return to Resonant.</p></div></body></html>";
                        let _ = tokio::time::timeout(
                            Duration::from_secs(5),
                            socket.write_all(html.as_bytes()),
                        )
                        .await;
                        return Ok(token);
                    }
                    OAuthHttpOutcome::NotFound => {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(5),
                            socket.write_all(
                                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            ),
                        )
                        .await;
                    }
                    OAuthHttpOutcome::BadRequest => {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(5),
                            socket.write_all(
                                b"HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                            ),
                        )
                        .await;
                    }
                }
            }
        }
    }
}

#[cfg(test)]
fn parse_callback_query(http_req: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let Some(first_line) = http_req.lines().next() else {
        return map;
    };
    let Some(path) = first_line.split_whitespace().nth(1) else {
        return map;
    };
    let Some((_, query)) = path.split_once('?') else {
        return map;
    };
    for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
        map.insert(k.into_owned(), v.into_owned());
    }
    map
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_oauth_callback_query_token() {
        let req = "GET /callback?token=abc_123&state=ok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        let q = parse_callback_query(req);
        assert_eq!(q.get("token").map(String::as_str), Some("abc_123"));
    }

    #[test]
    fn validates_oauth_path_state_and_token() {
        assert!(matches!(
            evaluate_oauth_request("GET /favicon.ico HTTP/1.1\r\n\r\n", "st1"),
            OAuthHttpOutcome::NotFound
        ));
        assert!(matches!(
            evaluate_oauth_request("GET /callback?token=tok&state=wrong HTTP/1.1\r\n\r\n", "st1"),
            OAuthHttpOutcome::BadRequest
        ));
        assert!(matches!(
            evaluate_oauth_request("GET /callback?code=c&state=st1 HTTP/1.1\r\n\r\n", "st1"),
            OAuthHttpOutcome::BadRequest
        ));
        assert!(matches!(
            evaluate_oauth_request("GET /callback?token=tok_ok&state=st1 HTTP/1.1\r\n\r\n", "st1"),
            OAuthHttpOutcome::Accepted(ref t) if t == "tok_ok"
        ));
    }

    #[test]
    fn default_production_endpoints_match_resonant() {
        let cfg = AuthEnvironmentConfig {
            convex_url: "https://example.convex.cloud".to_string(),
            auth_base_url: "https://auth.example.com".to_string(),
        };
        assert_eq!(cfg.account_url(), "https://auth.example.com/account");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn silent_connection_does_not_block_oauth_cancellation() {
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        let (url_tx, url_rx) = tokio::sync::oneshot::channel::<String>();
        let task = tokio::spawn(async move {
            run_oauth_loopback(
                "https://www.onresonant.com",
                OAuthProvider::Google,
                move |auth_url| {
                    let _ = url_tx.send(auth_url.to_string());
                    Ok(())
                },
                rx,
            )
            .await
        });

        let auth_url = url_rx.await.unwrap();
        let parsed = url::Url::parse(&auth_url).unwrap();
        let redirect = parsed
            .query_pairs()
            .find(|(k, _)| k == "redirect_uri")
            .map(|(_, v)| v.into_owned())
            .unwrap();
        let redir_url = url::Url::parse(&redirect).unwrap();
        let port = redir_url.port().unwrap();

        // Hold an open socket that sends zero bytes so a blocking read would hang cancellation.
        let _silent_socket = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        let _ = tx.send(());

        let res = tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .expect("cancellation must pre-empt silent socket read")
            .unwrap();
        assert!(res.is_err());
    }
}
