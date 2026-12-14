//! Synthesized audio feedback chimes (start / stop / error) played over WASAPI,
//! Windows media key pause/resume (`VK_MEDIA_PLAY_PAUSE`), and per-session system
//! audio ducking (`duck_system_audio_while_recording`).

use std::f32::consts::PI;
use std::mem::size_of;
use std::thread;
use std::time::Duration;

use anyhow::{Result, anyhow};
use tracing::{debug, warn};
use wasapi::{DeviceEnumerator, Direction, SampleType, StreamMode, WaveFormat};
use windows::Win32::Media::Audio::{
    AudioSessionStateActive, EDataFlow, IAudioSessionControl2, IAudioSessionManager2, IMMDevice,
    IMMDeviceEnumerator, ISimpleAudioVolume, MMDeviceEnumerator, eCapture, eCommunications,
    eConsole, eRender,
};
use windows::Win32::System::Com::{
    CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree,
    CoUninitialize,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, SendInput, VK_MEDIA_PLAY_PAUSE,
};
use windows::core::{GUID, HRESULT, Interface, PWSTR};

use crate::audio::ComGuard;

/// Type of subtle UI chime to play on recording lifecycle transitions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AudioCueKind {
    /// Gentle ascending two-tone chime when dictation/recording starts.
    Start,
    /// Gentle descending two-tone chime when dictation/recording finishes.
    Stop,
    /// Soft muted low double-pulse when an error occurs (e.g. mic unavailable).
    Error,
}

/// Convenience player storing current `sounds_enabled` and `sounds_volume` settings.
#[derive(Debug, Clone, Copy)]
pub struct AudioCuePlayer {
    pub enabled: bool,
    pub volume: f32,
}

impl Default for AudioCuePlayer {
    fn default() -> Self {
        Self {
            enabled: true,
            volume: 0.5,
        }
    }
}

impl AudioCuePlayer {
    pub fn new(enabled: bool, volume: f32) -> Self {
        Self {
            enabled,
            volume: volume.clamp(0.0, 1.0),
        }
    }

    pub fn play(&self, kind: AudioCueKind) {
        play_cue(kind, self.enabled, self.volume);
    }
}

/// Synthesizes a clean mono `f32` harmonic chime at `sample_rate` Hz scaled by `volume` (`0..=1`).
pub fn synthesize_cue_samples(kind: AudioCueKind, sample_rate: u32, volume: f32) -> Vec<f32> {
    let sr = sample_rate.max(8_000) as f32;
    let gain = volume.clamp(0.0, 1.0) * 0.28;
    if gain <= 1e-5 {
        return Vec::new();
    }

    // Each note is (start_sec, duration_sec, freq_hz, harmonic_mix).
    let notes: &[(f32, f32, f32, f32)] = match kind {
        AudioCueKind::Start => &[
            (0.000, 0.085, 523.25, 0.18), // C5
            (0.055, 0.115, 659.25, 0.15), // E5
        ],
        AudioCueKind::Stop => &[
            (0.000, 0.080, 659.25, 0.16), // E5
            (0.050, 0.115, 493.88, 0.14), // B4
        ],
        AudioCueKind::Error => &[
            (0.000, 0.085, 311.13, 0.22), // D#4
            (0.095, 0.105, 277.18, 0.20), // C#4
        ],
    };

    let total_secs = notes
        .iter()
        .map(|(s, d, _, _)| s + d)
        .fold(0.0f32, f32::max)
        + 0.015;
    let total_samples = (total_secs * sr).ceil() as usize;
    let mut out = vec![0.0f32; total_samples];

    for &(start, dur, freq, harmonic) in notes {
        let start_idx = (start * sr) as usize;
        let len = (dur * sr) as usize;
        let attack = (0.008 * sr).max(1.0);

        for i in 0..len {
            let idx = start_idx + i;
            if idx >= out.len() {
                break;
            }
            let t = i as f32 / sr;
            let env_attack = (i as f32 / attack).min(1.0);
            // Smooth raised-cosine release tail
            let progress = i as f32 / len.max(1) as f32;
            let env_decay = (0.5 * (1.0 + (PI * progress).cos())).powf(1.3);
            let env = env_attack * env_decay;

            let phase = 2.0 * PI * freq * t;
            let tone = phase.sin() + harmonic * (2.0 * phase).sin();
            out[idx] = (out[idx] + tone * env * gain).clamp(-0.95, 0.95);
        }
    }

    out
}

