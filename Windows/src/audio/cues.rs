//! Synthesized audio feedback cues played over a persistent warm WASAPI render stream,
//! Windows media key pause/resume (`VK_MEDIA_PLAY_PAUSE`), and per-session system
//! audio ducking (`duck_system_audio_while_recording`).

use std::collections::HashMap;
use std::f64::consts::PI;
use std::fmt;
use std::io::Cursor;
use std::mem::size_of;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use tracing::{debug, warn};
use wasapi::{
    AudioClient, AudioRenderClient, DeviceEnumerator, Direction, SampleType, StreamMode, WaveFormat,
};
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

const DEFAULT_COLD_START_SETTLE_MS: u64 = 35;
const DEFAULT_IDLE_WARM_TIMEOUT: Duration = Duration::from_secs(15);
const INTER_CUE_GAP_MS: u64 = 12;

/// Type of subtle UI chime to play on dictation, paste, and agent lifecycle transitions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AudioCueKind {
    Start,
    Stop,
    Lock,
    Success,
    Warning,
    Error,
    CommandStart,
    MemoStart,
    MemoStop,
    AgentStart,
    AgentSuccess,
    AgentFailure,
}

/// Startup outcome of the underlying audio output driver.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EngineStartResult {
    AlreadyRunning,
    JustStarted,
    Failed,
}

/// Abstract audio output backend owned exclusively by the dedicated cue worker thread.
pub trait CueOutputDriver {
    fn sample_rate(&self) -> u32;
    fn is_running(&self) -> bool;
    /// True when the driver expects wall-clock settle waiting in addition to silence padding.
    fn needs_wallclock_settle(&self) -> bool {
        false
    }
    fn ensure_running(&mut self) -> EngineStartResult;
    fn write_silence_ms(&mut self, duration_ms: u64, abort: &dyn Fn() -> bool) -> Result<()>;
    fn play_samples(&mut self, samples: &[f32], abort: &dyn Fn() -> bool) -> Result<()>;
    fn flush_tail(&mut self, _abort: &dyn Fn() -> bool) {}
    fn has_pending_audio(&self) -> bool {
        false
    }
    fn tear_down(&mut self);
}

pub type CueDispatchedHook = Arc<dyn Fn(AudioCueKind, f32) + Send + Sync>;

#[derive(Clone)]
struct CueConfig {
    enabled: bool,
    volume: f32,
    bypass_hardware_in_tests: bool,
    cold_start_settle_ms: u64,
    idle_warm_timeout: Duration,
    on_cue_dispatched: Option<CueDispatchedHook>,
}

enum CueCommand {
    Prewarm,
    Play {
        kind: AudioCueKind,
        generation: u64,
        idle_only_epoch: Option<u64>,
    },
    CancelIdlePlayback,
    CancelPending,
    TearDown,
    Shutdown,
    #[cfg(test)]
    Sync(mpsc::Sender<()>),
}

struct CueWorkerHandle {
    tx: mpsc::Sender<CueCommand>,
    join: Option<JoinHandle<()>>,
}

type DriverFactory = Box<dyn FnMut() -> Box<dyn CueOutputDriver> + Send>;

/// Persistent asynchronous audio cue player matching Mac `AudioCuePlayer`.
///
/// Never blocks the caller, serializes rapid cues over a single warm WASAPI render stream,
/// prepends silence during cold device spin-up to avoid clipped attacks, invalidates delayed
/// idle cues when capture begins, and joins cleanly on shutdown/drop.
pub struct AudioCuePlayer {
    config: Arc<Mutex<CueConfig>>,
    has_injected_driver: bool,
    generation: Arc<AtomicU64>,
    capture_active: Arc<AtomicBool>,
    capture_epoch: Arc<AtomicU64>,
    shutdown_flag: Arc<AtomicBool>,
    worker_factory: Mutex<Option<DriverFactory>>,
    worker: Mutex<Option<CueWorkerHandle>>,
}

impl fmt::Debug for AudioCuePlayer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let cfg = self.config.lock().ok();
        f.debug_struct("AudioCuePlayer")
            .field("enabled", &cfg.as_ref().map(|c| c.enabled))
            .field("volume", &cfg.as_ref().map(|c| c.volume))
            .finish()
    }
}

impl Default for AudioCuePlayer {
    fn default() -> Self {
        Self::new(true, 0.5)
    }
}

impl AudioCuePlayer {
    pub fn new(enabled: bool, volume: f32) -> Self {
        let clamped = if volume.is_finite() {
            volume.clamp(0.0, 1.0)
        } else {
            0.0
        };
        Self {
            config: Arc::new(Mutex::new(CueConfig {
                enabled,
                volume: clamped,
                bypass_hardware_in_tests: cfg!(test),
                cold_start_settle_ms: DEFAULT_COLD_START_SETTLE_MS,
                idle_warm_timeout: DEFAULT_IDLE_WARM_TIMEOUT,
                on_cue_dispatched: None,
            })),
            has_injected_driver: false,
            generation: Arc::new(AtomicU64::new(0)),
            capture_active: Arc::new(AtomicBool::new(false)),
            capture_epoch: Arc::new(AtomicU64::new(0)),
            shutdown_flag: Arc::new(AtomicBool::new(false)),
            worker_factory: Mutex::new(Some(Box::new(|| Box::new(WasapiCueDriver::default())))),
            worker: Mutex::new(None),
        }
    }

    /// Creates a player backed by a custom output driver factory (used in deterministic tests).
    pub fn with_driver_factory<F>(
        enabled: bool,
        volume: f32,
        cold_start_settle_ms: u64,
        factory: F,
    ) -> Self
    where
        F: FnMut() -> Box<dyn CueOutputDriver> + Send + 'static,
    {
        let clamped = if volume.is_finite() {
            volume.clamp(0.0, 1.0)
        } else {
            0.0
        };
        Self {
            config: Arc::new(Mutex::new(CueConfig {
                enabled,
                volume: clamped,
                bypass_hardware_in_tests: false,
                cold_start_settle_ms,
                idle_warm_timeout: DEFAULT_IDLE_WARM_TIMEOUT,
                on_cue_dispatched: None,
            })),
            has_injected_driver: true,
            generation: Arc::new(AtomicU64::new(0)),
            capture_active: Arc::new(AtomicBool::new(false)),
            capture_epoch: Arc::new(AtomicU64::new(0)),
            shutdown_flag: Arc::new(AtomicBool::new(false)),
            worker_factory: Mutex::new(Some(Box::new(factory))),
            worker: Mutex::new(None),
        }
    }

    pub fn set_enabled_and_volume(&self, enabled: bool, volume: f32) {
        let clamped = if volume.is_finite() {
            volume.clamp(0.0, 1.0)
        } else {
            0.0
        };
        if let Ok(mut cfg) = self.config.lock() {
            cfg.enabled = enabled;
            cfg.volume = clamped;
        }
        if !enabled || clamped <= 0.001 {
            self.tear_down();
        }
    }

    pub fn set_bypass_hardware_in_tests(&self, bypass: bool) {
        if let Ok(mut cfg) = self.config.lock() {
            cfg.bypass_hardware_in_tests = bypass;
        }
    }

    pub fn set_idle_warm_timeout_for_test(&self, timeout: Duration) {
        if let Ok(mut cfg) = self.config.lock() {
            cfg.idle_warm_timeout = timeout;
        }
    }

    pub fn set_on_cue_dispatched(&self, hook: Option<CueDispatchedHook>) {
        if let Ok(mut cfg) = self.config.lock() {
            cfg.on_cue_dispatched = hook;
        }
    }

