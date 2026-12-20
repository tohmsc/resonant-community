//! Quiet-speech empty-decode recovery and voiced-window retry, ported 1:1 from macOS
//! `DictationQuietSpeechRecovery` and `DictationVoicedWindowRetry` (#255).

use std::ops::Range;

pub const SAMPLE_RATE: usize = 16_000;
pub const FRAME_SIZE: usize = 320; // 20 ms @ 16 kHz
pub const HOP_SIZE: usize = 160;   // 10 ms @ 16 kHz

/// Minimum clip length eligible for gain-normalized recovery (excludes brief hotkey taps).
pub const MINIMUM_DURATION_SECS: f64 = 0.40;
/// Upper bound matches the 30s in-memory canonical capture cap (480k samples @ 16 kHz).
pub const MAXIMUM_SAMPLE_COUNT: usize = 30 * SAMPLE_RATE;
pub const MAXIMUM_DURATION_SECS: f64 = MAXIMUM_SAMPLE_COUNT as f64 / SAMPLE_RATE as f64;
pub const MINIMUM_SAMPLE_COUNT: usize = (MINIMUM_DURATION_SECS * SAMPLE_RATE as f64) as usize;

/// Below this peak RMS, audio is digital silence or a dead mic.
pub const MINIMUM_PEAK_DB: f32 = -58.0;
/// Above this peak RMS (when true peak is also healthy), speech sits in normal range.
pub const MAXIMUM_QUIET_PEAK_DB: f32 = -22.0;
pub const MAXIMUM_PEAK_DB_HARD_CAP: f32 = -18.0;
pub const NORMAL_TRUE_PEAK_FLOOR: f32 = 0.25;

/// Minimum peak-to-noise-floor headroom proving real speech rather than steady hum.
pub const MINIMUM_SIGNAL_TO_NOISE_DB: f32 = 10.0;
/// Require both total elevated energy (~80 ms) and a contiguous run of elevated frames
/// (~60+ ms) so isolated or separated key clicks never trigger amplification.
pub const MINIMUM_ACTIVE_FRAME_COUNT: usize = 8;
pub const MINIMUM_CONSECUTIVE_ACTIVE_FRAMES: usize = 6;
pub const ACTIVE_FRAME_NOISE_MULTIPLIER: f32 = 2.5;
pub const ACTIVE_FRAME_ABSOLUTE_FLOOR_RMS: f32 = 0.0006;

/// Target peak RMS (~ -16 dB), +24 dB cap, and +3 dB minimum worthwhile boost.
pub const TARGET_PEAK_RMS: f32 = 0.16;
pub const MAXIMUM_GAIN_LINEAR: f32 = 16.0;
pub const MINIMUM_GAIN_LINEAR: f32 = 1.41;

/// Soft limiter parameters: linear below `knee`, C1-smooth `tanh` strictly below 0.90.
pub const SOFT_LIMITER_KNEE: f32 = 0.75;
pub const SOFT_LIMITER_HEADROOM: f32 = 0.15;