/// Encodes mono `f32` samples into interleaved WASAPI render bytes matching `fmt`.
fn encode_mono_f32_for_wasapi(mono: &[f32], fmt: &WaveFormat) -> Vec<u8> {
    let channels = fmt.get_nchannels().max(1) as usize;
    let bits = fmt.get_bitspersample();
    let sample_type = fmt.get_subformat().unwrap_or(SampleType::Float);
    let bytes_per_sample = (bits as usize / 8).max(2);
    let mut bytes = Vec::with_capacity(mono.len() * channels * bytes_per_sample);

    for &sample in mono {
        let s = if sample.is_finite() {
            sample.clamp(-1.0, 1.0)
        } else {
            0.0
        };
        for _ in 0..channels {
            match (sample_type, bits) {
                (SampleType::Float, 32) => bytes.extend_from_slice(&s.to_le_bytes()),
                (SampleType::Float, 64) => bytes.extend_from_slice(&(s as f64).to_le_bytes()),
                (SampleType::Int, 16) => {
                    let v = (s * i16::MAX as f32).round() as i16;
                    bytes.extend_from_slice(&v.to_le_bytes());
                }
                (SampleType::Int, 24) => {
                    let v = (s * 8_388_607.0).round() as i32;
                    bytes.push((v & 0xFF) as u8);
                    bytes.push(((v >> 8) & 0xFF) as u8);
                    bytes.push(((v >> 16) & 0xFF) as u8);
                }
                (SampleType::Int, 32) => {
                    let v = (s as f64 * i32::MAX as f64).round() as i32;
                    bytes.extend_from_slice(&v.to_le_bytes());
                }
                _ => {
                    let v = (s * i16::MAX as f32).round() as i16;
                    bytes.extend_from_slice(&v.to_le_bytes());
                }
            }
        }
    }
    bytes
}

/// Plays a subtle synthesized audio cue asynchronously on the default Windows WASAPI render
/// endpoint. Never blocks the calling thread and gracefully no-ops when disabled or headless.
pub fn play_cue(kind: AudioCueKind, sounds_enabled: bool, sounds_volume: f32) {
    if !sounds_enabled || !sounds_volume.is_finite() || sounds_volume <= 0.001 {
        return;
    }
    let vol = sounds_volume.clamp(0.0, 1.0);
    let _ = thread::Builder::new()
        .name("resonant-audio-cue".to_string())
        .spawn(move || {
            if let Err(err) = play_cue_blocking(kind, vol) {
                debug!(?kind, error = %err, "Skipped audio cue playback");
            }
        });
}

fn play_cue_blocking(kind: AudioCueKind, volume: f32) -> Result<()> {
    let _com = ComGuard::init_mta();
    let enumerator = DeviceEnumerator::new().map_err(|e| anyhow!("WASAPI enumerator: {e}"))?;
    let device = enumerator
        .get_default_device(Direction::Render)
        .map_err(|e| anyhow!("No default render device: {e}"))?;
    let mut client = device
        .get_iaudioclient()
        .map_err(|e| anyhow!("Activate render client: {e}"))?;
    let mix_format = client
        .get_mixformat()
        .map_err(|e| anyhow!("Get render mix format: {e}"))?;

    let sample_rate = mix_format.get_samplespersec();
    let mono = synthesize_cue_samples(kind, sample_rate, volume);
    if mono.is_empty() {
        return Ok(());
    }
    let encoded = encode_mono_f32_for_wasapi(&mono, &mix_format);
    let frame_bytes = mix_format.get_blockalign().max(1) as usize;
    let total_frames = encoded.len() / frame_bytes;
    let duration_hns = ((total_frames as i64 * 10_000_000) / sample_rate.max(1) as i64)
        .clamp(500_000, 3_000_000);

    client
        .initialize_client(
            &mix_format,
            Direction::Render,
            StreamMode::PollingShared {
                autoconvert: false,
                buffer_duration_hns: duration_hns,
            },
            None,
        )
        .map_err(|e| anyhow!("Init render client: {e}"))?;

    let render = client
        .get_audiorenderclient()
        .map_err(|e| anyhow!("Get IAudioRenderClient: {e}"))?;
    let buffer_frames = client.get_buffer_size().unwrap_or(total_frames as u32) as usize;

    let mut offset_frames = 0usize;
    let mut started = false;

    while offset_frames < total_frames {
        let avail = if !started {
            buffer_frames
        } else {
            client.get_available_space_in_frames().unwrap_or(0) as usize
        };
        if avail > 0 {
            let to_write = (total_frames - offset_frames).min(avail);
            let byte_start = offset_frames * frame_bytes;
            let byte_end = (offset_frames + to_write) * frame_bytes;
            render
                .write_to_device(&encoded[byte_start..byte_end], None)
                .map_err(|e| anyhow!("Write cue audio: {e}"))?;
            offset_frames += to_write;
            if !started {
                client
                    .start_stream()
                    .map_err(|e| anyhow!("Start cue stream: {e}"))?;
                started = true;
            }
        } else {
            thread::sleep(Duration::from_millis(8));
        }
    }

    // Let the buffered tail finish playing out before stopping.
    let tail_ms = ((total_frames as f64 / sample_rate as f64) * 1000.0).ceil() as u64 + 35;
    thread::sleep(Duration::from_millis(tail_ms.min(400)));
    let _ = client.stop_stream();
    Ok(())
}

