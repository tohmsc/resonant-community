use std::sync::Arc;

use serde_json::{Map, Value};
use url::Url;

use crate::app_state::{AppState, HostEvent, Surface};
use crate::ui::{
    bridge_ai_writing, bridge_home, bridge_meetings, bridge_models, bridge_settings,
};

#[derive(Debug, Clone)]
pub struct BridgeError {
    pub message: String,
}

impl BridgeError {
    pub fn new(msg: impl Into<String>) -> Self {
        Self {
            message: msg.into(),
        }
    }
}

impl std::fmt::Display for BridgeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for BridgeError {}

impl From<anyhow::Error> for BridgeError {
    fn from(value: anyhow::Error) -> Self {
        Self::new(value.to_string())
    }
}

impl From<serde_json::Error> for BridgeError {
    fn from(value: serde_json::Error) -> Self {
        Self::new(value.to_string())
    }
}

/// Exact 1:1 mirror of `BRIDGE_METHODS` in `WebUI/src/bridge.ts` (203 methods).
pub const SUPPORTED_BRIDGE_METHODS: [&str; 203] = [
    "home.snapshot",
    "settings.get",
    "settings.set",
    "settings.full",
    "settings.update",
    "item.copy",
    "item.delete",
    "clipboard.write",
    "clipboard.read",
    "app.exportDiagnostics",
    "app.openCommunity",
    "app.ready",
    "app.updateState",
    "app.checkForUpdates",
    "app.relaunchForUpdate",
    "meetings.today",
    "meetings.record",
    "meetings.joinAndRecord",
    "meetings.continue",
    "meetings.stop",
    "meetings.dismiss",
    "meetings.setEventHidden",
    "meetings.join",
    "meetings.startRoom",
    "meetings.pause",
    "meetings.keepRecording",
    "meetings.bookmark",
    "meetings.selectMic",
    "meetings.audioSettings",
    "calendar.state",
    "calendar.connect",
    "calendar.openAccounts",
    "meetings.detail",
    "meetings.openInCalendar",
    "meetings.revealFile",
    "meetings.openAudio",
    "meetings.recipes",
    "meetings.saveRecipe",
    "meetings.deleteRecipe",
    "meetings.ask",
    "meetings.notes",
    "meetings.fileSaved",
    "meetings.update",
    "meetings.toggleActionItem",
    "meetings.renameSpeaker",
    "meetings.regenerateNotes",
    "meetings.importAudio",
    "meetings.captureScreenNow",
    "meetings.screenImage",
    "meetings.requestScreenPermission",
    "meetings.setScreenCapturePaused",
    "templates.list",
    "templates.save",
    "templates.delete",
    "webhooks.deliveries",
    "webhooks.retry",
    "mcp.status",
    "mcp.setEnabled",
    "mcp.refresh",
    "mcp.check",
    "mcp.register",
    "mcp.openClient",
    "mcp.remoteStatus",
    "mcp.remoteConfigure",
    "mcp.remoteRotateToken",
    "mcp.remoteRotatePairingCode",
    "mcp.remoteRevokeClient",
    "memo.record",
    "memo.stop",
    "commands.run",
    "commands.pickFolder",
    "commands.targets",
    "commands.webhooks.list",
    "commands.webhooks.save",
    "commands.webhooks.delete",
    "commands.webhooks.test",
    "commands.pairing.start",
    "commands.pairing.pending",
    "commands.pairing.cancel",
    "appleNotes.status",
    "appleNotes.configure",
    "appleNotes.syncAll",
    "appleNotes.syncMeeting",
    "appleNotes.openNote",
    "appleNotes.openFolder",
    "appleNotes.openPrivacy",
    "localSync.status",
    "localSync.setEnabled",
    "localSync.startPairing",
    "localSync.cancelPairing",
    "localSync.unpairDevice",
    "dictionary.list",
    "dictionary.add",
    "dictionary.delete",
    "vault.info",
    "vault.reveal",
    "vault.revealArchive",
    "import.sources",
    "import.run",
    "companion.mode",
    "org.createFolder",
    "org.renameFolder",
    "org.deleteFolder",
    "org.addToFolder",
    "org.removeFromFolder",
    "org.setTags",
    "org.autoTag",
    "org.renameTag",
    "org.deleteTag",
    "org.setPersonCompany",
    "org.addCompanyDomain",
    "org.removeCompanyDomain",
    "org.undoCompanyLink",
    "org.mergeCompanies",
    "org.mergePeople",
    "org.undoMergePeople",
    "org.unmergePersonAlias",
    "org.dismissPersonMerge",
    "org.setSelf",
    "org.hideEntity",
    "org.addRule",
    "org.removeRule",
    "org.setEntityRule",
    "org.undoEntityRule",
    "org.dismissFilingSuggestion",
    "org.dismissRuleOffer",
    "org.dismissPersonLink",
    "org.setSidebarOrder",
    "org.setHidden",
    "ui.setSidebarPrefs",
    "auth.providers",
    "auth.state",
    "auth.oauth",
    "auth.password",
    "auth.sendCode",
    "auth.verifyCode",
    "auth.verifyEmail",
    "auth.resendVerification",
    "auth.cancel",
    "auth.openAccount",
    "auth.close",
    "window.drag",
    "window.zoom",
    "icons.domains",
    "icons.people",
    "icons.native",
    "backup.exportLocal",
    "backup.importLocal",
    "support.submit",
    "models.list",
    "models.selectDictation",
    "models.downloadDictation",
    "models.deleteDictation",
    "models.selectMeeting",
    "models.downloadMeeting",
    "models.downloadSpeaker",
    "models.ensureSpeakers",
    "ai.status",
    "ai.update",
    "ai.clearKey",
    "ai.test",
    "mic.refresh",
    "mic.reorder",
    "mic.forget",
    "mic.testStart",
    "mic.testStop",
    "diagnostics.pasteTest",
    "account.signIn",
    "account.signOut",
    "onboarding.reopen",
    "voice.status",
    "voice.mergeSuggestions",
    "voice.enrollStart",
    "voice.enrollSave",
    "voice.enrollCancel",
    "voice.deleteProfile",
    "voice.resetVoiceprints",
    "smartLinks.list",
    "smartLinks.add",
    "smartLinks.update",
    "smartLinks.delete",
    "personalization.status",
    "personalization.setCloudExamples",
    "personalization.toggleEntity",
    "personalization.togglePreference",
    "personalization.reset",
    "insights.snapshot",
    "privacy.excludedApps",
    "privacy.addExcludedApp",
    "privacy.removeExcludedApp",
    "workspace.clear",
    "memory.status",
    "memory.rebuild",
    "memory.clearAndPause",
    "memory.resume",
    "onboarding.state",
    "onboarding.setStep",
    "onboarding.requestPermission",
    "onboarding.selectTrigger",
    "onboarding.selectMic",
    "onboarding.downloadModel",
    "onboarding.skipPractice",
    "onboarding.finish",
];

