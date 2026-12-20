//! Windows WASAPI audio device enumeration, microphone routing policy, and
//! live microphone input level testing (`mic.testStart` / `mic.testStop`).

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tracing::{debug, warn};
use wasapi::{DeviceEnumerator, Direction};
use winreg::RegKey;
use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ};

use crate::audio::capture::{
    AudioCaptureSession, CaptureConfig, normalized_audio_power, perceptual_mic_level,
};
use crate::audio::ComGuard;

/// Represents an active Windows WASAPI audio endpoint.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AudioInputDevice {
    /// Stable WASAPI endpoint ID (e.g. `{0.0.1.00000000}.{...}`).
    pub id: String,
    /// Human-readable friendly name from `PKEY_Device_FriendlyName`.
    pub name: String,
    /// Whether Windows currently designates this endpoint as the default console device.
    pub is_default: bool,
    /// Whether the endpoint is currently active/available for capture.
    pub is_available: bool,
}

impl AudioInputDevice {
    /// Converts to the compact WebUI `{ uid, name }` DTO.
    pub fn to_mic_dto(&self) -> MicDto {
        MicDto {
            uid: self.id.clone(),
            name: self.name.clone(),
        }
    }
}

/// Compact microphone entry matching WebUI `availableMics: { uid: string; name: string }[]`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MicDto {
    pub uid: String,
    pub name: String,
}

/// User microphone selection preference (matches `MicrophoneSelection` in Swift).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum MicrophoneSelection {
    /// Pick highest-priority available microphone from the saved priority list,
    /// falling back to the system default.
    Automatic,
    /// Follow the current Windows default recording device.
    SystemDefault,
    /// Pin a specific WASAPI endpoint ID (falls back gracefully if unplugged).
    Device(String),
}

impl MicrophoneSelection {
    pub fn from_setting_str(raw: &str) -> Self {
        match raw.trim() {
            "" | "automatic" => Self::Automatic,
            "systemDefault" => Self::SystemDefault,
            uid => Self::Device(uid.to_string()),
        }
    }

    pub fn to_setting_str(&self) -> String {
        match self {
            Self::Automatic => "automatic".to_string(),
            Self::SystemDefault => "systemDefault".to_string(),
            Self::Device(uid) => uid.clone(),
        }
    }
}

/// Resolved microphone candidate order and user-facing routing explanation.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MicrophoneRoutingResult {
    /// Ordered capture candidates from highest preference to lowest fallback.
    pub candidates: Vec<AudioInputDevice>,
    /// The top resolved microphone, if any active capture endpoint exists.
    pub resolved_device: Option<AudioInputDevice>,
    /// Friendly name of `resolved_device` for `FullSettings.resolvedInputDeviceName`.
    pub resolved_device_name: Option<String>,
    /// Optional human-readable explanation for `FullSettings.inputRoutingMessage`.
    pub input_routing_message: Option<String>,
    /// True when the user's selected device was disconnected and routing fell back to another mic.
    pub is_fallback: bool,
    /// Name of the disconnected preferred device when `is_fallback` is true.
    pub unavailable_name: Option<String>,
}

/// Windows microphone privacy permission status evaluated from Group Policy and
/// CapabilityAccessManager ConsentStore registry keys.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MicrophoneAccessStatus {
    Allowed,
    Denied,
    Unknown,
}

/// Raw Windows registry snapshot for microphone privacy policy and consent keys.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WindowsMicrophonePrivacySnapshot {
    pub policy_hklm: Option<u32>,
    pub hklm_microphone: Option<String>,
    pub hkcu_microphone: Option<String>,
    pub hklm_non_packaged: Option<String>,
    pub hkcu_non_packaged: Option<String>,
}

fn is_consent_value(raw: Option<&str>, expected: &str) -> bool {
    raw.is_some_and(|v| v.trim().eq_ignore_ascii_case(expected))
}