/// Sends a Windows `VK_MEDIA_PLAY_PAUSE` virtual keystroke via `SendInput` to pause or
/// resume active media playback (`pause_media_while_recording`).
pub fn toggle_media_play_pause() -> Result<()> {
    let inputs = [
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_MEDIA_PLAY_PAUSE,
                    wScan: 0,
                    dwFlags: Default::default(),
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        },
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_MEDIA_PLAY_PAUSE,
                    wScan: 0,
                    dwFlags: KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: 0,
                },
            },
        },
    ];

    let sent = unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) };
    if sent != inputs.len() as u32 {
        return Err(anyhow!(
            "SendInput(VK_MEDIA_PLAY_PAUSE) dispatched {sent}/{} events",
            inputs.len()
        ));
    }
    Ok(())
}

/// Temporarily attenuates other active Windows audio sessions while dictation is recording
/// (`duck_system_audio_while_recording`) and restores their original volumes on `restore()`
/// or `Drop`.
#[derive(Debug, Default)]
pub struct SystemAudioDucker {
    /// `(process_id, original_master_volume)` pairs that were ducked.
    saved_volumes: Vec<(u32, f32)>,
    ducked: bool,
}

impl SystemAudioDucker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_ducked(&self) -> bool {
        self.ducked
    }

    /// Ducks all active audio sessions (except our own process) on the default Windows
    /// render endpoint to `factor` (e.g. `0.25` = 25% of current volume).
    pub fn duck(&mut self, factor: f32) -> Result<()> {
        if self.ducked {
            return Ok(());
        }
        let scale = factor.clamp(0.05, 1.0);
        let my_pid = std::process::id();

        let saved = with_render_sessions(|pid, vol| {
            if pid == my_pid {
                return None;
            }
            let current = unsafe { vol.GetMasterVolume().ok()? };
            if current <= 0.01 {
                return None;
            }
            let target = (current * scale).clamp(0.0, 1.0);
            if unsafe { vol.SetMasterVolume(target, &GUID::zeroed()) }.is_ok() {
                Some((pid, current))
            } else {
                None
            }
        })?;

        self.saved_volumes = saved;
        self.ducked = true;
        Ok(())
    }

    /// Restores any audio sessions previously attenuated by `duck()`.
    pub fn restore(&mut self) {
        if !self.ducked {
            return;
        }
        let saved = std::mem::take(&mut self.saved_volumes);
        self.ducked = false;
        if saved.is_empty() {
            return;
        }
        if let Err(err) = with_render_sessions(|pid, vol| {
            if let Some(&(_, orig)) = saved.iter().find(|&&(p, _)| p == pid) {
                let _ = unsafe { vol.SetMasterVolume(orig.clamp(0.0, 1.0), &GUID::zeroed()) };
            }
            None::<()>
        }) {
            warn!(error = %err, "Failed to restore ducked audio sessions");
        }
    }
}

impl Drop for SystemAudioDucker {
    fn drop(&mut self) {
        self.restore();
    }
}