/// Exact 1:1 mirror of `PUSH_EVENTS` in `WebUI/src/bridge.ts` (20 events).
pub const SUPPORTED_PUSH_EVENTS: [&str; 20] = [
    "feed.changed",
    "import.progress",
    "recording.changed",
    "mic.level",
    "meeting.changed",
    "companion.mode",
    "meeting.level",
    "mcp.changed",
    "mcp.remoteChanged",
    "models.changed",
    "nav.open",
    "update.changed",
    "mic.testLevel",
    "voice.enrollState",
    "onboarding.changed",
    "appleNotes.changed",
    "localSync.changed",
    "commands.pairing",
    "icons.peopleChanged",
    "voice.suggestionsChanged",
];

/// Origin allowlist for WebView2 IPC messages matching `WebUIBridge.swift`.
pub fn is_allowed_origin(raw_url: &str, dev_url: Option<&str>) -> bool {
    let Ok(parsed) = Url::parse(raw_url.trim()) else {
        return false;
    };
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return false;
    }
    let scheme = parsed.scheme().to_ascii_lowercase();
    let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();

    if scheme == "https" && host == "resonant.localhost" && parsed.port().is_none() {
        return true;
    }

    if let Some(dev) = dev_url.and_then(|s| Url::parse(s.trim()).ok()) {
        let dev_scheme = dev.scheme().to_ascii_lowercase();
        let dev_host = dev.host_str().unwrap_or("").to_ascii_lowercase();
        let dev_clean_host = dev_host.trim_start_matches('[').trim_end_matches(']');
        let is_dev_loopback = (dev_scheme == "http" || dev_scheme == "https")
            && dev.username().is_empty()
            && dev.password().is_none()
            && (dev_clean_host == "localhost"
                || dev_clean_host
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|ip| ip.is_loopback()));
        if is_dev_loopback
            && dev_scheme == scheme
            && dev_host == host
            && dev.port_or_known_default() == parsed.port_or_known_default()
        {
            return true;
        }
    }

    false
}