/// Evaluates whether Windows microphone privacy allows, denies, or leaves access undetermined.
pub fn evaluate_microphone_privacy(
    snap: &WindowsMicrophonePrivacySnapshot,
) -> MicrophoneAccessStatus {
    let any_hklm_deny = is_consent_value(snap.hklm_microphone.as_deref(), "deny")
        || is_consent_value(snap.hklm_non_packaged.as_deref(), "deny");
    let any_hkcu_deny = is_consent_value(snap.hkcu_microphone.as_deref(), "deny")
        || is_consent_value(snap.hkcu_non_packaged.as_deref(), "deny");

    if snap.policy_hklm == Some(2) || any_hklm_deny {
        return MicrophoneAccessStatus::Denied;
    }
    if any_hkcu_deny {
        // Group Policy Force Allow vs per-user desktop deny can conflict; treat as Unknown so we
        // suppress the early start cue without blocking real capture from deciding access.
        return if snap.policy_hklm == Some(1) {
            MicrophoneAccessStatus::Unknown
        } else {
            MicrophoneAccessStatus::Denied
        };
    }
    if snap.policy_hklm == Some(1)
        || is_consent_value(snap.hklm_microphone.as_deref(), "allow")
        || is_consent_value(snap.hkcu_microphone.as_deref(), "allow")
        || is_consent_value(snap.hklm_non_packaged.as_deref(), "allow")
        || is_consent_value(snap.hkcu_non_packaged.as_deref(), "allow")
    {
        return MicrophoneAccessStatus::Allowed;
    }
    MicrophoneAccessStatus::Unknown
}

fn read_reg_u32(root: winreg::HKEY, subkey: &str, value: &str) -> Option<u32> {
    RegKey::predef(root)
        .open_subkey_with_flags(subkey, KEY_READ)
        .ok()
        .and_then(|k| k.get_value::<u32, _>(value).ok())
}

fn read_reg_string(root: winreg::HKEY, subkey: &str, value: &str) -> Option<String> {
    RegKey::predef(root)
        .open_subkey_with_flags(subkey, KEY_READ)
        .ok()
        .and_then(|k| k.get_value::<String, _>(value).ok())
}

/// Checks Windows privacy settings for desktop (non-packaged) microphone access.
pub fn check_windows_microphone_access() -> MicrophoneAccessStatus {
    const POLICY_KEY: &str = r"SOFTWARE\Policies\Microsoft\Windows\AppPrivacy";
    const CONSENT_KEY: &str =
        r"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone";
    const NON_PACKAGED_KEY: &str =
        r"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged";

    let snap = WindowsMicrophonePrivacySnapshot {
        policy_hklm: read_reg_u32(HKEY_LOCAL_MACHINE, POLICY_KEY, "LetAppsAccessMicrophone"),
        hklm_microphone: read_reg_string(HKEY_LOCAL_MACHINE, CONSENT_KEY, "Value"),
        hkcu_microphone: read_reg_string(HKEY_CURRENT_USER, CONSENT_KEY, "Value"),
        hklm_non_packaged: read_reg_string(HKEY_LOCAL_MACHINE, NON_PACKAGED_KEY, "Value"),
        hkcu_non_packaged: read_reg_string(HKEY_CURRENT_USER, NON_PACKAGED_KEY, "Value"),
    };
    evaluate_microphone_privacy(&snap)
}

/// Enumerates all active Windows WASAPI capture (microphone) endpoints.
///
/// Never panics when no microphones are connected or when the audio service is
/// unavailable — returns an empty `Vec` instead.
pub fn enumerate_capture_devices() -> Vec<AudioInputDevice> {
    enumerate_devices_for_direction(Direction::Capture)
}

/// Enumerates all active Windows WASAPI render (playback/speaker) endpoints.
pub fn enumerate_render_devices() -> Vec<AudioInputDevice> {
    enumerate_devices_for_direction(Direction::Render)
}

/// Returns the current Windows default console capture device, if available.
pub fn default_capture_device() -> Option<AudioInputDevice> {
    enumerate_capture_devices()
        .into_iter()
        .find(|d| d.is_default)
        .or_else(|| enumerate_capture_devices().into_iter().next())
}

/// Returns the current Windows default console render device, if available.
pub fn default_render_device() -> Option<AudioInputDevice> {
    enumerate_render_devices()
        .into_iter()
        .find(|d| d.is_default)
        .or_else(|| enumerate_render_devices().into_iter().next())
}