fn with_render_sessions<T>(
    mut f: impl FnMut(u32, &ISimpleAudioVolume) -> Option<T>,
) -> Result<Vec<T>> {
    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let should_uninit = hr.is_ok();

    let result = (|| -> Result<Vec<T>> {
        let enumerator: IMMDeviceEnumerator =
            unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }
                .map_err(|e| anyhow!("CoCreateInstance(MMDeviceEnumerator): {e}"))?;
        let device = unsafe { enumerator.GetDefaultAudioEndpoint(eRender, eConsole) }
            .map_err(|e| anyhow!("GetDefaultAudioEndpoint(eRender): {e}"))?;
        let manager = activate_device_interface::<IAudioSessionManager2>(&device)
            .map_err(|e| anyhow!("Activate(IAudioSessionManager2): {e}"))?;
        let session_enum = unsafe { manager.GetSessionEnumerator() }
            .map_err(|e| anyhow!("GetSessionEnumerator: {e}"))?;
        let count = unsafe { session_enum.GetCount() }.unwrap_or(0);

        let mut collected = Vec::new();
        for idx in 0..count {
            let Ok(ctrl) = (unsafe { session_enum.GetSession(idx) }) else {
                continue;
            };
            let state = unsafe { ctrl.GetState() }.ok();
            if state != Some(AudioSessionStateActive) {
                continue;
            }
            let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
                continue;
            };
            let Ok(pid) = (unsafe { ctrl2.GetProcessId() }) else {
                continue;
            };
            let Ok(vol) = ctrl.cast::<ISimpleAudioVolume>() else {
                continue;
            };
            if let Some(item) = f(pid, &vol) {
                collected.push(item);
            }
        }
        Ok(collected)
    })();

    if should_uninit {
        unsafe { CoUninitialize() };
    }

    result
}

/// Stable identifier tuple `(capture_console, capture_comms, render_console, render_comms)`
/// of the current default Windows audio endpoints, used to distinguish headset/Bluetooth
/// switches from an intentional call end.
pub type AudioEndpointFingerprint = (
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
);

/// Combined snapshot from a single COM/WASAPI pass over default capture/render endpoints.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct AudioSessionEndpointProbe {
    pub capture_pids: Option<std::collections::HashSet<u32>>,
    pub render_pids: Option<std::collections::HashSet<u32>>,
    pub endpoint_fingerprint: Option<AudioEndpointFingerprint>,
}

fn collect_active_session_pids(
    device: &IMMDevice,
    my_pid: u32,
    pids: &mut std::collections::HashSet<u32>,
) {
    let Ok(manager) = activate_device_interface::<IAudioSessionManager2>(device) else {
        return;
    };
    let Ok(session_enum) = (unsafe { manager.GetSessionEnumerator() }) else {
        return;
    };
    let count = unsafe { session_enum.GetCount() }.unwrap_or(0);
    for idx in 0..count {
        let Ok(ctrl) = (unsafe { session_enum.GetSession(idx) }) else {
            continue;
        };
        let state = unsafe { ctrl.GetState() }.ok();
        if state != Some(AudioSessionStateActive) {
            continue;
        }
        let Ok(ctrl2) = ctrl.cast::<IAudioSessionControl2>() else {
            continue;
        };
        if let Ok(pid) = unsafe { ctrl2.GetProcessId() } {
            if pid != 0 && pid != my_pid {
                pids.insert(pid);
            }
        }
    }
}

fn inspect_flow_endpoints_and_pids(
    enumerator: &IMMDeviceEnumerator,
    flow: EDataFlow,
    my_pid: u32,
    need_pids: bool,
) -> (
    Option<String>,
    Option<String>,
    Option<std::collections::HashSet<u32>>,
) {
    let console_dev = unsafe { enumerator.GetDefaultAudioEndpoint(flow, eConsole) }.ok();
    let comms_dev = unsafe { enumerator.GetDefaultAudioEndpoint(flow, eCommunications) }.ok();
    let console_id = console_dev
        .as_ref()
        .and_then(|dev| unsafe { device_id_string(dev) });
    let comms_id = comms_dev
        .as_ref()
        .and_then(|dev| unsafe { device_id_string(dev) });

    if !need_pids || (console_dev.is_none() && comms_dev.is_none()) {
        return (console_id, comms_id, None);
    }

    let mut pids = std::collections::HashSet::new();
    if let Some(dev) = console_dev.as_ref() {
        collect_active_session_pids(dev, my_pid, &mut pids);
    }
    let same_endpoint = console_id.is_some() && console_id == comms_id;
    if !same_endpoint {
        if let Some(dev) = comms_dev.as_ref() {
            collect_active_session_pids(dev, my_pid, &mut pids);
        }
    }
    (console_id, comms_id, Some(pids))
}