/// Surface allowlist matching `WebSurfaceLifecycleStateMachine.Surface.allows` (`WebUIBridge.swift:852-882`).
pub fn surface_allows_method(surface: Surface, method: &str) -> bool {
    if !SUPPORTED_BRIDGE_METHODS.contains(&method) {
        return false;
    }
    if matches!(
        method,
        "app.ready" | "window.drag" | "window.zoom" | "icons.native"
    ) {
        return true;
    }
    match surface {
        Surface::Main => {
            !method.starts_with("auth.")
                && method != "companion.mode"
                && (!method.starts_with("onboarding.") || method == "onboarding.reopen")
        }
        Surface::Companion => method.starts_with("meetings.") || method == "companion.mode",
        Surface::Auth => method.starts_with("auth."),
        Surface::Onboarding => {
            (method.starts_with("onboarding.") && method != "onboarding.reopen")
                || matches!(
                    method,
                    "models.list" | "models.downloadDictation" | "mic.refresh"
                )
        }
    }
}

pub fn requires_current_generation(method: &str) -> bool {
    matches!(
        method,
        "auth.oauth"
            | "auth.password"
            | "auth.verifyEmail"
            | "auth.resendVerification"
            | "auth.sendCode"
            | "auth.verifyCode"
            | "auth.close"
            | "auth.cancel"
            | "companion.mode"
            | "window.zoom"
            | "window.drag"
    )
}

pub fn extract_params(raw_body: &Value) -> Result<Map<String, Value>, BridgeError> {
    let Some(obj) = raw_body.as_object() else {
        return Err(BridgeError::new("Malformed parameters"));
    };
    match obj.get("params") {
        None | Some(Value::Null) => Ok(Map::new()),
        Some(Value::Object(map)) => Ok(map.clone()),
        Some(_) => Err(BridgeError::new("Malformed parameters")),
    }
}

pub fn req_str(params: &Map<String, Value>, key: &str) -> Result<String, BridgeError> {
    params
        .get(key)
        .and_then(Value::as_str)
        .map(String::from)
        .ok_or_else(|| BridgeError::new("Malformed parameters"))
}

pub fn opt_str(params: &Map<String, Value>, key: &str) -> Option<String> {
    params
        .get(key)
        .and_then(Value::as_str)
        .map(String::from)
}

pub fn opt_bool(params: &Map<String, Value>, key: &str) -> Option<bool> {
    params.get(key).and_then(Value::as_bool)
}

/// Central WebUI RPC dispatcher serving Main, Companion, Auth, and Onboarding surfaces.
pub async fn dispatch_bridge_rpc(
    state: Arc<AppState>,
    surface: Surface,
    method: &str,
    params: &Map<String, Value>,
    request_generation: Option<u64>,
) -> Result<Value, BridgeError> {
    dispatch_bridge_rpc_with_mic_epoch(state, surface, method, params, request_generation, None)
        .await
}