fn enumerate_devices_for_direction(direction: Direction) -> Vec<AudioInputDevice> {
    let _com = ComGuard::init_mta();

    let enumerator = match DeviceEnumerator::new() {
        Ok(e) => e,
        Err(err) => {
            warn!(?direction, error = %err, "Failed to create WASAPI DeviceEnumerator");
            return Vec::new();
        }
    };

    let default_id = enumerator
        .get_default_device(direction)
        .ok()
        .and_then(|dev| dev.get_id().ok());

    let collection = match enumerator.get_device_collection(direction) {
        Ok(c) => c,
        Err(err) => {
            warn!(?direction, error = %err, "Failed to enumerate WASAPI endpoints");
            return Vec::new();
        }
    };

    let mut seen = HashSet::new();
    let mut devices = Vec::new();

    for entry in &collection {
        let dev = match entry {
            Ok(d) => d,
            Err(err) => {
                debug!(?direction, error = %err, "Skipping unreadable WASAPI device entry");
                continue;
            }
        };

        let id = match dev.get_id() {
            Ok(id) if !id.is_empty() => id,
            _ => continue,
        };
        if !seen.insert(id.clone()) {
            continue;
        }

        let name = dev
            .get_friendlyname()
            .or_else(|_| dev.get_description())
            .unwrap_or_else(|_| match direction {
                Direction::Capture => "Microphone".to_string(),
                Direction::Render => "Speakers".to_string(),
            });

        let is_default = default_id.as_deref() == Some(id.as_str());
        devices.push(AudioInputDevice {
            id,
            name,
            is_default,
            is_available: true,
        });
    }

    devices.sort_by(|a, b| {
        b.is_default
            .cmp(&a.is_default)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.id.cmp(&b.id))
    });

    devices
}

/// Resolves ordered microphone candidates and a human-readable `inputRoutingMessage`
/// from the active devices, current selection mode, and priority fallback list.
///
/// Mirrors `MicrophoneRoutingPolicy.candidates` from the macOS codebase:
/// - `Device(uid)`: tries that device first if currently available, then priority list,
///   then default/remaining devices.
/// - `SystemDefault`: tries the current system default first, then priority list, then others.
/// - `Automatic`: tries `priority_uids` in saved order, then system default, then others.
pub fn resolve_microphone_routing(
    devices: &[AudioInputDevice],
    selection: &MicrophoneSelection,
    priority_uids: &[String],
    known_device_names: &HashMap<String, String>,
) -> MicrophoneRoutingResult {
    let available: Vec<AudioInputDevice> = devices
        .iter()
        .filter(|d| d.is_available)
        .cloned()
        .collect();

    if available.is_empty() {
        return MicrophoneRoutingResult {
            candidates: Vec::new(),
            resolved_device: None,
            resolved_device_name: None,
            input_routing_message: Some("No microphone input found".to_string()),
            is_fallback: false,
            unavailable_name: None,
        };
    }

    let mut ordered: Vec<AudioInputDevice> = Vec::with_capacity(available.len());
    let mut seen: HashSet<String> = HashSet::new();
    let mut push_unique = |dev: AudioInputDevice| {
        if seen.insert(dev.id.clone()) {
            ordered.push(dev);
        }
    };

    let mut selected_missing_name: Option<String> = None;

    match selection {
        MicrophoneSelection::Device(uid) => {
            if let Some(dev) = available.iter().find(|d| d.id == *uid).cloned() {
                push_unique(dev);
            } else {
                selected_missing_name = known_device_names
                    .get(uid)
                    .cloned()
                    .filter(|n| !n.trim().is_empty())
                    .or_else(|| Some("Selected microphone".to_string()));
            }
        }
        MicrophoneSelection::SystemDefault => {
            if let Some(dev) = available.iter().find(|d| d.is_default).cloned() {
                push_unique(dev);
            }
        }
        MicrophoneSelection::Automatic => {}
    }

    for uid in priority_uids {
        if let Some(dev) = available.iter().find(|d| d.id == *uid).cloned() {
            push_unique(dev);
        }
    }

    // Remaining devices: system default first, then sorted by name/id.
    let mut remainder = available.clone();
    remainder.sort_by(|a, b| {
        b.is_default
            .cmp(&a.is_default)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.id.cmp(&b.id))
    });
    for dev in remainder {
        push_unique(dev);
    }

    let resolved = ordered.first().cloned();
    let resolved_name = resolved.as_ref().map(|d| d.name.clone());
    let is_fallback = resolved.is_some() && selected_missing_name.is_some();
    let unavailable_name = if is_fallback {
        selected_missing_name.clone()
    } else {
        None
    };

    let message = match (&selection, &resolved, selected_missing_name) {
        (_, None, _) => Some("No microphone input found".to_string()),
        (MicrophoneSelection::Device(_), Some(active), Some(missing)) => Some(format!(
            "{missing} is disconnected — using {} instead.",
            active.name
        )),
        (MicrophoneSelection::Device(_), Some(active), None) => {
            Some(format!("Using {}.", active.name))
        }
        (MicrophoneSelection::SystemDefault, Some(active), _) => {
            Some(format!("Following Windows default ({}).", active.name))
        }
        (MicrophoneSelection::Automatic, Some(active), _) => {
            if active.is_default {
                Some(format!("Automatically using {} (System Default).", active.name))
            } else {
                Some(format!("Automatically using {} from your priority order.", active.name))
            }
        }
    };

    MicrophoneRoutingResult {
        candidates: ordered,
        resolved_device: resolved,
        resolved_device_name: resolved_name,
        input_routing_message: message,
        is_fallback,
        unavailable_name,
    }
}