/// Inspects active WASAPI session PIDs and/or default endpoint IDs in a single COM pass,
/// deduplicating session enumeration when Console and Communications point to the same device.
pub fn inspect_audio_sessions_and_endpoints(
    need_capture_pids: bool,
    need_render_pids: bool,
    need_fingerprint: bool,
) -> AudioSessionEndpointProbe {
    if !need_capture_pids && !need_render_pids && !need_fingerprint {
        return AudioSessionEndpointProbe::default();
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let should_uninit = hr.is_ok();
    let my_pid = std::process::id();

    let result = (|| -> Option<AudioSessionEndpointProbe> {
        let enumerator: IMMDeviceEnumerator =
            unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }.ok()?;

        let (cap_console, cap_comms, capture_pids) = if need_capture_pids || need_fingerprint {
            inspect_flow_endpoints_and_pids(&enumerator, eCapture, my_pid, need_capture_pids)
        } else {
            (None, None, None)
        };

        let (ren_console, ren_comms, render_pids) = if need_render_pids || need_fingerprint {
            inspect_flow_endpoints_and_pids(&enumerator, eRender, my_pid, need_render_pids)
        } else {
            (None, None, None)
        };

        let endpoint_fingerprint = if need_fingerprint {
            Some((cap_console, cap_comms, ren_console, ren_comms))
        } else {
            None
        };

        Some(AudioSessionEndpointProbe {
            capture_pids,
            render_pids,
            endpoint_fingerprint,
        })
    })();

    if should_uninit {
        unsafe { CoUninitialize() };
    }

    result.unwrap_or_default()
}

/// Enumerates process IDs owning active WASAPI audio sessions on the default console or
/// communications endpoint for `flow` (`eCapture` or `eRender`), excluding this process.
pub fn active_audio_session_pids(flow: EDataFlow) -> Result<std::collections::HashSet<u32>> {
    let probe = inspect_audio_sessions_and_endpoints(flow == eCapture, flow == eRender, false);
    let pids = if flow == eCapture {
        probe.capture_pids
    } else if flow == eRender {
        probe.render_pids
    } else {
        None
    };
    pids.ok_or_else(|| anyhow!("No default audio endpoint for flow {}", flow.0))
}

/// Returns `(active_capture_pids, active_render_pids)` across default Windows audio endpoints.
pub fn active_capture_and_render_pids(
) -> (
    Option<std::collections::HashSet<u32>>,
    Option<std::collections::HashSet<u32>>,
) {
    let probe = inspect_audio_sessions_and_endpoints(true, true, false);
    (probe.capture_pids, probe.render_pids)
}

unsafe fn device_id_string(device: &IMMDevice) -> Option<String> {
    let raw: PWSTR = unsafe { device.GetId() }.ok()?;
    if raw.0.is_null() {
        return None;
    }
    let mut len = 0usize;
    unsafe {
        while *raw.0.add(len) != 0 {
            len += 1;
        }
        let slice = std::slice::from_raw_parts(raw.0, len);
        let id = String::from_utf16_lossy(slice);
        CoTaskMemFree(Some(raw.0.cast()));
        Some(id)
    }
}

/// Returns the current default capture/render endpoint IDs across Console and Communications roles.
pub fn default_audio_endpoint_fingerprint() -> Option<AudioEndpointFingerprint> {
    inspect_audio_sessions_and_endpoints(false, false, true).endpoint_fingerprint
}

/// Calls `IMMDevice::Activate(iid, CLSCTX_ALL, NULL, &out)` directly via COM vtable slot 3
/// (so we don't require the `Win32_System_Com_StructuredStorage` feature for unused `PROPVARIANT`).
fn activate_device_interface<T: Interface>(device: &IMMDevice) -> windows::core::Result<T> {
    type ActivateFn = unsafe extern "system" fn(
        this: *mut core::ffi::c_void,
        iid: *const GUID,
        clsctx: u32,
        activation_params: *const core::ffi::c_void,
        out_interface: *mut *mut core::ffi::c_void,
    ) -> HRESULT;

    unsafe {
        let raw = device.as_raw();
        let vtbl = *(raw as *const *const *const core::ffi::c_void);
        let activate: ActivateFn = std::mem::transmute(*vtbl.add(3));
        let mut out: *mut core::ffi::c_void = std::ptr::null_mut();
        let hr = activate(raw, &T::IID, CLSCTX_ALL.0, std::ptr::null(), &mut out);
        hr.ok()?;
        Ok(T::from_raw(out))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cue_synthesis_produces_bounded_nonzero_waveforms() {
        for kind in [AudioCueKind::Start, AudioCueKind::Stop, AudioCueKind::Error] {
            let samples = synthesize_cue_samples(kind, 48_000, 0.7);
            assert!(!samples.is_empty());
            let max_amp = samples.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
            assert!(max_amp > 0.05 && max_amp <= 1.0, "max_amp={max_amp}");
        }
        assert!(synthesize_cue_samples(AudioCueKind::Start, 48_000, 0.0).is_empty());
    }
}