    fn should_use_hardware(&self) -> Option<(f32, Option<CueDispatchedHook>, bool)> {
        let cfg = self.config.lock().ok()?;
        let vol = if cfg.volume.is_finite() {
            cfg.volume.clamp(0.0, 1.0)
        } else {
            0.0
        };
        if !cfg.enabled || vol <= 0.001 {
            return None;
        }
        let bypass = !self.has_injected_driver && cfg.bypass_hardware_in_tests && cfg!(test);
        Some((vol, cfg.on_cue_dispatched.clone(), !bypass))
    }

    fn ensure_worker_sender(&self) -> Option<mpsc::Sender<CueCommand>> {
        if self.shutdown_flag.load(Ordering::Acquire) {
            return None;
        }
        let mut guard = self.worker.lock().ok()?;
        if let Some(ref handle) = *guard {
            return Some(handle.tx.clone());
        }
        let mut factory = self.worker_factory.lock().ok()?.take()?;
        let (tx, rx) = mpsc::channel();
        let config = Arc::clone(&self.config);
        let generation = Arc::clone(&self.generation);
        let capture_active = Arc::clone(&self.capture_active);
        let capture_epoch = Arc::clone(&self.capture_epoch);
        let shutdown_flag = Arc::clone(&self.shutdown_flag);
        let join = thread::Builder::new()
            .name("resonant-audio-cues".to_string())
            .spawn(move || {
                let mut driver = factory();
                run_cue_worker(
                    rx,
                    config,
                    generation,
                    capture_active,
                    capture_epoch,
                    shutdown_flag,
                    driver.as_mut(),
                );
            })
            .ok()?;
        *guard = Some(CueWorkerHandle {
            tx: tx.clone(),
            join: Some(join),
        });
        Some(tx)
    }

    pub fn prewarm(&self) {
        let Some((_, _, use_hw)) = self.should_use_hardware() else {
            return;
        };
        if !use_hw {
            return;
        }
        if let Some(tx) = self.ensure_worker_sender() {
            let _ = tx.send(CueCommand::Prewarm);
        }
    }

    /// Drops all queued cues and silences any buffered cue tail while keeping a clean stream warm.
    pub fn cancel_pending(&self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
        if let Ok(guard) = self.worker.lock() {
            if let Some(ref handle) = *guard {
                let _ = handle.tx.send(CueCommand::CancelPending);
            }
        }
    }

    pub fn tear_down(&self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
        if let Ok(guard) = self.worker.lock() {
            if let Some(ref handle) = *guard {
                let _ = handle.tx.send(CueCommand::TearDown);
            }
        }
    }

    pub fn shutdown(&self) {
        self.shutdown_flag.store(true, Ordering::Release);
        self.generation.fetch_add(1, Ordering::AcqRel);
        let handle = if let Ok(mut guard) = self.worker.lock() {
            guard.take()
        } else {
            None
        };
        if let Some(mut handle) = handle {
            let _ = handle.tx.send(CueCommand::Shutdown);
            if let Some(join) = handle.join.take() {
                let _ = join.join();
            }
        }
    }

    /// Updates whether microphone capture is currently active or shutting down.
    ///
    /// Entering capture increments `capture_epoch` so any queued idle-only cue becomes stale,
    /// and asks the worker to tear down buffered idle-cue tail before recording starts.
    pub fn set_capture_active(&self, active: bool) {
        if active {
            let was_active = self.capture_active.swap(true, Ordering::AcqRel);
            if !was_active {
                self.capture_epoch.fetch_add(1, Ordering::AcqRel);
                if let Ok(guard) = self.worker.lock() {
                    if let Some(ref handle) = *guard {
                        let _ = handle.tx.send(CueCommand::CancelIdlePlayback);
                    }
                }
            }
        } else {
            self.capture_active.store(false, Ordering::Release);
        }
    }

    pub fn current_generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    pub fn play(&self, kind: AudioCueKind) {
        self.enqueue_play(kind, None, None);
    }

    /// Enqueues `kind` only if cue generation still matches `expected_generation` captured at claim time.
    pub fn play_for_generation(&self, kind: AudioCueKind, expected_generation: u64) {
        self.enqueue_play(kind, None, Some(expected_generation));
    }

    /// Enqueues `kind` only while capture stays idle within the same capture epoch until
    /// rendering completes; starting a new capture cancels or skips stale idle cues.
    pub fn play_when_idle(&self, kind: AudioCueKind) {
        let epoch = self.capture_epoch.load(Ordering::Acquire);
        if self.capture_active.load(Ordering::Acquire) {
            return;
        }
        self.enqueue_play(kind, Some(epoch), None);
    }

    fn enqueue_play(
        &self,
        kind: AudioCueKind,
        idle_only_epoch: Option<u64>,
        pinned_generation: Option<u64>,
    ) {
        if let Some(expected_gen) = pinned_generation {
            if self.generation.load(Ordering::Acquire) != expected_gen {
                return;
            }
        }
        if let Some(expected_epoch) = idle_only_epoch {
            if self.capture_active.load(Ordering::Acquire)
                || self.capture_epoch.load(Ordering::Acquire) != expected_epoch
            {
                return;
            }
        }
        let Some((vol, hook, use_hw)) = self.should_use_hardware() else {
            return;
        };
        if let Some(expected_gen) = pinned_generation {
            if self.generation.load(Ordering::Acquire) != expected_gen {
                return;
            }
        }
        if let Some(expected_epoch) = idle_only_epoch {
            if self.capture_active.load(Ordering::Acquire)
                || self.capture_epoch.load(Ordering::Acquire) != expected_epoch
            {
                return;
            }
        }
        if let Some(cb) = hook {
            cb(kind, vol);
        }
        if !use_hw {
            return;
        }
        let generation = pinned_generation.unwrap_or_else(|| self.generation.load(Ordering::Acquire));
        if let Some(tx) = self.ensure_worker_sender() {
            let _ = tx.send(CueCommand::Play {
                kind,
                generation,
                idle_only_epoch,
            });
        }
    }

    pub fn play_start(&self) {
        self.play(AudioCueKind::Start);
    }

    pub fn play_stop(&self) {
        self.play(AudioCueKind::Stop);
    }

    pub fn play_lock(&self) {
        self.play(AudioCueKind::Lock);
    }

    pub fn play_success(&self) {
        self.play(AudioCueKind::Success);
    }

    pub fn play_warning(&self) {
        self.play(AudioCueKind::Warning);
    }

    pub fn play_error(&self) {
        self.play(AudioCueKind::Error);
    }

    pub fn play_command_start(&self) {
        self.play(AudioCueKind::CommandStart);
    }

    pub fn play_memo_start(&self) {
        self.play(AudioCueKind::MemoStart);
    }

    pub fn play_memo_stop(&self) {
        self.play(AudioCueKind::MemoStop);
    }

    pub fn play_agent_start(&self) {
        self.play(AudioCueKind::AgentStart);
    }

    pub fn play_agent_success(&self) {
        self.play(AudioCueKind::AgentSuccess);
    }

    pub fn play_agent_failure(&self) {
        self.play(AudioCueKind::AgentFailure);
    }

    #[cfg(test)]
    pub fn is_shutdown(&self) -> bool {
        self.shutdown_flag.load(Ordering::Acquire)
    }