/// Appends newly discovered microphones to the persisted priority list without
/// displacing previously ranked devices.
pub fn remember_priority_uids(
    devices: &[AudioInputDevice],
    existing_priority_uids: &[String],
) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut result = Vec::new();
    for uid in existing_priority_uids {
        if seen.insert(uid.clone()) {
            result.push(uid.clone());
        }
    }
    let mut initial = devices.to_vec();
    initial.sort_by(|a, b| {
        b.is_default
            .cmp(&a.is_default)
            .then_with(|| a.id.cmp(&b.id))
    });
    for dev in initial {
        if seen.insert(dev.id.clone()) {
            result.push(dev.id);
        }
    }
    result
}

/// Status string for live microphone testing (`mic.testStart` / `mic.testLevel`).
/// Matches `MicrophoneInputLevelMonitor.Status` in Swift and `WebUI/src/bridge.ts`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MicTestStatus {
    Idle,
    PermissionRequired,
    PickingUpAudio,
    NoSignal,
    Unavailable,
}

impl MicTestStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::PermissionRequired => "permissionRequired",
            Self::PickingUpAudio => "pickingUpAudio",
            Self::NoSignal => "noSignal",
            Self::Unavailable => "unavailable",
        }
    }
}

/// Push payload for `mic.testLevel`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MicTestLevel {
    pub level: f64,
    pub status: String,
}

impl Default for MicTestLevel {
    fn default() -> Self {
        Self {
            level: 0.0,
            status: MicTestStatus::Idle.as_str().to_string(),
        }
    }
}

/// Threshold constants mirroring `MicrophoneInputLevelMonitor.swift`.
pub const MIC_TEST_AUDIBLE_THRESHOLD: f32 = 0.035;
pub const MIC_TEST_SILENCE_TIMEOUT_SECS: f64 = 2.0;
pub const MIC_TEST_AUDIBLE_GRACE_SECS: f64 = 3.0;

/// Pure status resolver matching `MicrophoneInputLevelMonitor.resolvedStatus`.
pub fn resolve_mic_test_status(
    normalized_level: f32,
    elapsed_secs: f64,
    last_audible_secs: Option<f64>,
    last_non_zero_secs: Option<f64>,
) -> MicTestStatus {
    if normalized_level >= MIC_TEST_AUDIBLE_THRESHOLD {
        return MicTestStatus::PickingUpAudio;
    }
    if let Some(last_audible) = last_audible_secs {
        if elapsed_secs - last_audible < MIC_TEST_AUDIBLE_GRACE_SECS {
            return MicTestStatus::PickingUpAudio;
        }
    }
    let silence_origin = last_non_zero_secs.unwrap_or(0.0);
    if elapsed_secs - silence_origin >= MIC_TEST_SILENCE_TIMEOUT_SECS {
        return MicTestStatus::NoSignal;
    }
    MicTestStatus::Idle
}

/// Live microphone input tester for Settings -> Microphone (`mic.testStart` / `mic.testStop`).
pub struct MicLevelMonitor {
    running: Arc<AtomicBool>,
    latest: Arc<Mutex<MicTestLevel>>,
    worker: Option<JoinHandle<()>>,
}

impl Default for MicLevelMonitor {
    fn default() -> Self {
        Self::new()
    }
}

impl MicLevelMonitor {
    pub fn new() -> Self {
        Self {
            running: Arc::new(AtomicBool::new(false)),
            latest: Arc::new(Mutex::new(MicTestLevel::default())),
            worker: None,
        }
    }

