use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use std::net::IpAddr;
use std::time::Duration;

type HmacSha256 = Hmac<Sha256>;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WebhookDeliveryRecord {
    pub id: String,
    pub event: String,
    pub webhook_url: String,
    pub state: String, // "pending" | "delivered" | "failed"
    pub attempts: usize,
    pub last_error: Option<String>,
    pub last_status_code: Option<u16>,
    pub created_at: String,
    pub last_attempt_at: Option<String>,
    pub next_attempt_at: Option<String>,
}

pub fn validate_webhook_url(raw: &str) -> bool {
    let Ok(parsed) = url::Url::parse(raw.trim()) else {
        return false;
    };
    let Some(host) = parsed.host_str() else {
        return false;
    };
    match parsed.scheme() {
        "https" => true,
        "http" => {
            let clean = host.trim_start_matches('[').trim_end_matches(']');
            clean.eq_ignore_ascii_case("localhost")
                || clean.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
        }
        _ => false,
    }
}

pub fn sign_webhook_payload(secret: &str, payload: &[u8]) -> String {
    let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).expect("HMAC accepts any key size");
    mac.update(payload);
    let digest = mac.finalize().into_bytes();
    format!("sha256={}", hex::encode(digest))
}

pub struct WebhookDispatcher {
    http: reqwest::Client,
}

impl Default for WebhookDispatcher {
    fn default() -> Self {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(10))
            .build()
            .unwrap_or_default();
        Self { http }
    }
}

impl WebhookDispatcher {
    pub async fn deliver(
        &self,
        url: &str,
        secret: &str,
        event: &str,
        payload: &serde_json::Value,
    ) -> WebhookDeliveryRecord {
        let id = uuid::Uuid::new_v4().to_string();
        let now = chrono::Utc::now().to_rfc3339();
        if !validate_webhook_url(url) {
            return WebhookDeliveryRecord {
                id,
                event: event.to_string(),
                webhook_url: url.to_string(),
                state: "failed".to_string(),
                attempts: 0,
                last_error: Some("Webhook URL must use https:// (or http://localhost).".to_string()),
                last_status_code: None,
                created_at: now.clone(),
                last_attempt_at: Some(now),
                next_attempt_at: None,
            };
        }

        let body_bytes = serde_json::to_vec(payload).unwrap_or_default();
        let mut req = self
            .http
            .post(url.trim())
            .header("Content-Type", "application/json")
            .header("X-Resonant-Event", event)
            .header("X-Resonant-Delivery", &id);
        if !secret.trim().is_empty() {
            req = req.header("X-Resonant-Signature", sign_webhook_payload(secret.trim(), &body_bytes));
        }
        req = req.body(body_bytes);

        match req.send().await {
            Ok(resp) => {
                let code = resp.status().as_u16();
                let ok = resp.status().is_success();
                WebhookDeliveryRecord {
                    id,
                    event: event.to_string(),
                    webhook_url: url.to_string(),
                    state: if ok { "delivered" } else { "failed" }.to_string(),
                    attempts: 1,
                    last_error: if ok { None } else { Some(format!("HTTP {code}")) },
                    last_status_code: Some(code),
                    created_at: now.clone(),
                    last_attempt_at: Some(now),
                    next_attempt_at: None,
                }
            }
            Err(err) => WebhookDeliveryRecord {
                id,
                event: event.to_string(),
                webhook_url: url.to_string(),
                state: "failed".to_string(),
                attempts: 1,
                last_error: Some(err.to_string()),
                last_status_code: None,
                created_at: now.clone(),
                last_attempt_at: Some(now),
                next_attempt_at: None,
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signs_webhook_payload_deterministically() {
        let sig = sign_webhook_payload("secret_key", b"{\"hello\":\"world\"}");
        assert!(sig.starts_with("sha256="));
        assert_eq!(sig.len(), "sha256=".len() + 64);
    }

    #[test]
    fn rejects_non_https_remote_urls() {
        assert!(validate_webhook_url("https://hooks.example.com/resonant"));
        assert!(validate_webhook_url("http://127.0.0.1:8080/hook"));
        assert!(!validate_webhook_url("http://hooks.example.com/hook"));
    }
}