    #[cfg(test)]
    pub fn generation_for_test(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    #[cfg(test)]
    pub fn flush_for_test(&self) -> bool {
        let tx = if let Ok(guard) = self.worker.lock() {
            guard.as_ref().map(|h| h.tx.clone())
        } else {
            None
        };
        let Some(tx) = tx else {
            return true;
        };
        let (done_tx, done_rx) = mpsc::channel();
        if tx.send(CueCommand::Sync(done_tx)).is_err() {
            return false;
        }
        done_rx.recv_timeout(Duration::from_secs(2)).is_ok()
    }
}

impl Drop for AudioCuePlayer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

type SampleCacheKey = (AudioCueKind, u32, u32);
const MAX_CACHED_CUE_BUFFERS: usize = 64;

fn run_cue_worker(
    rx: mpsc::Receiver<CueCommand>,
    config: Arc<Mutex<CueConfig>>,
    generation: Arc<AtomicU64>,
    capture_active: Arc<AtomicBool>,
    capture_epoch: Arc<AtomicU64>,
    shutdown_flag: Arc<AtomicBool>,
    driver: &mut dyn CueOutputDriver,
) {
    let _com = ComGuard::init_mta();
    let mut settle_deadline: Option<Instant> = None;
    let mut last_activity: Option<Instant> = None;
    let mut last_written_had_cue = false;
    let mut last_written_had_idle_cue = false;
    let mut sample_cache: HashMap<SampleCacheKey, Arc<[f32]>> = HashMap::new();

    loop {
        let idle_timeout = config
            .lock()
            .map(|c| c.idle_warm_timeout)
            .unwrap_or(DEFAULT_IDLE_WARM_TIMEOUT);

        let next_cmd = if driver.is_running() {
            let remaining = last_activity
                .map(|t| idle_timeout.saturating_sub(t.elapsed()))
                .unwrap_or(idle_timeout);
            match rx.recv_timeout(remaining) {
                Ok(cmd) => cmd,
                Err(RecvTimeoutError::Timeout) => {
                    let abort = || shutdown_flag.load(Ordering::Acquire);
                    driver.flush_tail(&abort);
                    driver.tear_down();
                    settle_deadline = None;
                    last_activity = None;
                    last_written_had_cue = false;
                    last_written_had_idle_cue = false;
                    continue;
                }
                Err(RecvTimeoutError::Disconnected) => break,
            }
        } else {
            match rx.recv() {
                Ok(cmd) => cmd,
                Err(_) => break,
            }
        };

        match next_cmd {
            CueCommand::Shutdown => {
                driver.tear_down();
                break;
            }
            CueCommand::TearDown => {
                driver.tear_down();
                settle_deadline = None;
                last_activity = None;
                last_written_had_cue = false;
                last_written_had_idle_cue = false;
            }
            CueCommand::CancelIdlePlayback => {
                if last_written_had_idle_cue {
                    if driver.has_pending_audio() {
                        driver.tear_down();
                        settle_deadline = None;
                        last_activity = None;
                        last_written_had_cue = false;
                    }
                    last_written_had_idle_cue = false;
                }
            }
            CueCommand::CancelPending => {
                if last_written_had_cue && driver.has_pending_audio() {
                    driver.tear_down();
                    settle_deadline = None;
                    last_activity = None;
                }
                last_written_had_cue = false;
                last_written_had_idle_cue = false;
            }
            #[cfg(test)]
            CueCommand::Sync(done_tx) => {
                let _ = done_tx.send(());
            }
            CueCommand::Prewarm => {
                let Some((enabled, _, settle_ms)) = snapshot_cue_config(&config) else {
                    continue;
                };
                if !enabled {
                    continue;
                }
                let abort = || shutdown_flag.load(Ordering::Acquire);
                match driver.ensure_running() {
                    EngineStartResult::Failed => {
                        driver.tear_down();
                        settle_deadline = None;
                        last_activity = None;
                        last_written_had_cue = false;
                        last_written_had_idle_cue = false;
                    }
                    EngineStartResult::JustStarted => {
                        if settle_ms > 0 {
                            let _ = driver.write_silence_ms(settle_ms, &abort);
                            settle_deadline = Some(Instant::now() + Duration::from_millis(settle_ms));
                        } else {
                            settle_deadline = None;
                        }
                        last_activity = Some(Instant::now());
                        last_written_had_cue = false;
                        last_written_had_idle_cue = false;
                    }
                    EngineStartResult::AlreadyRunning => {
                        last_activity = Some(Instant::now());
                    }
                }
            }
            CueCommand::Play {
                kind,
                generation: cmd_gen,
                idle_only_epoch,
            } => {
                if cmd_gen != generation.load(Ordering::Acquire) {
                    continue;
                }
                if let Some(expected_epoch) = idle_only_epoch {
                    if capture_active.load(Ordering::Acquire)
                        || capture_epoch.load(Ordering::Acquire) != expected_epoch
                    {
                        continue;
                    }
                }
                let Some((enabled, volume, settle_ms)) = snapshot_cue_config(&config) else {
                    continue;
                };
                if !enabled || !volume.is_finite() || volume <= 0.001 {
                    continue;
                }
                let abort = || {
                    shutdown_flag.load(Ordering::Acquire)
                        || generation.load(Ordering::Acquire) != cmd_gen
                        || idle_only_epoch.is_some_and(|expected_epoch| {
                            capture_active.load(Ordering::Acquire)
                                || capture_epoch.load(Ordering::Acquire) != expected_epoch
                        })
                };
                if !play_with_recovery(
                    driver,
                    kind,
                    volume,
                    settle_ms,
                    &mut settle_deadline,
                    &mut last_written_had_cue,
                    &mut sample_cache,
                    &abort,
                ) {
                    let cancelled_by_gen =
                        generation.load(Ordering::Acquire) != cmd_gen && driver.has_pending_audio();
                    let cancelled_by_capture = idle_only_epoch.is_some_and(|expected_epoch| {
                        capture_active.load(Ordering::Acquire)
                            || capture_epoch.load(Ordering::Acquire) != expected_epoch
                    });
                    if cancelled_by_gen || cancelled_by_capture {
                        driver.tear_down();
                        settle_deadline = None;
                        last_activity = None;
                        last_written_had_cue = false;
                        last_written_had_idle_cue = false;
                    }
                    continue;
                }
                last_written_had_idle_cue = idle_only_epoch.is_some();
                last_activity = Some(Instant::now());
            }
        }
    }
}

fn snapshot_cue_config(config: &Mutex<CueConfig>) -> Option<(bool, f32, u64)> {
    let cfg = config.lock().ok()?;
    Some((cfg.enabled, cfg.volume, cfg.cold_start_settle_ms))
}

fn play_with_recovery(
    driver: &mut dyn CueOutputDriver,
    kind: AudioCueKind,
    volume: f32,
    settle_ms: u64,
    settle_deadline: &mut Option<Instant>,
    last_written_had_cue: &mut bool,
    sample_cache: &mut HashMap<SampleCacheKey, Arc<[f32]>>,
    abort: &dyn Fn() -> bool,
) -> bool {
    for attempt in 0..2 {
        if abort() {
            return false;
        }
        match driver.ensure_running() {
            EngineStartResult::Failed => {
                driver.tear_down();
                *settle_deadline = None;
                *last_written_had_cue = false;
                return false;
            }
            EngineStartResult::JustStarted => {
                *last_written_had_cue = false;
                if settle_ms > 0 {
                    if driver.write_silence_ms(settle_ms, abort).is_err() {
                        driver.tear_down();
                        *settle_deadline = None;
                        continue;
                    }
                    if driver.needs_wallclock_settle() {
                        wait_interruptible(Duration::from_millis(settle_ms), abort);
                    }
                }
                *settle_deadline = None;
            }
            EngineStartResult::AlreadyRunning => {
                if let Some(deadline) = settle_deadline.take() {
                    if driver.needs_wallclock_settle() {
                        let rem = deadline.saturating_duration_since(Instant::now());
                        if !rem.is_zero() {
                            wait_interruptible(rem, abort);
                        }
                    }
                }
            }
        }

        if abort() {
            return false;
        }
        if *last_written_had_cue && driver.write_silence_ms(INTER_CUE_GAP_MS, abort).is_err() {
            driver.tear_down();
            *settle_deadline = None;
            *last_written_had_cue = false;
            continue;
        }

        let rate = driver.sample_rate().max(8_000);
        let cache_key = (kind, rate, volume.clamp(0.0, 1.0).to_bits());
        let samples = if let Some(cached) = sample_cache.get(&cache_key) {
            Arc::clone(cached)
        } else {
            if sample_cache.len() >= MAX_CACHED_CUE_BUFFERS {
                sample_cache.clear();
            }
            let resolved: Arc<[f32]> = Arc::from(resolve_cue_samples(kind, rate, volume));
            sample_cache.insert(cache_key, Arc::clone(&resolved));
            resolved
        };
        if samples.is_empty() {
            return true;
        }
        match driver.play_samples(&samples, abort) {
            Ok(()) => {
                *last_written_had_cue = true;
                return true;
            }
            Err(err) => {
                debug!(?kind, attempt, error = %err, "Audio cue playback failed; resetting stream");
                driver.tear_down();
                *settle_deadline = None;
                *last_written_had_cue = false;
            }
        }
    }
    false
}

fn wait_interruptible(duration: Duration, abort: &dyn Fn() -> bool) {
    let deadline = Instant::now() + duration;
    while !abort() {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            break;
        }
        thread::sleep(rem.min(Duration::from_millis(5)));
    }
}