    pub fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    pub fn current(&self) -> MicTestLevel {
        self.latest
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Starts live mic monitoring on the given WASAPI device UID (or default capture device).
    /// Invokes `on_level` at ~10Hz with perceptual level and status updates.
    pub fn start(
        &mut self,
        device_uid: Option<String>,
        on_level: Option<Arc<dyn Fn(MicTestLevel) + Send + Sync>>,
    ) {
        self.stop();

        let running = Arc::new(AtomicBool::new(true));
        self.running = Arc::clone(&running);

        let latest = Arc::clone(&self.latest);
        if let Ok(mut guard) = latest.lock() {
            *guard = MicTestLevel::default();
        }

        let handle = thread::Builder::new()
            .name("resonant-mic-test".to_string())
            .spawn(move || {
                let config = CaptureConfig {
                    device_uid,
                    save_wav_path: None,
                    level_push_hz: 15,
                    max_duration_secs: None,
                };

                let session = match AudioCaptureSession::start(config, None, None) {
                    Ok(s) => s,
                    Err(err) => {
                        warn!(error = %err, "MicLevelMonitor failed to start WASAPI capture");
                        let unavailable = MicTestLevel {
                            level: 0.0,
                            status: MicTestStatus::Unavailable.as_str().to_string(),
                        };
                        if let Ok(mut g) = latest.lock() {
                            *g = unavailable.clone();
                        }
                        if let Some(cb) = &on_level {
                            cb(unavailable);
                        }
                        running.store(false, Ordering::SeqCst);
                        return;
                    }
                };

                let started_at = Instant::now();
                let mut last_audible_secs: Option<f64> = None;
                let mut last_non_zero_secs: Option<f64> = None;

                while running.load(Ordering::SeqCst) && session.is_running() {
                    let snap = session.current_level();
                    let normalized = normalized_audio_power(snap.db);
                    let elapsed = started_at.elapsed().as_secs_f64();

                    if snap.rms > 1e-6 {
                        last_non_zero_secs = Some(elapsed);
                    }
                    if normalized >= MIC_TEST_AUDIBLE_THRESHOLD {
                        last_audible_secs = Some(elapsed);
                    }

                    let status = resolve_mic_test_status(
                        normalized,
                        elapsed,
                        last_audible_secs,
                        last_non_zero_secs,
                    );
                    let payload = MicTestLevel {
                        level: perceptual_mic_level(normalized),
                        status: status.as_str().to_string(),
                    };

                    if let Ok(mut g) = latest.lock() {
                        *g = payload.clone();
                    }
                    if let Some(cb) = &on_level {
                        cb(payload);
                    }

                    thread::sleep(Duration::from_millis(100));
                }

                session.cancel();
                let idle = MicTestLevel::default();
                if let Ok(mut g) = latest.lock() {
                    *g = idle.clone();
                }
                if let Some(cb) = &on_level {
                    cb(idle);
                }
                running.store(false, Ordering::SeqCst);
            });

        match handle {
            Ok(h) => self.worker = Some(h),
            Err(err) => {
                warn!(error = %err, "Failed to spawn mic test thread");
                self.running.store(false, Ordering::SeqCst);
            }
        }
    }

    /// Stops live mic monitoring and joins the worker thread cleanly.
    pub fn stop(&mut self) {
        self.running.store(false, Ordering::SeqCst);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
        if let Ok(mut g) = self.latest.lock() {
            *g = MicTestLevel::default();
        }
    }
}

impl Drop for MicLevelMonitor {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_devices() -> Vec<AudioInputDevice> {
        vec![
            AudioInputDevice {
                id: "mic-default".into(),
                name: "Built-in Microphone".into(),
                is_default: true,
                is_available: true,
            },
            AudioInputDevice {
                id: "mic-usb".into(),
                name: "Shure MV7".into(),
                is_default: false,
                is_available: true,
            },
            AudioInputDevice {
                id: "mic-bt".into(),
                name: "AirPods Pro".into(),
                is_default: false,
                is_available: true,
            },
        ]
    }

    #[test]
    fn real_wasapi_device_enumeration_does_not_panic() {
        let capture = enumerate_capture_devices();
        let render = enumerate_render_devices();
        // Every enumerated device must have non-empty id and name.
        for dev in capture.iter().chain(render.iter()) {
            assert!(!dev.id.is_empty());
            assert!(!dev.name.is_empty());
        }
        // At most one default device per direction.
        assert!(capture.iter().filter(|d| d.is_default).count() <= 1);
        assert!(render.iter().filter(|d| d.is_default).count() <= 1);
    }