pub(crate) async fn dispatch_bridge_rpc_with_mic_epoch(
    state: Arc<AppState>,
    surface: Surface,
    method: &str,
    params: &Map<String, Value>,
    request_generation: Option<u64>,
    mic_test_epoch: Option<u64>,
) -> Result<Value, BridgeError> {
    if !surface_allows_method(surface, method) {
        return Err(BridgeError::new(format!(
            "Method '{method}' is not available on this surface."
        )));
    }
    if requires_current_generation(method) && request_generation != Some(state.current_generation()) {
        return Err(BridgeError::new("Stale window generation."));
    }

    let analytics = Arc::clone(&state.analytics);
    let surface_label = match surface {
        Surface::Main => "main",
        Surface::Companion => "companion",
        Surface::Auth => "auth",
        Surface::Onboarding => "onboarding",
    };

    let result = match method {
        // --- Home / App / Org / Vault / Import / Icons / Memos / Window ---
        "home.snapshot"
        | "item.copy"
        | "item.delete"
        | "clipboard.write"
        | "clipboard.read"
        | "app.exportDiagnostics"
        | "app.openCommunity"
        | "app.ready"
        | "app.updateState"
        | "app.checkForUpdates"
        | "app.relaunchForUpdate"
        | "vault.info"
        | "vault.reveal"
        | "vault.revealArchive"
        | "import.sources"
        | "import.run"
        | "org.createFolder"
        | "org.renameFolder"
        | "org.deleteFolder"
        | "org.addToFolder"
        | "org.removeFromFolder"
        | "org.setTags"
        | "org.autoTag"
        | "org.renameTag"
        | "org.deleteTag"
        | "org.setPersonCompany"
        | "org.addCompanyDomain"
        | "org.removeCompanyDomain"
        | "org.undoCompanyLink"
        | "org.mergeCompanies"
        | "org.mergePeople"
        | "org.undoMergePeople"
        | "org.unmergePersonAlias"
        | "org.dismissPersonMerge"
        | "org.setSelf"
        | "org.hideEntity"
        | "org.addRule"
        | "org.removeRule"
        | "org.setEntityRule"
        | "org.undoEntityRule"
        | "org.dismissFilingSuggestion"
        | "org.dismissRuleOffer"
        | "org.dismissPersonLink"
        | "org.setSidebarOrder"
        | "org.setHidden"
        | "ui.setSidebarPrefs"
        | "icons.domains"
        | "icons.people"
        | "icons.native"
        | "window.drag"
        | "window.zoom"
        | "workspace.clear"
        | "memo.record"
        | "memo.stop" => bridge_home::handle(state, surface, method, params).await,

        // --- Settings / Mic / MCP / Backup / Support / Diagnostics / Account / Auth / Onboarding / Privacy / Insights / AppleNotes ---
        "settings.get"
        | "settings.set"
        | "settings.full"
        | "settings.update"
        | "mcp.status"
        | "mcp.setEnabled"
        | "mcp.refresh"
        | "mcp.check"
        | "mcp.register"
        | "mcp.openClient"
        | "mcp.remoteStatus"
        | "mcp.remoteConfigure"
        | "mcp.remoteRotateToken"
        | "mcp.remoteRotatePairingCode"
        | "mcp.remoteRevokeClient"
        | "appleNotes.status"
        | "appleNotes.configure"
        | "appleNotes.syncAll"
        | "appleNotes.syncMeeting"
        | "appleNotes.openNote"
        | "appleNotes.openFolder"
        | "appleNotes.openPrivacy"
        | "localSync.status"
        | "localSync.setEnabled"
        | "localSync.startPairing"
        | "localSync.cancelPairing"
        | "localSync.unpairDevice"
        | "auth.providers"
        | "auth.state"
        | "auth.oauth"
        | "auth.password"
        | "auth.sendCode"
        | "auth.verifyCode"
        | "auth.verifyEmail"
        | "auth.resendVerification"
        | "auth.cancel"
        | "auth.openAccount"
        | "auth.close"
        | "backup.exportLocal"
        | "backup.importLocal"
        | "support.submit"
        | "mic.refresh"
        | "mic.reorder"
        | "mic.forget"
        | "mic.testStart"
        | "mic.testStop"
        | "diagnostics.pasteTest"
        | "account.signIn"
        | "account.signOut"
        | "onboarding.reopen"
        | "insights.snapshot"
        | "privacy.excludedApps"
        | "privacy.addExcludedApp"
        | "privacy.removeExcludedApp"
        | "memory.status"
        | "memory.rebuild"
        | "memory.clearAndPause"
        | "memory.resume"
        | "onboarding.state"
        | "onboarding.setStep"
        | "onboarding.requestPermission"
        | "onboarding.selectTrigger"
        | "onboarding.selectMic"
        | "onboarding.downloadModel"
        | "onboarding.skipPractice"
        | "onboarding.finish" => {
            bridge_settings::handle(state, surface, method, params, mic_test_epoch).await
        }

        // --- Meetings / Companion / Calendar / Templates / Webhooks ---
        "meetings.today"
        | "meetings.record"
        | "meetings.joinAndRecord"
        | "meetings.continue"
        | "meetings.stop"
        | "meetings.dismiss"
        | "meetings.setEventHidden"
        | "meetings.join"
        | "meetings.startRoom"
        | "meetings.pause"
        | "meetings.keepRecording"
        | "meetings.bookmark"
        | "meetings.selectMic"
        | "meetings.audioSettings"
        | "calendar.state"
        | "calendar.connect"
        | "calendar.openAccounts"
        | "meetings.detail"
        | "meetings.openInCalendar"
        | "meetings.revealFile"
        | "meetings.openAudio"
        | "meetings.recipes"
        | "meetings.saveRecipe"
        | "meetings.deleteRecipe"
        | "meetings.ask"
        | "meetings.notes"
        | "meetings.fileSaved"
        | "meetings.update"
        | "meetings.toggleActionItem"
        | "meetings.renameSpeaker"
        | "meetings.regenerateNotes"
        | "meetings.importAudio"
        | "meetings.captureScreenNow"
        | "meetings.screenImage"
        | "meetings.requestScreenPermission"
        | "meetings.setScreenCapturePaused"
        | "templates.list"
        | "templates.save"
        | "templates.delete"
        | "webhooks.deliveries"
        | "webhooks.retry"
        | "companion.mode" => bridge_meetings::handle(state, surface, method, params).await,

        // --- Models & Voice Enrollment ---
        "models.list"
        | "models.selectDictation"
        | "models.downloadDictation"
        | "models.deleteDictation"
        | "models.selectMeeting"
        | "models.downloadMeeting"
        | "models.downloadSpeaker"
        | "models.ensureSpeakers"
        | "voice.status"
        | "voice.mergeSuggestions"
        | "voice.enrollStart"
        | "voice.enrollSave"
        | "voice.enrollCancel"
        | "voice.deleteProfile"
        | "voice.resetVoiceprints" => bridge_models::handle(state, method, params).await,

        // --- AI / Dictionary / Smart Links / Personalization / Commands ---
        "dictionary.list"
        | "dictionary.add"
        | "dictionary.delete"
        | "smartLinks.list"
        | "smartLinks.add"
        | "smartLinks.update"
        | "smartLinks.delete"
        | "ai.status"
        | "ai.update"
        | "ai.clearKey"
        | "ai.test"
        | "personalization.status"
        | "personalization.setCloudExamples"
        | "personalization.toggleEntity"
        | "personalization.togglePreference"
        | "personalization.reset"
        | "commands.run"
        | "commands.pickFolder"
        | "commands.targets"
        | "commands.webhooks.list"
        | "commands.webhooks.save"
        | "commands.webhooks.delete"
        | "commands.webhooks.test"
        | "commands.pairing.start"
        | "commands.pairing.pending"
        | "commands.pairing.cancel" => bridge_ai_writing::handle(state, method, params).await,

        _ => Err(BridgeError::new(format!("Unknown bridge method '{method}'"))),
    };

    if result.is_ok() {
        analytics.record_ui_feature_usage(surface_label, method);
    }
    result
}

pub fn emit_surface_event(state: &AppState, event: HostEvent) {
    state.emit_host(event);
}