const CUE_START_WAV: &[u8] = include_bytes!("../../../Sources/Resonant/Sounds/cue_start.wav");
const CUE_STOP_WAV: &[u8] = include_bytes!("../../../Sources/Resonant/Sounds/cue_stop.wav");
const CUE_PASTE_WAV: &[u8] = include_bytes!("../../../Sources/Resonant/Sounds/cue_paste.wav");
const CUE_ERROR_WAV: &[u8] = include_bytes!("../../../Sources/Resonant/Sounds/cue_error.wav");
const CUE_LOCK_WAV: &[u8] = include_bytes!("../../../Sources/Resonant/Sounds/cue_lock.wav");
const CUE_COMMAND_START_WAV: &[u8] =
    include_bytes!("../../../Sources/Resonant/Sounds/cue_command_start.wav");
const CUE_MEMO_START_WAV: &[u8] =
    include_bytes!("../../../Sources/Resonant/Sounds/cue_memo_start.wav");
const CUE_MEMO_STOP_WAV: &[u8] =
    include_bytes!("../../../Sources/Resonant/Sounds/cue_memo_stop.wav");

/// Returns the bundled WAV asset bytes for `kind`, matching Mac `bundledResourceName(for:)`.
pub fn bundled_wav_bytes(kind: AudioCueKind) -> Option<&'static [u8]> {
    match kind {
        AudioCueKind::Start => Some(CUE_START_WAV),
        AudioCueKind::Stop => Some(CUE_STOP_WAV),
        AudioCueKind::Success => Some(CUE_PASTE_WAV),
        AudioCueKind::Error => Some(CUE_ERROR_WAV),
        AudioCueKind::Lock => Some(CUE_LOCK_WAV),
        AudioCueKind::CommandStart => Some(CUE_COMMAND_START_WAV),
        AudioCueKind::MemoStart => Some(CUE_MEMO_START_WAV),
        AudioCueKind::MemoStop => Some(CUE_MEMO_STOP_WAV),
        AudioCueKind::Warning
        | AudioCueKind::AgentStart
        | AudioCueKind::AgentSuccess
        | AudioCueKind::AgentFailure => None,
    }
}

/// Decodes a WAV asset into mono `f32` samples at `target_sample_rate` with `volume` and a
/// protective 2 ms cosine tail fade, matching Mac `AudioCuePlayer.loadBundledBuffer`.
pub fn decode_wav_cue_samples(
    wav_bytes: &[u8],
    target_sample_rate: u32,
    volume: f32,
) -> Option<Vec<f32>> {
    if !volume.is_finite() || target_sample_rate == 0 {
        return None;
    }
    let vol = volume.clamp(0.0, 1.0);
    let reader = hound::WavReader::new(Cursor::new(wav_bytes)).ok()?;
    let spec = reader.spec();
    let channels = spec.channels as usize;
    if channels == 0 || spec.sample_rate == 0 {
        return None;
    }

    let raw: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => {
            if spec.bits_per_sample != 32 {
                return None;
            }
            let mut buf = Vec::new();
            for s in reader.into_samples::<f32>() {
                let sample = s.ok()?;
                if !sample.is_finite() {
                    return None;
                }
                buf.push(sample);
            }
            buf
        }
        hound::SampleFormat::Int => {
            if !(1..=32).contains(&spec.bits_per_sample) {
                return None;
            }
            let scale = 1.0_f64 / (1_u64 << (spec.bits_per_sample - 1)) as f64;
            let mut buf = Vec::new();
            for s in reader.into_samples::<i32>() {
                let sample = s.ok()?;
                buf.push((sample as f64 * scale).clamp(-1.0, 1.0) as f32);
            }
            buf
        }
    };

    if raw.is_empty() || raw.len() % channels != 0 {
        return None;
    }

    let mono: Vec<f32> = if channels == 1 {
        raw
    } else {
        raw.chunks_exact(channels)
            .map(|frame| {
                let sum: f64 = frame.iter().map(|&s| s as f64).sum();
                (sum / channels as f64) as f32
            })
            .collect()
    };

    let mut resampled: Vec<f32> = if spec.sample_rate == target_sample_rate {
        mono
    } else {
        let out_len = ((mono.len() as f64) * (target_sample_rate as f64)
            / (spec.sample_rate as f64))
            .round()
            .max(1.0) as usize;
        let step = spec.sample_rate as f64 / target_sample_rate as f64;
        let last_idx = mono.len() - 1;
        (0..out_len)
            .map(|i| {
                let pos = i as f64 * step;
                let idx0 = (pos.floor() as usize).min(last_idx);
                let idx1 = (idx0 + 1).min(last_idx);
                let frac = (pos - pos.floor()) as f32;
                mono[idx0] * (1.0 - frac) + mono[idx1] * frac
            })
            .collect()
    };

    let frame_count = resampled.len();
    if frame_count == 0 {
        return None;
    }
    let fade_frames = ((target_sample_rate as f64) * 0.002)
        .round()
        .max(1.0) as usize;
    let fade_frames = fade_frames.min(frame_count);
    let fade_start = frame_count - fade_frames;

    for (i, sample) in resampled.iter_mut().enumerate() {
        if !sample.is_finite() {
            return None;
        }
        let mut scaled = (*sample * vol).clamp(-1.0, 1.0);
        if i >= fade_start {
            let fade_gain = if i == frame_count - 1 || fade_frames <= 1 {
                0.0
            } else {
                let progress = (i - fade_start) as f64 / (fade_frames - 1) as f64;
                (0.5 * (1.0 + (PI * progress).cos())) as f32
            };
            scaled *= fade_gain;
        }
        *sample = scaled;
    }

    Some(resampled)
}

/// Resolves mono `f32` cue samples from bundled WAV assets, falling back to procedural synthesis.
pub fn resolve_cue_samples(kind: AudioCueKind, sample_rate: u32, volume: f32) -> Vec<f32> {
    if !volume.is_finite() {
        return Vec::new();
    }
    let vol = volume.clamp(0.0, 1.0);
    if vol <= 0.001 {
        return Vec::new();
    }
    let sr = sample_rate.max(8_000);
    if let Some(wav_bytes) = bundled_wav_bytes(kind) {
        if let Some(decoded) = decode_wav_cue_samples(wav_bytes, sr, vol) {
            return decoded;
        }
    }
    synthesize_cue_samples(kind, sr, vol)
}