    #[test]
    fn routing_empty_devices_reports_no_microphone() {
        let result = resolve_microphone_routing(
            &[],
            &MicrophoneSelection::SystemDefault,
            &[],
            &HashMap::new(),
        );
        assert!(result.candidates.is_empty());
        assert!(result.resolved_device.is_none());
        assert_eq!(
            result.input_routing_message.as_deref(),
            Some("No microphone input found")
        );
    }

    #[test]
    fn routing_respects_specific_device_and_fallback_message() {
        let devices = sample_devices();
        let mut names = HashMap::new();
        names.insert("mic-unplugged".to_string(), "Yeti Nano".to_string());

        let direct = resolve_microphone_routing(
            &devices,
            &MicrophoneSelection::Device("mic-usb".into()),
            &[],
            &names,
        );
        assert_eq!(direct.resolved_device.as_ref().unwrap().id, "mic-usb");
        assert!(direct
            .input_routing_message
            .as_deref()
            .unwrap()
            .contains("Shure MV7"));

        assert!(!direct.is_fallback);
        assert_eq!(direct.unavailable_name, None);

        let fallback = resolve_microphone_routing(
            &devices,
            &MicrophoneSelection::Device("mic-unplugged".into()),
            &["mic-usb".into()],
            &names,
        );
        assert_eq!(fallback.resolved_device.as_ref().unwrap().id, "mic-usb");
        assert!(fallback.is_fallback);
        assert_eq!(fallback.unavailable_name.as_deref(), Some("Yeti Nano"));
        let msg = fallback.input_routing_message.unwrap();
        assert!(msg.contains("Yeti Nano"));
        assert!(msg.contains("Shure MV7"));
    }

    #[test]
    fn routing_automatic_prefers_priority_list() {
        let devices = sample_devices();
        let res = resolve_microphone_routing(
            &devices,
            &MicrophoneSelection::Automatic,
            &["mic-bt".into(), "mic-usb".into()],
            &HashMap::new(),
        );
        assert_eq!(res.candidates[0].id, "mic-bt");
        assert_eq!(res.candidates[1].id, "mic-usb");
        assert_eq!(res.candidates[2].id, "mic-default");
    }

    #[test]
    fn mic_test_status_transitions() {
        assert_eq!(
            resolve_mic_test_status(0.0, 0.5, None, None),
            MicTestStatus::Idle
        );
        assert_eq!(
            resolve_mic_test_status(0.0, 2.5, None, None),
            MicTestStatus::NoSignal
        );
        assert_eq!(
            resolve_mic_test_status(0.1, 2.5, Some(2.5), Some(2.5)),
            MicTestStatus::PickingUpAudio
        );
        // Grace window after audible speech
        assert_eq!(
            resolve_mic_test_status(0.0, 4.0, Some(2.5), Some(2.5)),
            MicTestStatus::PickingUpAudio
        );
    }

    #[test]
    fn evaluate_microphone_privacy_covers_policy_and_consent_cases() {
        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot::default()),
            MicrophoneAccessStatus::Unknown
        );

        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                policy_hklm: Some(2),
                hkcu_microphone: Some("Allow".into()),
                hkcu_non_packaged: Some("Allow".into()),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Denied
        );

        // Policy Force Allow conflicting with per-user Deny must be treated as Unknown rather
        // than Allowed, suppressing the early cue until real capture establishes access.
        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                policy_hklm: Some(1),
                hkcu_non_packaged: Some("Deny".into()),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Unknown
        );

        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                policy_hklm: Some(1),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Allowed
        );

        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                hklm_microphone: Some("deny".into()),
                hkcu_microphone: Some("Allow".into()),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Denied
        );

        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                hklm_microphone: Some("Allow".into()),
                hkcu_microphone: Some("Allow".into()),
                hkcu_non_packaged: Some("Deny".into()),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Denied
        );

        assert_eq!(
            evaluate_microphone_privacy(&WindowsMicrophonePrivacySnapshot {
                hklm_microphone: Some("Allow".into()),
                hkcu_microphone: Some("Allow".into()),
                hkcu_non_packaged: Some("Allow".into()),
                ..Default::default()
            }),
            MicrophoneAccessStatus::Allowed
        );
    }
}