/// Voiced-window cropping parameters (short clips < 5s, or longer clips when explicitly retried/boosted).
pub const VOICED_RETRY_MAX_CLIP_SECS: f64 = 5.0;
pub const VOICED_PADDING_SAMPLES: usize = 4_000; // 250 ms @ 16 kHz
pub const MINIMUM_TRIMMED_SAMPLES: usize = 3_200; // 200 ms @ 16 kHz

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpeechSegment {
    pub start_sample: usize,
    pub end_sample: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SignalMetrics {
    pub duration_seconds: f64,
    pub peak_rms: f32,
    pub true_peak: f32,
    pub noise_floor_rms: f32,
    pub active_frame_count: usize,
    pub longest_active_frame_run: usize,
}

impl SignalMetrics {
    pub fn peak_db(&self) -> f32 {
        to_decibels(self.peak_rms)
    }

    pub fn noise_floor_db(&self) -> f32 {
        to_decibels(self.noise_floor_rms)
    }

    pub fn signal_to_noise_db(&self) -> f32 {
        let snr = self.peak_db() - self.noise_floor_db();
        if snr.is_finite() { snr } else { 0.0 }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct NormalizationResult {
    pub samples: Vec<f32>,
    pub gain_linear: f32,
    pub gain_db: f32,
    pub metrics: SignalMetrics,
}

#[derive(Debug, Clone, PartialEq)]
pub struct RecoveryPlan {
    pub samples: Vec<f32>,
    pub gain_linear: f32,
    pub gain_db: f32,
    pub was_trimmed: bool,
    pub preserves_raw_timings: bool,
}

pub fn to_decibels(amplitude: f32) -> f32 {
    if !amplitude.is_finite() || amplitude <= 0.0 {
        return -120.0;
    }
    (20.0 * amplitude.log10()).max(-120.0)
}

pub fn has_supported_sample_count(count: usize) -> bool {
    (MINIMUM_SAMPLE_COUNT..=MAXIMUM_SAMPLE_COUNT).contains(&count)
}

pub fn analyze(samples: &[f32]) -> SignalMetrics {
    if samples.is_empty() {
        return SignalMetrics {
            duration_seconds: 0.0,
            peak_rms: 0.0,
            true_peak: 0.0,
            noise_floor_rms: 0.0,
            active_frame_count: 0,
            longest_active_frame_run: 0,
        };
    }

    let duration_seconds = samples.len() as f64 / SAMPLE_RATE as f64;
    let mut true_peak = 0.0f32;
    for &sample in samples {
        if sample.is_finite() {
            let mag = sample.abs();
            if mag > true_peak {
                true_peak = mag;
            }
        }
    }

    let frames = rms_frames(samples);
    if frames.is_empty() {
        return SignalMetrics {
            duration_seconds,
            peak_rms: 0.0,
            true_peak,
            noise_floor_rms: 0.0,
            active_frame_count: 0,
            longest_active_frame_run: 0,
        };
    }

    let peak_rms = frames.iter().copied().fold(0.0f32, f32::max);
    let mut sorted = frames.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let floor_idx = (((sorted.len() - 1) as f64) * 0.2) as usize;
    let noise_floor_rms = sorted[floor_idx.min(sorted.len() - 1)];
    let active_threshold =
        ACTIVE_FRAME_ABSOLUTE_FLOOR_RMS.max(noise_floor_rms * ACTIVE_FRAME_NOISE_MULTIPLIER);

    let mut active_frame_count = 0usize;
    let mut current_run = 0usize;
    let mut longest_active_frame_run = 0usize;
    for &rms_val in &frames {
        if rms_val >= active_threshold {
            active_frame_count += 1;
            current_run += 1;
            if current_run > longest_active_frame_run {
                longest_active_frame_run = current_run;
            }
        } else {
            current_run = 0;
        }
    }

    SignalMetrics {
        duration_seconds,
        peak_rms,
        true_peak,
        noise_floor_rms,
        active_frame_count,
        longest_active_frame_run,
    }
}

pub fn recommended_gain_linear(metrics: &SignalMetrics) -> Option<f32> {
    let peak_db = metrics.peak_db();
    if metrics.duration_seconds < MINIMUM_DURATION_SECS
        || metrics.duration_seconds > MAXIMUM_DURATION_SECS
        || metrics.peak_rms <= 0.0
        || !peak_db.is_finite()
        || peak_db < MINIMUM_PEAK_DB
        || (peak_db > MAXIMUM_QUIET_PEAK_DB && metrics.true_peak >= NORMAL_TRUE_PEAK_FLOOR)
        || peak_db > MAXIMUM_PEAK_DB_HARD_CAP
        || metrics.signal_to_noise_db() < MINIMUM_SIGNAL_TO_NOISE_DB
        || metrics.active_frame_count < MINIMUM_ACTIVE_FRAME_COUNT
        || metrics.longest_active_frame_run < MINIMUM_CONSECUTIVE_ACTIVE_FRAMES
    {
        return None;
    }

    let raw_gain = TARGET_PEAK_RMS / metrics.peak_rms;
    let clamped = raw_gain.min(MAXIMUM_GAIN_LINEAR);
    if !clamped.is_finite() || clamped < MINIMUM_GAIN_LINEAR {
        return None;
    }
    Some(clamped)
}

pub fn is_eligible(samples: &[f32]) -> bool {
    has_supported_sample_count(samples.len()) && recommended_gain_linear(&analyze(samples)).is_some()
}

pub fn normalize_quiet_speech_if_eligible(samples: &[f32]) -> Option<NormalizationResult> {
    if !has_supported_sample_count(samples.len()) {
        return None;
    }
    let metrics = analyze(samples);
    let gain_linear = recommended_gain_linear(&metrics)?;
    let boosted = apply_soft_limited_gain(samples, gain_linear);
    let gain_db = 20.0 * gain_linear.log10();
    Some(NormalizationResult {
        samples: boosted,
        gain_linear,
        gain_db,
        metrics,
    })
}

/// Prepares samples for an explicit user-initiated Retry, boosting quiet high-SNR speech up front.
pub fn samples_for_explicit_retry(samples: &[f32]) -> (Vec<f32>, bool) {
    if let Some(norm) = normalize_quiet_speech_if_eligible(samples) {
        (norm.samples, true)
    } else {
        (samples.to_vec(), false)
    }
}

pub fn apply_soft_limited_gain(samples: &[f32], gain: f32) -> Vec<f32> {
    let mut out = Vec::with_capacity(samples.len());
    for &raw in samples {
        if !raw.is_finite() {
            out.push(0.0);
            continue;
        }
        let scaled = raw * gain;
        let mag = scaled.abs();
        if mag <= SOFT_LIMITER_KNEE {
            out.push(scaled);
        } else {
            let limited =
                SOFT_LIMITER_KNEE + SOFT_LIMITER_HEADROOM * ((mag - SOFT_LIMITER_KNEE) / SOFT_LIMITER_HEADROOM).tanh();
            out.push(if scaled >= 0.0 { limited } else { -limited });
        }
    }
    out
}

/// Segments active voiced regions from 20ms RMS frames relative to noise floor.
pub fn segment_speech_energy(samples: &[f32]) -> Vec<SpeechSegment> {
    if samples.is_empty() {
        return Vec::new();
    }
    let frames = rms_frames(samples);
    if frames.is_empty() {
        return Vec::new();
    }
    let mut sorted = frames.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    let floor_idx = (((sorted.len() - 1) as f64) * 0.2) as usize;
    let noise_floor = sorted[floor_idx.min(sorted.len() - 1)];
    let threshold =
        ACTIVE_FRAME_ABSOLUTE_FLOOR_RMS.max(noise_floor * ACTIVE_FRAME_NOISE_MULTIPLIER);

    let mut segments = Vec::new();
    let mut active_start_frame: Option<usize> = None;
    for (idx, &rms_val) in frames.iter().enumerate() {
        if rms_val >= threshold {
            if active_start_frame.is_none() {
                active_start_frame = Some(idx);
            }
        } else if let Some(start_f) = active_start_frame.take() {
            if idx - start_f >= 2 {
                let start_sample = start_f * HOP_SIZE;
                let end_sample = ((idx - 1) * HOP_SIZE + FRAME_SIZE).min(samples.len());
                segments.push(SpeechSegment {
                    start_sample,
                    end_sample,
                });
            }
        }
    }
    if let Some(start_f) = active_start_frame {
        if frames.len() - start_f >= 2 {
            segments.push(SpeechSegment {
                start_sample: start_f * HOP_SIZE,
                end_sample: samples.len(),
            });
        }
    }
    segments
}

pub fn should_attempt_voiced_window_retry(clip_duration_secs: f64) -> bool {
    clip_duration_secs > 0.0 && clip_duration_secs < VOICED_RETRY_MAX_CLIP_SECS
}

pub fn voiced_window_bounds(segments: &[SpeechSegment], sample_count: usize) -> Option<Range<usize>> {
    let first_start = segments.iter().map(|s| s.start_sample).min()?;
    let last_end = segments.iter().map(|s| s.end_sample).max()?;
    let start = first_start.saturating_sub(VOICED_PADDING_SAMPLES);
    let end = (last_end + VOICED_PADDING_SAMPLES).min(sample_count).max(start);
    if start >= end {
        return None;
    }
    if sample_count.saturating_sub(end - start) < MINIMUM_TRIMMED_SAMPLES {
        return None;
    }
    Some(start..end)
}

pub fn build_recovery_plan(
    working_samples: &[f32],
    clip_duration_secs: f64,
    normalization: Option<&NormalizationResult>,
    allow_long_quiet_crop: bool,
    segments: &[SpeechSegment],
) -> Option<RecoveryPlan> {
    if working_samples.is_empty() {
        return None;
    }

    let can_trim = if normalization.is_some() || allow_long_quiet_crop {
        clip_duration_secs > 0.0 && clip_duration_secs <= MAXIMUM_DURATION_SECS
    } else {
        should_attempt_voiced_window_retry(clip_duration_secs)
    };

    if can_trim {
        if let Some(window) = voiced_window_bounds(segments, working_samples.len()) {
            return Some(RecoveryPlan {
                samples: working_samples[window].to_vec(),
                gain_linear: normalization.map_or(1.0, |n| n.gain_linear),
                gain_db: normalization.map_or(0.0, |n| n.gain_db),
                was_trimmed: true,
                preserves_raw_timings: false,
            });
        }
    }

    normalization.map(|n| RecoveryPlan {
        samples: n.samples.clone(),
        gain_linear: n.gain_linear,
        gain_db: n.gain_db,
        was_trimmed: false,
        preserves_raw_timings: true,
    })
}

fn rms_frames(samples: &[f32]) -> Vec<f32> {
    if samples.len() <= FRAME_SIZE {
        return vec![slice_rms(samples)];
    }
    let mut out = Vec::with_capacity(((samples.len() - FRAME_SIZE) / HOP_SIZE) + 1);
    let mut start = 0usize;
    while start < samples.len() {
        let end = (start + FRAME_SIZE).min(samples.len());
        out.push(slice_rms(&samples[start..end]));
        if end == samples.len() {
            break;
        }
        start += HOP_SIZE;
    }
    out
}

fn slice_rms(samples: &[f32]) -> f32 {
    let mut sum = 0.0f32;
    let mut count = 0usize;
    for &s in samples {
        if s.is_finite() {
            let sq = s * s;
            if sq.is_finite() {
                sum += sq;
                count += 1;
            }
        }
    }
    if count == 0 {
        return 0.0;
    }
    (sum / count as f32).sqrt()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quiet_speech_clip(total_secs: f64, speech_range_secs: (f64, f64), amp: f32) -> Vec<f32> {
        let total = (total_secs * SAMPLE_RATE as f64) as usize;
        let mut out = vec![0.0001f32; total];
        let s0 = (speech_range_secs.0 * SAMPLE_RATE as f64) as usize;
        let s1 = ((speech_range_secs.1 * SAMPLE_RATE as f64) as usize).min(total);
        for (idx, sample) in out[s0..s1].iter_mut().enumerate() {
            let t = idx as f32 / SAMPLE_RATE as f32;
            *sample = amp * (2.0 * std::f32::consts::PI * 240.0 * t).sin();
        }
        out
    }

    #[test]
    fn normalizes_quiet_high_snr_speech_and_caps_peaks() {
        let samples = quiet_speech_clip(2.0, (0.5, 1.2), 0.01);
        let res = normalize_quiet_speech_if_eligible(&samples).expect("quiet speech eligible");
        assert!(res.gain_linear >= MINIMUM_GAIN_LINEAR && res.gain_linear <= MAXIMUM_GAIN_LINEAR);
        let peak = res.samples.iter().copied().fold(0.0f32, |m, v| m.max(v.abs()));
        assert!(peak < 0.90);
    }

    #[test]
    fn rejects_silence_hum_short_taps_and_separated_clicks() {
        assert!(normalize_quiet_speech_if_eligible(&vec![0.0f32; 32_000]).is_none());
        // Steady hum (low SNR)
        let hum: Vec<f32> = (0..32_000)
            .map(|i| 0.004 * (2.0 * std::f32::consts::PI * 60.0 * (i as f32 / 16_000.0)).sin())
            .collect();
        assert!(normalize_quiet_speech_if_eligible(&hum).is_none());

        // Separated key clicks (< 6 consecutive active frames)
        let mut clicks = vec![0.0f32; 32_000];
        for c in [1_600usize, 8_000, 14_400, 20_800, 27_200] {
            for off in 0..80 {
                clicks[c + off] = 0.02;
            }
        }
        assert!(normalize_quiet_speech_if_eligible(&clicks).is_none());

        // Short hotkey tap (< 0.40s)
        let tap = quiet_speech_clip(0.30, (0.05, 0.25), 0.01);
        assert!(normalize_quiet_speech_if_eligible(&tap).is_none());
    }

    #[test]
    fn soft_limiter_stays_linear_below_knee_and_strictly_below_ceiling() {
        let linear = apply_soft_limited_gain(&[0.01, -0.02, 0.04], 10.0);
        assert!((linear[0] - 0.1).abs() < 1e-6);
        assert!((linear[1] + 0.2).abs() < 1e-6);
        let limited = apply_soft_limited_gain(&[0.06, -1.0, f32::NAN], 16.0);
        assert!(limited[0] > SOFT_LIMITER_KNEE && limited[0] < 0.90);
        assert!(limited[1] < -SOFT_LIMITER_KNEE && limited[1] >= -0.90);
        assert_eq!(limited[2], 0.0);
    }

    #[test]
    fn explicit_retry_boosts_up_front_and_crops_long_6s_plus_clips() {
        let clip = quiet_speech_clip(7.5, (3.5, 4.5), 0.008);
        let (boosted, was_boosted) = samples_for_explicit_retry(&clip);
        assert!(was_boosted);

        let segments = segment_speech_energy(&boosted);
        assert!(!segments.is_empty());

        // Without allow_long_quiet_crop or normalization, 7.5s clip skips trim.
        assert!(build_recovery_plan(&boosted, 7.5, None, false, &segments).is_none());
        // With allow_long_quiet_crop = true (already boosted on retry pass 1), 6s+ clip crops cleanly.
        let plan = build_recovery_plan(&boosted, 7.5, None, true, &segments)
            .expect("explicit retry crops 6s+ quiet speech");
        assert!(plan.was_trimmed);
        assert!(!plan.preserves_raw_timings);
        assert!(plan.samples.len() < boosted.len() - MINIMUM_TRIMMED_SAMPLES);
    }
}