/// Synthesizes mono `f32` audio cue waveforms matching Mac `AudioCuePlayer`.
pub fn synthesize_cue_samples(kind: AudioCueKind, sample_rate: u32, volume: f32) -> Vec<f32> {
    if !volume.is_finite() {
        return Vec::new();
    }
    let vol = volume.clamp(0.0, 1.0);
    if vol <= 0.001 {
        return Vec::new();
    }
    let sr = sample_rate.max(8_000) as f64;
    match kind {
        AudioCueKind::Start => make_click(sr, vol, 420.0, 58, 0.55),
        AudioCueKind::Stop => make_click(sr, vol, 320.0, 64, 0.65),
        AudioCueKind::Lock => make_chord(sr, vol, &[523.0, 659.0, 784.0], 110),
        AudioCueKind::Success => make_click(sr, vol, 480.0, 55, 0.60),
        AudioCueKind::Warning => make_chord(sr, vol, &[440.0, 523.0], 120),
        AudioCueKind::Error => make_click(sr, vol, 180.0, 80, 0.4),
        AudioCueKind::CommandStart => make_chord(sr, vol, &[494.0, 740.0], 110),
        AudioCueKind::MemoStart => make_click(sr, vol, 360.0, 75, 0.45),
        AudioCueKind::MemoStop => make_chord(sr, vol, &[392.0, 294.0], 95),
        AudioCueKind::AgentStart => make_agent_gesture(sr, vol, &[294.0, 587.0, 1175.0], 150, true, 0.9),
        AudioCueKind::AgentSuccess => {
            make_agent_gesture(sr, vol, &[440.0, 660.0, 880.0, 1320.0], 190, true, 1.0)
        }
        AudioCueKind::AgentFailure => {
            make_agent_gesture(sr, vol, &[392.0, 294.0, 196.0], 170, false, 0.38)
        }
    }
}

fn make_click(
    sample_rate: f64,
    volume: f32,
    frequency: f64,
    duration_ms: u32,
    decay: f64,
) -> Vec<f32> {
    let frame_count = (sample_rate * duration_ms as f64 / 1000.0) as usize;
    if frame_count == 0 {
        return Vec::new();
    }
    let duration = (duration_ms as f64 / 1000.0).max(0.001);
    let mut out = Vec::with_capacity(frame_count);
    for i in 0..frame_count {
        let t = i as f64 / sample_rate;
        let x = (t / duration).clamp(0.0, 1.0);
        let attack = 1.0 - (-x * 42.0).exp();
        let release = (1.0 - x).max(0.0).powf(1.6);
        let env = attack * release * (-t * decay * 8.0).exp();
        let osc = (2.0 * PI * frequency * t).sin();
        out.push((osc * env * 0.28) as f32 * volume);
    }
    out
}

fn make_chord(sample_rate: f64, volume: f32, frequencies: &[f64], duration_ms: u32) -> Vec<f32> {
    let frame_count = (sample_rate * duration_ms as f64 / 1000.0) as usize;
    if frame_count == 0 || frequencies.is_empty() {
        return Vec::new();
    }
    let duration = duration_ms as f64 / 1000.0;
    let inv_count = 1.0 / frequencies.len() as f64;
    let mut out = Vec::with_capacity(frame_count);
    for i in 0..frame_count {
        let t = i as f64 / sample_rate;
        // 15ms tail fade-out prevents an audible click at buffer end.
        let fade_out = ((duration - t) / 0.015).clamp(0.0, 1.0);
        let env = (-t * 12.0).exp() * (1.0 - (-t * 80.0).exp()) * fade_out;
        let mut sample = 0.0;
        for (idx, &freq) in frequencies.iter().enumerate() {
            let stagger = idx as f64 * 0.02;
            let local_t = (t - stagger).max(0.0);
            sample += (2.0 * PI * freq * local_t).sin();
        }
        out.push((sample * inv_count * env) as f32 * volume);
    }
    out
}

