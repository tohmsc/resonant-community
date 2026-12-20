//! Windows WASAPI audio subsystem: device enumeration, microphone capture,
//! system audio loopback for meetings, and synthesized feedback cues.

pub mod capture;
pub mod cues;
pub mod devices;
pub mod loopback;

pub mod quiet_speech;

pub use capture::{
    AudioCaptureSession, CaptureConfig, CaptureLevelSnapshot, CaptureOutput, CaptureSampleBuffer,
    StreamingResampler,
    TARGET_CHANNELS, TARGET_SAMPLE_RATE, compute_rms_and_db, decode_wasapi_bytes_to_mono_f32,
    downmix_to_mono, normalized_audio_power, perceptual_mic_level, read_wav_as_mono_16k,
    resample_linear, write_mono_wav,
};
pub use cues::{AudioCueKind, AudioCuePlayer, SystemAudioDucker, play_cue, toggle_media_play_pause};
pub use devices::{
    AudioInputDevice, MicDto, MicLevelMonitor, MicTestLevel, MicTestStatus,
    MicrophoneAccessStatus, MicrophoneRoutingResult, MicrophoneSelection,
    WindowsMicrophonePrivacySnapshot, check_windows_microphone_access, default_capture_device,
    default_render_device, enumerate_capture_devices, enumerate_render_devices,
    evaluate_microphone_privacy, remember_priority_uids, resolve_microphone_routing,
};
pub use loopback::{
    compact_mic_name, HealthTickInput, LoopbackConfig, MeetingAudioCapture, MeetingAudioHealth,
    MeetingAudioHealthTracker, MeetingLevels, MeetingLoopbackSession, mix_tracks, write_stereo_wav,
};

/// RAII guard for COM multithreaded apartment (MTA) initialization on worker threads.
///
/// Tolerates `S_OK`, `S_FALSE` (already initialized as MTA on this thread), and
/// `RPC_E_CHANGED_MODE` (already initialized as STA on a UI/test thread). Calls
/// `wasapi::deinitialize()` on drop only when `CoInitializeEx` succeeded.
pub struct ComGuard {
    should_uninit: bool,
}

impl ComGuard {
    /// Initializes COM in MTA mode on the current thread.
    pub fn init_mta() -> Self {
        let hr = wasapi::initialize_mta();
        // S_OK (0) and S_FALSE (1) both increment the COM init count and require
        // a matching CoUninitialize; RPC_E_CHANGED_MODE (0x80010106) means COM is
        // already active in STA mode and must NOT be uninitialized by us.
        Self {
            should_uninit: hr.is_ok(),
        }
    }
}

impl Drop for ComGuard {
    fn drop(&mut self) {
        if self.should_uninit {
            // SAFETY: Balanced with the successful `wasapi::initialize_mta()` call on
            // the same thread, and callers drop WASAPI COM wrappers before this guard.
            unsafe {
                wasapi::deinitialize();
            }
        }
    }
}