fn make_agent_gesture(
    sample_rate: f64,
    volume: f32,
    frequencies: &[f64],
    duration_ms: u32,
    rises: bool,
    shimmer: f64,
) -> Vec<f32> {
    let frame_count = (sample_rate * duration_ms as f64 / 1000.0) as usize;
    if frame_count == 0 || frequencies.is_empty() {
        return Vec::new();
    }
    let duration = (duration_ms as f64 / 1000.0).max(0.001);
    let inv_count = 1.0 / frequencies.len().max(1) as f64;
    let mut out = Vec::with_capacity(frame_count);
    for i in 0..frame_count {
        let t = i as f64 / sample_rate;
        let x = (t / duration).clamp(0.0, 1.0);
        let attack = 1.0 - (-x * 18.0).exp();
        let release = (1.0 - x).max(0.0).powf(1.35);
        let env = attack * release;
        let sweep = if rises {
            0.96 + x * 0.12
        } else {
            1.07 - x * 0.18
        };

        let mut sample = 0.0;
        for (idx, &freq) in frequencies.iter().enumerate() {
            let phase_drift = (2.0 * PI * (4.0 + idx as f64 * 1.7) * t).sin() * 0.35 * shimmer;
            let partial = (2.0 * PI * freq * sweep * t + phase_drift).sin();
            let delayed_x = (x - idx as f64 * 0.04).max(0.0);
            let partial_env = (delayed_x * 12.0).min(1.0);
            sample += partial * partial_env;
        }
        sample *= inv_count;

        let glass_freq = if rises {
            1_480.0 + 420.0 * x
        } else {
            1_280.0 - 380.0 * x
        };
        let glass = (2.0 * PI * glass_freq * t).sin() * (-x * 5.4).exp() * 0.18 * shimmer;
        let soft_noise = (2.0 * PI * 73.0 * t).sin() * (2.0 * PI * 131.0 * t).sin() * 0.018 * shimmer;
        let mixed = (sample * 0.72 + glass + soft_noise) * env;
        out.push(mixed.clamp(-0.95, 0.95) as f32 * volume);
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

struct ActiveWasapiRender {
    endpoint_id: Option<String>,
    client: AudioClient,
    render: AudioRenderClient,
    mix_format: WaveFormat,
    sample_rate: u32,
    frame_bytes: usize,
    buffer_frames: usize,
    started: bool,
    drain_until: Instant,
}

#[derive(Default)]
struct WasapiCueDriver {
    active: Option<ActiveWasapiRender>,
    last_endpoint_check: Option<Instant>,
}

impl WasapiCueDriver {
    fn open_default_render() -> Result<ActiveWasapiRender> {
        let enumerator = DeviceEnumerator::new().map_err(|e| anyhow!("WASAPI enumerator: {e}"))?;
        let device = enumerator
            .get_default_device(Direction::Render)
            .map_err(|e| anyhow!("No default render device: {e}"))?;
        let endpoint_id = device.get_id().ok();
        let mut client = device
            .get_iaudioclient()
            .map_err(|e| anyhow!("Activate render client: {e}"))?;
        let mix_format = client
            .get_mixformat()
            .map_err(|e| anyhow!("Get render mix format: {e}"))?;
        let sample_rate = mix_format.get_samplespersec().max(8_000);
        let frame_bytes = mix_format.get_blockalign().max(1) as usize;

        client
            .initialize_client(
                &mix_format,
                Direction::Render,
                StreamMode::PollingShared {
                    autoconvert: false,
                    buffer_duration_hns: 3_000_000,
                },
                None,
            )
            .map_err(|e| anyhow!("Init render client: {e}"))?;

        let render = client
            .get_audiorenderclient()
            .map_err(|e| anyhow!("Get IAudioRenderClient: {e}"))?;
        let buffer_frames = client.get_buffer_size().unwrap_or(sample_rate / 3) as usize;
        Ok(ActiveWasapiRender {
            endpoint_id,
            client,
            render,
            mix_format,
            sample_rate,
            frame_bytes,
            buffer_frames: buffer_frames.max(1),
            started: false,
            drain_until: Instant::now(),
        })
    }

    fn write_encoded(
        active: &mut ActiveWasapiRender,
        encoded: &[u8],
        abort: &dyn Fn() -> bool,
    ) -> Result<()> {
        let total_frames = encoded.len() / active.frame_bytes;
        if total_frames == 0 {
            return Ok(());
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut offset_frames = 0usize;
        while offset_frames < total_frames {
            if abort() || Instant::now() > deadline {
                return Err(anyhow!("Audio cue write aborted or timed out"));
            }
            let avail = if !active.started {
                active.buffer_frames
            } else {
                active
                    .client
                    .get_available_space_in_frames()
                    .map_err(|e| anyhow!("WASAPI available space: {e}"))? as usize
            };
            if avail > 0 {
                let to_write = (total_frames - offset_frames).min(avail);
                let byte_start = offset_frames * active.frame_bytes;
                let byte_end = (offset_frames + to_write) * active.frame_bytes;
                active
                    .render
                    .write_to_device(&encoded[byte_start..byte_end], None)
                    .map_err(|e| anyhow!("Write cue audio: {e}"))?;
                offset_frames += to_write;
                if !active.started {
                    active
                        .client
                        .start_stream()
                        .map_err(|e| anyhow!("Start cue stream: {e}"))?;
                    active.started = true;
                }
            } else {
                thread::sleep(Duration::from_millis(4));
            }
        }
        let play_dur = Duration::from_secs_f64(total_frames as f64 / active.sample_rate as f64);
        active.drain_until = active.drain_until.max(Instant::now()) + play_dur;
        Ok(())
    }
}

impl CueOutputDriver for WasapiCueDriver {
    fn sample_rate(&self) -> u32 {
        self.active
            .as_ref()
            .map(|a| a.sample_rate)
            .unwrap_or(48_000)
    }

    fn is_running(&self) -> bool {
        self.active.is_some()
    }

    fn ensure_running(&mut self) -> EngineStartResult {
        if let Some(ref a) = self.active {
            let should_check = self
                .last_endpoint_check
                .is_none_or(|t| t.elapsed() >= Duration::from_millis(250));
            if should_check {
                self.last_endpoint_check = Some(Instant::now());
                let current_id = current_default_render_device_id();
                if current_id.is_some() && a.endpoint_id.is_some() && current_id != a.endpoint_id {
                    self.tear_down();
                } else {
                    return EngineStartResult::AlreadyRunning;
                }
            } else {
                return EngineStartResult::AlreadyRunning;
            }
        }

        match Self::open_default_render() {
            Ok(active) => {
                self.last_endpoint_check = Some(Instant::now());
                self.active = Some(active);
                EngineStartResult::JustStarted
            }
            Err(err) => {
                debug!(error = %err, "Failed to open WASAPI cue render device");
                EngineStartResult::Failed
            }
        }
    }

    fn write_silence_ms(&mut self, duration_ms: u64, abort: &dyn Fn() -> bool) -> Result<()> {
        let Some(ref mut active) = self.active else {
            return Err(anyhow!("No active WASAPI render stream"));
        };
        let frames = ((active.sample_rate as u64 * duration_ms) / 1000) as usize;
        if frames == 0 {
            return Ok(());
        }
        let silence = vec![0u8; frames * active.frame_bytes];
        Self::write_encoded(active, &silence, abort)
    }

    fn play_samples(&mut self, samples: &[f32], abort: &dyn Fn() -> bool) -> Result<()> {
        let Some(ref mut active) = self.active else {
            return Err(anyhow!("No active WASAPI render stream"));
        };
        let encoded = encode_mono_f32_for_wasapi(samples, &active.mix_format);
        Self::write_encoded(active, &encoded, abort)
    }

    fn flush_tail(&mut self, abort: &dyn Fn() -> bool) {
        let Some(ref active) = self.active else {
            return;
        };
        let deadline = active.drain_until + Duration::from_millis(35);
        while !abort() {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                break;
            }
            thread::sleep(rem.min(Duration::from_millis(8)));
        }
    }

    fn has_pending_audio(&self) -> bool {
        self.active
            .as_ref()
            .is_some_and(|a| a.started && Instant::now() < a.drain_until + Duration::from_millis(35))
    }

    fn tear_down(&mut self) {
        if let Some(active) = self.active.take() {
            if active.started {
                let _ = active.client.stop_stream();
            }
        }
    }
}

fn current_default_render_device_id() -> Option<String> {
    let enumerator = DeviceEnumerator::new().ok()?;
    let device = enumerator.get_default_device(Direction::Render).ok()?;
    device.get_id().ok()
}

fn shared_cue_player() -> &'static AudioCuePlayer {
    static SHARED: OnceLock<AudioCuePlayer> = OnceLock::new();
    SHARED.get_or_init(AudioCuePlayer::default)
}

/// Compatibility helper playing a cue through the shared `AudioCuePlayer`.
/// Never blocks the calling thread and gracefully no-ops when disabled or headless.
pub fn play_cue(kind: AudioCueKind, sounds_enabled: bool, sounds_volume: f32) {
    let player = shared_cue_player();
    player.set_enabled_and_volume(sounds_enabled, sounds_volume);
    player.play(kind);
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
    use std::collections::VecDeque;

    #[derive(Debug, Clone, PartialEq, Eq)]
    enum MockDriverEvent {
        EnsureRunning(EngineStartResult),
        SilenceMs(u64),
        PlaySamples(usize),
        FlushTail,
        TearDown,
    }

    #[derive(Default)]
    struct MockDriverState {
        running: bool,
        pending_audio: bool,
        ensure_results: VecDeque<EngineStartResult>,
        play_results: VecDeque<Result<()>>,
        events: Vec<MockDriverEvent>,
        played_sample_lengths: Vec<usize>,
        play_delay: Duration,
        play_started_tx: Option<mpsc::Sender<()>>,
        play_gate_rx: Option<mpsc::Receiver<()>>,
    }

    struct MockCueDriver {
        state: Arc<Mutex<MockDriverState>>,
    }

    impl CueOutputDriver for MockCueDriver {
        fn sample_rate(&self) -> u32 {
            48_000
        }

        fn is_running(&self) -> bool {
            self.state.lock().map(|s| s.running).unwrap_or(false)
        }

        fn needs_wallclock_settle(&self) -> bool {
            false
        }

        fn ensure_running(&mut self) -> EngineStartResult {
            let mut s = self.state.lock().unwrap();
            let res = s.ensure_results.pop_front().unwrap_or(if s.running {
                EngineStartResult::AlreadyRunning
            } else {
                EngineStartResult::JustStarted
            });
            match res {
                EngineStartResult::AlreadyRunning | EngineStartResult::JustStarted => {
                    s.running = true;
                }
                EngineStartResult::Failed => {
                    s.running = false;
                }
            }
            s.events.push(MockDriverEvent::EnsureRunning(res));
            res
        }

        fn write_silence_ms(&mut self, duration_ms: u64, _abort: &dyn Fn() -> bool) -> Result<()> {
            let mut s = self.state.lock().unwrap();
            s.events.push(MockDriverEvent::SilenceMs(duration_ms));
            Ok(())
        }

        fn play_samples(&mut self, samples: &[f32], _abort: &dyn Fn() -> bool) -> Result<()> {
            let (delay, started_tx, gate_rx) = {
                let mut s = self.state.lock().unwrap();
                if let Some(res) = s.play_results.pop_front() {
                    if let Err(err) = res {
                        return Err(err);
                    }
                }
                s.events.push(MockDriverEvent::PlaySamples(samples.len()));
                s.played_sample_lengths.push(samples.len());
                (s.play_delay, s.play_started_tx.take(), s.play_gate_rx.take())
            };
            if let Some(tx) = started_tx {
                let _ = tx.send(());
            }
            if let Some(rx) = gate_rx {
                let _ = rx.recv_timeout(Duration::from_secs(2));
            }
            if !delay.is_zero() {
                thread::sleep(delay);
            }
            Ok(())
        }

        fn flush_tail(&mut self, _abort: &dyn Fn() -> bool) {
            let mut s = self.state.lock().unwrap();
            s.pending_audio = false;
            s.events.push(MockDriverEvent::FlushTail);
        }

        fn has_pending_audio(&self) -> bool {
            self.state.lock().map(|s| s.pending_audio).unwrap_or(false)
        }

        fn tear_down(&mut self) {
            let mut s = self.state.lock().unwrap();
            s.running = false;
            s.pending_audio = false;
            s.events.push(MockDriverEvent::TearDown);
        }
    }

    #[test]
    fn cue_synthesis_produces_bounded_nonzero_waveforms() {
        let all_kinds = [
            AudioCueKind::Start,
            AudioCueKind::Stop,
            AudioCueKind::Lock,
            AudioCueKind::Success,
            AudioCueKind::Warning,
            AudioCueKind::Error,
            AudioCueKind::CommandStart,
            AudioCueKind::MemoStart,
            AudioCueKind::MemoStop,
            AudioCueKind::AgentStart,
            AudioCueKind::AgentSuccess,
            AudioCueKind::AgentFailure,
        ];
        for kind in all_kinds {
            let samples = synthesize_cue_samples(kind, 48_000, 0.7);
            assert!(!samples.is_empty(), "{kind:?} should synthesize samples");
            let max_amp = samples.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
            assert!(
                max_amp > 0.05 && max_amp <= 1.0,
                "{kind:?} max_amp={max_amp}"
            );
            // Tail sample should decay cleanly near zero without a hard cut click.
            assert!(
                samples.last().copied().unwrap_or(1.0).abs() < 0.05,
                "{kind:?} tail should taper near zero"
            );
        }
        assert!(synthesize_cue_samples(AudioCueKind::Start, 48_000, 0.0).is_empty());
        assert!(synthesize_cue_samples(AudioCueKind::Success, 48_000, f32::NAN).is_empty());
    }

    #[test]
    fn all_eight_bundled_wavs_decode_cleanly_at_44100_and_48000_hz() {
        let bundled_kinds = [
            (AudioCueKind::Start, 0.085),
            (AudioCueKind::Stop, 0.065),
            (AudioCueKind::Success, 0.065),
            (AudioCueKind::Error, 0.440),
            (AudioCueKind::Lock, 0.140),
            (AudioCueKind::CommandStart, 0.150),
            (AudioCueKind::MemoStart, 0.190),
            (AudioCueKind::MemoStop, 0.105),
        ];
        for synth_kind in [
            AudioCueKind::Warning,
            AudioCueKind::AgentStart,
            AudioCueKind::AgentSuccess,
            AudioCueKind::AgentFailure,
        ] {
            assert!(
                bundled_wav_bytes(synth_kind).is_none(),
                "{synth_kind:?} must remain synthesized"
            );
        }

        for sample_rate in [44_100_u32, 48_000_u32] {
            for &(kind, expected_secs) in &bundled_kinds {
                let bytes = bundled_wav_bytes(kind).expect("bundled WAV bytes");
                let full = decode_wav_cue_samples(bytes, sample_rate, 1.0)
                    .expect("decode at volume 1.0");
                let half = decode_wav_cue_samples(bytes, sample_rate, 0.5)
                    .expect("decode at volume 0.5");
                let zero = decode_wav_cue_samples(bytes, sample_rate, 0.0)
                    .expect("decode at volume 0.0");

                assert!(!full.is_empty(), "{kind:?} @ {sample_rate} non-empty");
                assert_eq!(full.len(), half.len(), "{kind:?} @ {sample_rate} len matches");
                assert_eq!(full.len(), zero.len(), "{kind:?} @ {sample_rate} zero len matches");

                let actual_secs = full.len() as f64 / sample_rate as f64;
                assert!(
                    (actual_secs - expected_secs).abs() <= 0.015,
                    "{kind:?} @ {sample_rate}: actual={actual_secs}, expected={expected_secs}"
                );
                assert!(
                    full.iter().all(|s| s.is_finite() && *s >= -1.0 && *s <= 1.0),
                    "{kind:?} @ {sample_rate} finite and bounded"
                );
                let full_peak = full.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
                let half_peak = half.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
                let zero_peak = zero.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
                assert!(full_peak > 0.10 && full_peak <= 1.0, "{kind:?} peak={full_peak}");
                assert!(
                    (half_peak - full_peak * 0.5).abs() <= 0.002,
                    "{kind:?} @ {sample_rate} half scaling: {half_peak} vs {}",
                    full_peak * 0.5
                );
                assert!(zero_peak <= 1e-6, "{kind:?} @ {sample_rate} zero volume silent");
                assert!(
                    full.last().copied().unwrap_or(1.0).abs() <= 1e-6,
                    "{kind:?} @ {sample_rate} 2ms cosine tail ends at 0"
                );
                assert_eq!(resolve_cue_samples(kind, sample_rate, 0.7), decode_wav_cue_samples(bytes, sample_rate, 0.7).unwrap());
            }
        }
    }

    #[test]
    fn corrupt_wav_falls_back_to_synthesis_and_stereo_downmixes_to_mono() {
        assert!(decode_wav_cue_samples(b"not-a-valid-wav", 48_000, 0.8).is_none());
        assert!(decode_wav_cue_samples(CUE_START_WAV, 48_000, f32::NAN).is_none());
        assert!(decode_wav_cue_samples(CUE_START_WAV, 0, 0.8).is_none());

        // Construct an in-memory 2-channel 44.1 kHz WAV and verify downmix + resample to 48 kHz.
        let mut cursor = Cursor::new(Vec::new());
        {
            let spec = hound::WavSpec {
                channels: 2,
                sample_rate: 44_100,
                bits_per_sample: 16,
                sample_format: hound::SampleFormat::Int,
            };
            let mut writer = hound::WavWriter::new(&mut cursor, spec).unwrap();
            for _ in 0..441 {
                writer.write_sample(16_384_i16).unwrap(); // L = +0.5
                writer.write_sample(0_i16).unwrap(); // R = 0.0 -> mono = 0.25
            }
            writer.finalize().unwrap();
        }
        let stereo_bytes = cursor.into_inner();
        let downmixed = decode_wav_cue_samples(&stereo_bytes, 48_000, 1.0).unwrap();
        assert_eq!(downmixed.len(), 480);
        assert!((downmixed[10] - 0.25).abs() < 0.01, "got {}", downmixed[10]);
        assert!(downmixed.last().copied().unwrap_or(1.0).abs() <= 1e-6);
    }

    #[test]
    fn cold_start_settle_precedes_first_cue_and_rapid_cues_play_without_loss() {
        let state = Arc::new(Mutex::new(MockDriverState::default()));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.65, 35, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        let dispatched = Arc::new(Mutex::new(Vec::new()));
        let dispatched_cb = Arc::clone(&dispatched);
        player.set_on_cue_dispatched(Some(Arc::new(move |kind, vol| {
            dispatched_cb.lock().unwrap().push((kind, vol));
        })));

        // Rapidly queue 4 cues back-to-back without dropping any.
        let started_at = Instant::now();
        player.play_start();
        player.play_lock();
        player.play_stop();
        player.play_success();
        assert!(
            started_at.elapsed() < Duration::from_millis(50),
            "play_cue must never block caller"
        );

        assert!(player.flush_for_test());
        player.shutdown();

        let hooks = dispatched.lock().unwrap();
        assert_eq!(hooks.len(), 4);
        assert_eq!(hooks[0].0, AudioCueKind::Start);
        assert_eq!(hooks[1].0, AudioCueKind::Lock);
        assert_eq!(hooks[2].0, AudioCueKind::Stop);
        assert_eq!(hooks[3].0, AudioCueKind::Success);

        let guard = state.lock().unwrap();
        // First cue triggered JustStarted + 35ms cold-start settle silence before Start samples.
        assert_eq!(
            guard.events[0],
            MockDriverEvent::EnsureRunning(EngineStartResult::JustStarted)
        );
        assert_eq!(guard.events[1], MockDriverEvent::SilenceMs(35));
        assert_eq!(
            guard.played_sample_lengths,
            vec![
                resolve_cue_samples(AudioCueKind::Start, 48_000, 0.65).len(),
                resolve_cue_samples(AudioCueKind::Lock, 48_000, 0.65).len(),
                resolve_cue_samples(AudioCueKind::Stop, 48_000, 0.65).len(),
                resolve_cue_samples(AudioCueKind::Success, 48_000, 0.65).len(),
            ]
        );
        assert_eq!(guard.events.last(), Some(&MockDriverEvent::TearDown));
    }

    #[test]
    fn play_failure_tears_down_and_recovers_on_retry() {
        let state = Arc::new(Mutex::new(MockDriverState::default()));
        {
            let mut s = state.lock().unwrap();
            s.play_results.push_back(Err(anyhow!("device invalidated")));
            s.play_results.push_back(Ok(()));
        }
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 35, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        player.play_success();
        assert!(player.flush_for_test());
        player.shutdown();

        let guard = state.lock().unwrap();
        assert_eq!(guard.played_sample_lengths.len(), 1);
        assert!(guard.events.contains(&MockDriverEvent::TearDown));
        assert_eq!(
            guard
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::EnsureRunning(EngineStartResult::JustStarted)))
                .count(),
            2
        );
    }

    #[test]
    fn prewarm_and_disable_manage_stream_lifecycle_without_blocking() {
        let state = Arc::new(Mutex::new(MockDriverState {
            play_delay: Duration::from_millis(15),
            ..Default::default()
        }));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 35, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        player.prewarm();
        assert!(player.flush_for_test());
        player.play_warning();
        assert!(player.flush_for_test());

        {
            let s = state.lock().unwrap();
            // Prewarm started once + settled once; subsequent Warning hit AlreadyRunning with no extra JustStarted.
            assert_eq!(
                s.events
                    .iter()
                    .filter(|e| matches!(e, MockDriverEvent::EnsureRunning(EngineStartResult::JustStarted)))
                    .count(),
                1
            );
            assert!(s
                .events
                .contains(&MockDriverEvent::EnsureRunning(EngineStartResult::AlreadyRunning)));
            assert_eq!(s.played_sample_lengths.len(), 1);
        }

        // Disabling sounds tears down the driver and ignores further cues.
        player.set_enabled_and_volume(false, 0.6);
        assert!(player.flush_for_test());
        player.play_start();
        assert!(player.flush_for_test());
        player.shutdown();

        let s = state.lock().unwrap();
        assert_eq!(s.played_sample_lengths.len(), 1);
    }

    #[test]
    fn queued_idle_cue_is_skipped_once_capture_starts() {
        let state = Arc::new(Mutex::new(MockDriverState {
            play_delay: Duration::from_millis(80),
            ..Default::default()
        }));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 0, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        // Keep worker busy rendering Stop, queue an idle Success behind it, then start capture
        // before Success runs so the stale epoch skips Success both now and after capture ends.
        player.play_stop();
        player.play_when_idle(AudioCueKind::Success);
        thread::sleep(Duration::from_millis(10));
        player.set_capture_active(true);
        assert!(player.flush_for_test());
        player.set_capture_active(false);
        assert!(player.flush_for_test());
        player.shutdown();

        let s = state.lock().unwrap();
        assert_eq!(
            s.played_sample_lengths,
            vec![resolve_cue_samples(AudioCueKind::Stop, 48_000, 0.6).len()]
        );
    }

    #[test]
    fn capture_start_cancels_buffered_idle_cue_without_tearing_down_clean_prewarm() {
        let state = Arc::new(Mutex::new(MockDriverState::default()));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 0, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        // Clean prewarm with no idle cue buffered stays warm when capture starts.
        player.prewarm();
        assert!(player.flush_for_test());
        player.set_capture_active(true);
        assert!(player.flush_for_test());
        assert_eq!(
            state
                .lock()
                .unwrap()
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::TearDown))
                .count(),
            0
        );
        player.set_capture_active(false);

        // An idle cue whose audio has already drained (`pending_audio == false`) also preserves
        // the warm stream when capture starts rather than unnecessarily resetting WASAPI.
        player.play_when_idle(AudioCueKind::Success);
        assert!(player.flush_for_test());
        player.set_capture_active(true);
        assert!(player.flush_for_test());
        assert_eq!(
            state
                .lock()
                .unwrap()
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::TearDown))
                .count(),
            0
        );
        player.set_capture_active(false);

        // When an idle cue still has buffered audio draining in the driver, starting capture
        // tears down the stream to silence the buffered tail before recording begins.
        state.lock().unwrap().pending_audio = true;
        player.play_when_idle(AudioCueKind::Success);
        assert!(player.flush_for_test());
        player.set_capture_active(true);
        assert!(player.flush_for_test());
        assert_eq!(
            state
                .lock()
                .unwrap()
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::TearDown))
                .count(),
            1
        );
        player.shutdown();
    }

    #[test]
    fn cancel_pending_drops_queued_cues_and_allows_subsequent_cue() {
        let (started_tx, started_rx) = mpsc::channel();
        let (gate_tx, gate_rx) = mpsc::channel();
        let state = Arc::new(Mutex::new(MockDriverState {
            play_started_tx: Some(started_tx),
            play_gate_rx: Some(gate_rx),
            ..Default::default()
        }));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 0, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        player.play_start();
        // Wait until Start is actively playing in MockCueDriver before queueing Lock and cancelling.
        assert!(started_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        player.play_lock();
        player.cancel_pending();
        player.play_stop();
        let _ = gate_tx.send(());
        assert!(player.flush_for_test());
        player.shutdown();

        let s = state.lock().unwrap();
        assert_eq!(
            s.played_sample_lengths,
            vec![
                resolve_cue_samples(AudioCueKind::Start, 48_000, 0.6).len(),
                resolve_cue_samples(AudioCueKind::Stop, 48_000, 0.6).len(),
            ]
        );
    }

    #[test]
    fn cancel_pending_tears_down_buffered_cue_without_tearing_down_clean_prewarm() {
        let state = Arc::new(Mutex::new(MockDriverState::default()));
        let factory_state = Arc::clone(&state);
        let player = AudioCuePlayer::with_driver_factory(true, 0.6, 0, move || {
            Box::new(MockCueDriver {
                state: Arc::clone(&factory_state),
            })
        });

        player.prewarm();
        assert!(player.flush_for_test());
        player.cancel_pending();
        assert!(player.flush_for_test());
        assert_eq!(
            state
                .lock()
                .unwrap()
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::TearDown))
                .count(),
            0
        );

        state.lock().unwrap().pending_audio = true;
        player.play_start();
        assert!(player.flush_for_test());
        player.cancel_pending();
        assert!(player.flush_for_test());
        assert_eq!(
            state
                .lock()
                .unwrap()
                .events
                .iter()
                .filter(|e| matches!(e, MockDriverEvent::TearDown))
                .count(),
            1
        );
        player.shutdown();
    }
}
