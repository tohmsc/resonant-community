//! Pause-committed speculative streaming decoder state machine.
//!
//! Mirrors `Sources/Resonant/Models/PauseCommittedStreamingDecoder.swift`:
//! decodes and commits completed speech segments on sustained intra-dictation pauses
//! while recording, leaving only the uncommitted tail (or zero ASR work when paused
//! before release) for key release. Short utterances with no sustained pause fall
//! through to a single `FullRecording` decode. The complete recording remains
//! authoritative and any rejection falls back cleanly to a full decode.

use sha2::{Digest, Sha256};

use crate::models::stt::SttTimedToken;
use crate::models::transcribe_ffi::{
    is_silent_audio, join_chunk_texts, should_insert_space, split_audio_ranges,
};

pub const SAMPLE_RATE: usize = 16_000;
pub const FRAME_SIZE: usize = 320; // 20 ms at 16 kHz

/// Policy constants matching `PauseCommittedStreamingPolicy` on macOS.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PauseCommitPolicy {
    pub first_commit_min_samples: usize,
    pub subsequent_commit_min_samples: usize,
    pub min_pause_duration_samples: usize,
    pub min_margin_samples: usize,
    pub hard_max_pending_samples: usize,
    pub hard_split_max_chunk_samples: usize,
}

impl Default for PauseCommitPolicy {
    fn default() -> Self {
        Self {
            first_commit_min_samples: 5 * SAMPLE_RATE,
            subsequent_commit_min_samples: 4 * SAMPLE_RATE,
            min_pause_duration_samples: 11_200, // 700 ms sustained silence
            min_margin_samples: 4_800,          // 300 ms silence kept on both sides of cut
            hard_max_pending_samples: 28 * SAMPLE_RATE,
            hard_split_max_chunk_samples: 24 * SAMPLE_RATE,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecodePhase {
    FullRecording,
    CommitPrefix,
    Tail,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SegmentDecodeResult {
    pub text: String,
    pub tokens: Vec<SttTimedToken>,
    pub detected_language: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PauseCommitRejection {
    EmptyVoicedSegment,
    PendingLimitExceededWhileBusy,
    DecodeError(String),
    DiscontinuousPrefix,
    Invalidated,
    Cancelled,
}

#[derive(Debug, Clone)]
pub struct PendingCommitJob {
    pub samples: Vec<f32>,
    pub offset_samples: usize,
    pub offset_seconds: f64,
    pub has_substantial_voiced_speech: bool,
    pub detected_language_so_far: Option<String>,
}

impl PendingCommitJob {
    /// An empty result for a silent chunk: speech models invent words when fed silence.
    pub fn silent_result(&self) -> Option<SegmentDecodeResult> {
        is_silent_audio(&self.samples).then(|| SegmentDecodeResult {
            text: String::new(),
            tokens: Vec::new(),
            detected_language: None,
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PauseCommitFinishOutcome {
    pub text: String,
    pub tokens: Vec<SttTimedToken>,
    pub detected_language: Option<String>,
    pub used_commits: bool,
    pub decoded_tail: bool,
    pub committed_chunks: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PauseCommitMetrics {
    pub committed_chunks: usize,
    pub committed_samples: usize,
    pub pending_samples: usize,
}

pub struct PauseCommittedDecoder {
    policy: PauseCommitPolicy,
    pending_samples: Vec<f32>,
    total_received_samples: usize,
    committed_sample_offset: usize,
    committed_hasher: Sha256,
    committed_texts: Vec<String>,
    committed_timings: Vec<SttTimedToken>,
    detected_language: Option<String>,
    invalidation: Option<PauseCommitRejection>,
    cancelled: bool,
    next_scan_frame_index: usize,
    voiced_frames_seen: usize,
    consecutive_silent_frames: usize,
    last_voiced_sample_in_pending: usize,
    noise_floor_rms: f32,
}

impl PauseCommittedDecoder {
    pub fn new(policy: PauseCommitPolicy) -> Self {
        Self {
            policy,
            pending_samples: Vec::new(),
            total_received_samples: 0,
            committed_sample_offset: 0,
            committed_hasher: Sha256::new(),
            committed_texts: Vec::new(),
            committed_timings: Vec::new(),
            detected_language: None,
            invalidation: None,
            cancelled: false,
            next_scan_frame_index: 0,
            voiced_frames_seen: 0,
            consecutive_silent_frames: 0,
            last_voiced_sample_in_pending: 0,
            noise_floor_rms: 0.002,
        }
    }

    pub fn is_invalidated(&self) -> bool {
        self.cancelled || self.invalidation.is_some()
    }

    pub fn invalidation_reason(&self) -> Option<&PauseCommitRejection> {
        if self.cancelled {
            Some(&PauseCommitRejection::Cancelled)
        } else {
            self.invalidation.as_ref()
        }
    }

    pub fn committed_sample_offset(&self) -> usize {
        self.committed_sample_offset
    }

    pub fn committed_timings(&self) -> &[SttTimedToken] {
        &self.committed_timings
    }

    pub fn detected_language(&self) -> Option<&str> {
        self.detected_language.as_deref()
    }

    pub fn metrics(&self) -> PauseCommitMetrics {
        PauseCommitMetrics {
            committed_chunks: self.committed_texts.len(),
            committed_samples: self.committed_sample_offset,
            pending_samples: self.pending_samples.len(),
        }
    }

    pub fn committed_display_text(&self) -> String {
        join_chunk_texts(&self.committed_texts)
    }

    /// Returns up to the trailing `max_window_samples` of uncommitted pending audio,
    /// along with `(committed_sample_offset, committed_display_text)`.
    pub fn pending_tail_for_preview(
        &self,
        max_window_samples: usize,
    ) -> Option<(Vec<f32>, usize, String)> {
        if self.pending_samples.is_empty() || max_window_samples == 0 {
            return None;
        }
        let start = self.pending_samples.len().saturating_sub(max_window_samples);
        Some((
            self.pending_samples[start..].to_vec(),
            self.committed_sample_offset,
            self.committed_display_text(),
        ))
    }

    pub fn pending_len(&self) -> usize {
        self.pending_samples.len()
    }

    pub fn push_samples(&mut self, samples: &[f32]) {
        if self.cancelled || self.invalidation.is_some() || samples.is_empty() {
            return;
        }
        self.pending_samples.extend_from_slice(samples);
        self.total_received_samples += samples.len();
        self.scan_pending_pause_frames();
    }

    pub fn check_meeting_busy_limit(&mut self) -> Result<(), PauseCommitRejection> {
        if self.pending_samples.len() >= self.policy.hard_max_pending_samples {
            self.invalidate(PauseCommitRejection::PendingLimitExceededWhileBusy);
            return Err(PauseCommitRejection::PendingLimitExceededWhileBusy);
        }
        Ok(())
    }

    pub fn has_ready_commit(&self) -> bool {
        if self.cancelled || self.invalidation.is_some() {
            return false;
        }
        let min_required_samples = if self.committed_texts.is_empty() {
            self.policy.first_commit_min_samples
        } else {
            self.policy.subsequent_commit_min_samples
        };
        let silent_run_samples = self.consecutive_silent_frames * FRAME_SIZE;
        if self.voiced_frames_seen >= 5
            && self.pending_samples.len() >= min_required_samples
            && silent_run_samples >= self.policy.min_pause_duration_samples
        {
            let midpoint_cut = self.pending_samples.len() - (silent_run_samples / 2);
            let earliest_cut = self.last_voiced_sample_in_pending + self.policy.min_margin_samples;
            let latest_cut = self
                .pending_samples
                .len()
                .saturating_sub(self.policy.min_margin_samples);
            if earliest_cut <= latest_cut
                && midpoint_cut.clamp(earliest_cut, latest_cut) >= self.policy.min_margin_samples
            {
                return true;
            }
        }
        self.pending_samples.len() >= self.policy.hard_max_pending_samples
    }

    /// Extracts a ready prefix chunk for off-lock decoding if a sustained pause or the
    /// hard pending sample limit has been reached. Returns `Ok(None)` when more audio
    /// is needed or when a meeting is busy below the hard pending cap.
    pub fn take_commit_job_if_ready(
        &mut self,
        meeting_busy: bool,
    ) -> Result<Option<PendingCommitJob>, PauseCommitRejection> {
        if self.cancelled {
            return Err(PauseCommitRejection::Cancelled);
        }
        if let Some(ref reason) = self.invalidation {
            return Err(reason.clone());
        }
        if meeting_busy {
            self.check_meeting_busy_limit()?;
            return Ok(None);
        }

        let min_required_samples = if self.committed_texts.is_empty() {
            self.policy.first_commit_min_samples
        } else {
            self.policy.subsequent_commit_min_samples
        };
        let silent_run_samples = self.consecutive_silent_frames * FRAME_SIZE;

        if self.voiced_frames_seen >= 5
            && self.pending_samples.len() >= min_required_samples
            && silent_run_samples >= self.policy.min_pause_duration_samples
        {
            let midpoint_cut = self.pending_samples.len() - (silent_run_samples / 2);
            let earliest_cut = self.last_voiced_sample_in_pending + self.policy.min_margin_samples;
            let latest_cut = self
                .pending_samples
                .len()
                .saturating_sub(self.policy.min_margin_samples);
            if earliest_cut <= latest_cut {
                let cut_point = midpoint_cut.clamp(earliest_cut, latest_cut);
                if cut_point >= self.policy.min_margin_samples {
                    return Ok(Some(self.extract_commit_job(cut_point)));
                }
            }
        }

        if self.pending_samples.len() >= self.policy.hard_max_pending_samples {
            let ranges = split_audio_ranges(
                &self.pending_samples,
                self.policy.hard_split_max_chunk_samples,
                SAMPLE_RATE,
            );
            if let Some(&(_, upper)) = ranges.first() {
                if upper > 0 && upper < self.pending_samples.len() {
                    return Ok(Some(self.extract_commit_job(upper)));
                }
            }
            self.invalidate(PauseCommitRejection::PendingLimitExceededWhileBusy);
            return Err(PauseCommitRejection::PendingLimitExceededWhileBusy);
        }

        Ok(None)
    }

    pub fn apply_commit_result(
        &mut self,
        job: &PendingCommitJob,
        result: Result<SegmentDecodeResult, String>,
    ) -> Result<(), PauseCommitRejection> {
        if self.cancelled {
            return Err(PauseCommitRejection::Cancelled);
        }
        if let Some(ref reason) = self.invalidation {
            return Err(reason.clone());
        }
        let decoded = match result {
            Ok(d) => d,
            Err(msg) => {
                let err = PauseCommitRejection::DecodeError(msg);
                self.invalidate(err.clone());
                return Err(err);
            }
        };
        if self.detected_language.is_none() {
            self.detected_language = decoded.detected_language;
        }
        let trimmed = decoded.text.trim();
        if trimmed.is_empty() && job.has_substantial_voiced_speech {
            self.invalidate(PauseCommitRejection::EmptyVoicedSegment);
            return Err(PauseCommitRejection::EmptyVoicedSegment);
        }
        if !trimmed.is_empty() {
            self.committed_texts.push(trimmed.to_string());
        }
        self.committed_timings = merge_timings(
            &self.committed_timings,
            &decoded.tokens,
            job.offset_seconds as f32,
        );
        Ok(())
    }

    /// High-level closure API: appends `samples` and commits a prefix chunk if ready.
    pub fn append_and_commit<F>(
        &mut self,
        samples: &[f32],
        meeting_busy: bool,
        mut decode: F,
    ) -> Result<bool, PauseCommitRejection>
    where
        F: FnMut(DecodePhase, &[f32], Option<&str>) -> Result<SegmentDecodeResult, String>,
    {
        if self.cancelled {
            return Err(PauseCommitRejection::Cancelled);
        }
        if let Some(ref reason) = self.invalidation {
            return Err(reason.clone());
        }
        self.push_samples(samples);
        let Some(job) = self.take_commit_job_if_ready(meeting_busy)? else {
            return Ok(false);
        };
        let res = match job.silent_result() {
            Some(silent) => Ok(silent),
            None => decode(
                DecodePhase::CommitPrefix,
                &job.samples,
                job.detected_language_so_far.as_deref(),
            ),
        };
        self.apply_commit_result(&job, res)?;
        Ok(true)
    }

    /// Finalizes against the authoritative full capture buffer. When no prefix has been
    /// committed, decodes `final_samples` in a single `FullRecording` pass. When prefixes
    /// were committed, verifies an exact byte-for-byte prefix hash match, skips decoding
    /// silent tails, and rejects empty decodes of voiced tails so callers fall back cleanly.
    pub fn finish_with_authoritative_samples<F>(
        &mut self,
        final_samples: &[f32],
        mut decode: F,
    ) -> Result<PauseCommitFinishOutcome, PauseCommitRejection>
    where
        F: FnMut(DecodePhase, &[f32], Option<&str>) -> Result<SegmentDecodeResult, String>,
    {
        if self.cancelled {
            return Err(PauseCommitRejection::Cancelled);
        }
        if let Some(ref reason) = self.invalidation {
            return Err(reason.clone());
        }
        if self.committed_sample_offset == 0 {
            let full = decode(DecodePhase::FullRecording, final_samples, None)
                .map_err(PauseCommitRejection::DecodeError)?;
            return Ok(PauseCommitFinishOutcome {
                text: full.text.trim().to_string(),
                tokens: full.tokens,
                detected_language: full.detected_language,
                used_commits: false,
                decoded_tail: false,
                committed_chunks: 0,
            });
        }
        if !self.verify_committed_prefix(final_samples) {
            self.invalidate(PauseCommitRejection::DiscontinuousPrefix);
            return Err(PauseCommitRejection::DiscontinuousPrefix);
        }
        let tail = &final_samples[self.committed_sample_offset..];
        if tail.is_empty() || is_silent_audio(tail) {
            return Ok(PauseCommitFinishOutcome {
                text: join_chunk_texts(&self.committed_texts),
                tokens: self.committed_timings.clone(),
                detected_language: self.detected_language.clone(),
                used_commits: true,
                decoded_tail: false,
                committed_chunks: self.committed_texts.len(),
            });
        }
        let tail_has_voiced = self.contains_substantial_voiced_speech(tail);
        let tail_res = decode(
            DecodePhase::Tail,
            tail,
            self.detected_language.as_deref(),
        )
        .map_err(|msg| {
            let err = PauseCommitRejection::DecodeError(msg);
            self.invalidate(err.clone());
            err
        })?;
        let trimmed_tail = tail_res.text.trim();
        if trimmed_tail.is_empty() && tail_has_voiced {
            self.invalidate(PauseCommitRejection::EmptyVoicedSegment);
            return Err(PauseCommitRejection::EmptyVoicedSegment);
        }
        let mut all_texts = self.committed_texts.clone();
        if !trimmed_tail.is_empty() {
            all_texts.push(trimmed_tail.to_string());
        }
        let tail_offset_secs = self.committed_sample_offset as f32 / SAMPLE_RATE as f32;
        let combined_timings = merge_timings(
            &self.committed_timings,
            &tail_res.tokens,
            tail_offset_secs,
        );
        let detected = self
            .detected_language
            .clone()
            .or(tail_res.detected_language);
        Ok(PauseCommitFinishOutcome {
            text: join_chunk_texts(&all_texts),
            tokens: combined_timings,
            detected_language: detected,
            used_commits: true,
            decoded_tail: true,
            committed_chunks: self.committed_texts.len(),
        })
    }

    /// True when `final_samples` begins with the exact samples previously committed.
    pub fn verify_committed_prefix(&self, final_samples: &[f32]) -> bool {
        if self.committed_sample_offset == 0 {
            return true;
        }
        if final_samples.len() < self.committed_sample_offset {
            return false;
        }
        let mut hasher = Sha256::new();
        hash_samples_le(&mut hasher, &final_samples[..self.committed_sample_offset]);
        hasher.finalize() == self.committed_hasher.clone().finalize()
    }

    pub fn contains_substantial_voiced_speech(&self, samples: &[f32]) -> bool {
        if samples.is_empty() {
            return false;
        }
        let voiced_threshold = (self.noise_floor_rms * 3.5).max(0.008);
        let mut consecutive_voiced = 0usize;
        let mut max_consecutive_voiced = 0usize;
        let mut total_voiced = 0usize;
        let mut offset = 0usize;
        while offset < samples.len() {
            let count = FRAME_SIZE.min(samples.len() - offset);
            let (rms, _) = frame_stats(samples, offset, count);
            if rms >= voiced_threshold {
                consecutive_voiced += 1;
                total_voiced += 1;
                if consecutive_voiced > max_consecutive_voiced {
                    max_consecutive_voiced = consecutive_voiced;
                }
            } else {
                consecutive_voiced = 0;
            }
            offset += count;
        }
        // Require >= 120 ms continuous voiced energy or >= 240 ms total voiced frames
        // so a 40-60 ms mechanical key-release click does not discard committed speech.
        max_consecutive_voiced >= 6 || total_voiced >= 12
    }

    pub fn invalidate(&mut self, reason: PauseCommitRejection) {
        if self.invalidation.is_none() {
            self.invalidation = Some(reason);
        }
        self.pending_samples.clear();
        self.pending_samples.shrink_to_fit();
    }

    pub fn cancel(&mut self) {
        self.cancelled = true;
        self.pending_samples.clear();
        self.pending_samples.shrink_to_fit();
        self.committed_texts.clear();
        self.committed_texts.shrink_to_fit();
        self.committed_timings.clear();
        self.committed_timings.shrink_to_fit();
    }

    fn extract_commit_job(&mut self, sample_count: usize) -> PendingCommitJob {
        let chunk = self.pending_samples[..sample_count].to_vec();
        let has_substantial_voiced_speech = self.contains_substantial_voiced_speech(&chunk);
        let offset_samples = self.committed_sample_offset;
        let offset_seconds = offset_samples as f64 / SAMPLE_RATE as f64;
        let detected_language_so_far = self.detected_language.clone();

        hash_samples_le(&mut self.committed_hasher, &chunk);
        self.pending_samples.drain(..sample_count);
        self.committed_sample_offset += sample_count;
        self.reset_pause_tracker_for_remaining_tail();

        PendingCommitJob {
            samples: chunk,
            offset_samples,
            offset_seconds,
            has_substantial_voiced_speech,
            detected_language_so_far,
        }
    }

    fn reset_pause_tracker_for_remaining_tail(&mut self) {
        self.next_scan_frame_index = 0;
        self.voiced_frames_seen = 0;
        self.consecutive_silent_frames = 0;
        self.last_voiced_sample_in_pending = 0;
        self.scan_pending_pause_frames();
    }

    fn scan_pending_pause_frames(&mut self) {
        while (self.next_scan_frame_index + 1) * FRAME_SIZE <= self.pending_samples.len() {
            let start = self.next_scan_frame_index * FRAME_SIZE;
            let (rms, peak) = frame_stats(&self.pending_samples, start, FRAME_SIZE);
            let voiced_threshold = (self.noise_floor_rms * 3.5).max(0.008);
            let silent_rms_threshold = (self.noise_floor_rms * 2.2).max(0.004);

            if rms >= voiced_threshold {
                self.voiced_frames_seen += 1;
                self.consecutive_silent_frames = 0;
                self.last_voiced_sample_in_pending = start + FRAME_SIZE;
            } else if rms < silent_rms_threshold && peak < 0.018 {
                self.consecutive_silent_frames += 1;
                let updated_floor = self.noise_floor_rms * 0.9 + rms * 0.1;
                self.noise_floor_rms = updated_floor.clamp(0.0005, 0.004);
            } else {
                self.consecutive_silent_frames = 0;
            }
            self.next_scan_frame_index += 1;
        }
    }
}

fn hash_samples_le(hasher: &mut Sha256, samples: &[f32]) {
    for &s in samples {
        hasher.update(s.to_le_bytes());
    }
}

fn frame_stats(samples: &[f32], start: usize, count: usize) -> (f32, f32) {
    if count == 0 {
        return (0.0, 0.0);
    }
    let mut sum_sq = 0.0f64;
    let mut max_mag = 0.0f32;
    for &raw in &samples[start..start + count] {
        let s = if raw.is_finite() { raw } else { 0.0 };
        let mag = s.abs();
        if mag > max_mag {
            max_mag = mag;
        }
        sum_sq += (s as f64) * (s as f64);
    }
    let rms = (sum_sq / count as f64).sqrt() as f32;
    (if rms.is_finite() { rms } else { 0.0 }, max_mag)
}

/// Concatenates committed token timings with newly decoded tail timings, shifting
/// every tail timestamp by `tail_offset_secs` and matching boundary spacing rules.
pub fn merge_timings(
    committed: &[SttTimedToken],
    tail: &[SttTimedToken],
    tail_offset_secs: f32,
) -> Vec<SttTimedToken> {
    if tail.is_empty() {
        return committed.to_vec();
    }
    if committed.is_empty() {
        return tail
            .iter()
            .map(|t| SttTimedToken {
                text: t.text.clone(),
                start: t.start + tail_offset_secs,
                end: t.end + tail_offset_secs,
            })
            .collect();
    }
    let mut merged = committed.to_vec();
    let last_committed_trimmed = committed.last().map(|t| t.text.trim()).unwrap_or("");
    for (idx, timing) in tail.iter().enumerate() {
        let text = if idx == 0 {
            let trimmed_first = timing.text.trim();
            if should_insert_space(last_committed_trimmed, trimmed_first) {
                format!(" {trimmed_first}")
            } else {
                trimmed_first.to_string()
            }
        } else {
            timing.text.clone()
        };
        merged.push(SttTimedToken {
            text,
            start: timing.start + tail_offset_secs,
            end: timing.end + tail_offset_secs,
        });
    }
    merged
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(len: usize, amp: f32) -> Vec<f32> {
        (0..len)
            .map(|i| (i as f32 * 0.1).sin() * amp)
            .collect()
    }

    fn silence(len: usize) -> Vec<f32> {
        vec![0.0; len]
    }

    #[test]
    fn no_pause_uses_single_full_recording_decode() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let speech = tone(3 * SAMPLE_RATE, 0.2);
        let mut phases = Vec::new();
        let committed = decoder
            .append_and_commit(&speech, false, |phase, _s, _l| {
                phases.push(phase);
                Ok(SegmentDecodeResult {
                    text: "should not commit".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap();
        assert!(!committed);
        assert!(phases.is_empty());

        let outcome = decoder
            .finish_with_authoritative_samples(&speech, |phase, s, _l| {
                phases.push(phase);
                assert_eq!(s, speech.as_slice());
                Ok(SegmentDecodeResult {
                    text: "hello world".into(),
                    tokens: vec![SttTimedToken {
                        text: "hello".into(),
                        start: 0.1,
                        end: 0.4,
                    }],
                    detected_language: Some("en".into()),
                })
            })
            .unwrap();
        assert_eq!(phases, vec![DecodePhase::FullRecording]);
        assert!(!outcome.used_commits);
        assert_eq!(outcome.text, "hello world");
        assert_eq!(outcome.tokens.len(), 1);
    }

    #[test]
    fn pause_commits_prefix_and_tail_covers_every_sample_once_in_order() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut full = Vec::new();
        full.extend(tone(5 * SAMPLE_RATE, 0.25));
        full.extend(silence(SAMPLE_RATE)); // 1 s pause triggers commit
        full.extend(tone(2 * SAMPLE_RATE, 0.3));

        let mut seen_samples = Vec::new();
        let mut phases = Vec::new();
        let prefix_part = &full[..6 * SAMPLE_RATE];
        let committed = decoder
            .append_and_commit(prefix_part, false, |phase, s, _l| {
                phases.push(phase);
                seen_samples.extend_from_slice(s);
                Ok(SegmentDecodeResult {
                    text: "first part".into(),
                    tokens: vec![SttTimedToken {
                        text: "first".into(),
                        start: 0.2,
                        end: 0.6,
                    }],
                    detected_language: Some("en".into()),
                })
            })
            .unwrap();
        assert!(committed);
        assert_eq!(phases, vec![DecodePhase::CommitPrefix]);

        let outcome = decoder
            .finish_with_authoritative_samples(&full, |phase, s, lang| {
                phases.push(phase);
                assert_eq!(lang, Some("en"));
                seen_samples.extend_from_slice(s);
                Ok(SegmentDecodeResult {
                    text: "second part".into(),
                    tokens: vec![SttTimedToken {
                        text: "second".into(),
                        start: 0.1,
                        end: 0.5,
                    }],
                    detected_language: Some("en".into()),
                })
            })
            .unwrap();

        assert_eq!(phases, vec![DecodePhase::CommitPrefix, DecodePhase::Tail]);
        assert!(outcome.used_commits);
        assert!(outcome.decoded_tail);
        assert_eq!(outcome.committed_chunks, 1);
        assert_eq!(seen_samples, full);
        assert_eq!(outcome.text, "first part second part");
        let offset = decoder.committed_sample_offset() as f32 / SAMPLE_RATE as f32;
        assert_eq!(outcome.tokens.len(), 2);
        assert_eq!(outcome.tokens[1].text, " second");
        assert!((outcome.tokens[1].start - (offset + 0.1)).abs() < 1e-4);
        assert!((outcome.tokens[1].end - (offset + 0.5)).abs() < 1e-4);
    }

    #[test]
    fn silent_chunk_at_the_hard_limit_commits_without_decoding() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let audio = silence(28 * SAMPLE_RATE);
        let committed = decoder
            .append_and_commit(&audio, false, |_, _, _| panic!("silence must not be decoded"))
            .unwrap();
        assert!(committed);
        assert!(decoder.committed_sample_offset() > 0);
        assert!(decoder.verify_committed_prefix(&audio));
        assert_eq!(decoder.committed_display_text(), "");
    }

    #[test]
    fn silent_tail_skips_extra_decode_at_finish() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut full = Vec::new();
        full.extend(tone(5 * SAMPLE_RATE, 0.25));
        full.extend(silence(SAMPLE_RATE));

        let committed = decoder
            .append_and_commit(&full, false, |_phase, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "done speaking".into(),
                    tokens: vec![SttTimedToken {
                        text: "done".into(),
                        start: 0.2,
                        end: 0.5,
                    }],
                    detected_language: Some("en".into()),
                })
            })
            .unwrap();
        assert!(committed);

        let mut finish_called = false;
        let outcome = decoder
            .finish_with_authoritative_samples(&full, |_phase, _s, _l| {
                finish_called = true;
                panic!("silent tail must not trigger a tail decode");
            })
            .unwrap();
        assert!(!finish_called);
        assert!(outcome.used_commits);
        assert!(!outcome.decoded_tail);
        assert_eq!(outcome.text, "done speaking");
    }

    #[test]
    fn voiced_segment_decoded_empty_invalidates_stream() {
        // Case 1: first voiced segment returns empty.
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut audio = tone(5 * SAMPLE_RATE, 0.25);
        audio.extend(silence(SAMPLE_RATE));
        let err = decoder
            .append_and_commit(&audio, false, |_phase, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "   ".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap_err();
        assert_eq!(err, PauseCommitRejection::EmptyVoicedSegment);
        assert!(decoder.is_invalidated());

        // Case 2: middle voiced segment returns empty after valid first segment.
        let mut decoder2 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut seg1 = tone(5 * SAMPLE_RATE, 0.25);
        seg1.extend(silence(SAMPLE_RATE));
        assert!(decoder2
            .append_and_commit(&seg1, false, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "first".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap());
        let mut seg2 = tone(4 * SAMPLE_RATE, 0.25);
        seg2.extend(silence(SAMPLE_RATE));
        let err2 = decoder2
            .append_and_commit(&seg2, false, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap_err();
        assert_eq!(err2, PauseCommitRejection::EmptyVoicedSegment);

        // Case 3: voiced tail returns empty at finish.
        let mut decoder3 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut full = seg1.clone();
        full.extend(tone(SAMPLE_RATE, 0.25));
        assert!(decoder3
            .append_and_commit(&seg1, false, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "first".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap());
        let err3 = decoder3
            .finish_with_authoritative_samples(&full, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap_err();
        assert_eq!(err3, PauseCommitRejection::EmptyVoicedSegment);
    }

    #[test]
    fn hard_split_commits_at_28s_using_split_audio_ranges() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let continuous_speech = tone(28 * SAMPLE_RATE, 0.2);
        let mut chunk_len = 0usize;
        let committed = decoder
            .append_and_commit(&continuous_speech, false, |phase, s, _l| {
                assert_eq!(phase, DecodePhase::CommitPrefix);
                chunk_len = s.len();
                Ok(SegmentDecodeResult {
                    text: "long speech".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap();
        assert!(committed);
        assert!(chunk_len > 0 && chunk_len <= 24 * SAMPLE_RATE);
        assert_eq!(decoder.committed_sample_offset(), chunk_len);
        assert_eq!(decoder.pending_len(), continuous_speech.len() - chunk_len);
    }

    #[test]
    fn short_release_click_does_not_discard_committed_speech() {
        let mut decoder = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut full = tone(5 * SAMPLE_RATE, 0.25);
        full.extend(silence(SAMPLE_RATE));
        assert!(decoder
            .append_and_commit(&full, false, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "kept sentence".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap());

        // Append a 60 ms (3-frame) mechanical key-release click.
        full.extend(tone(960, 0.3));
        let outcome = decoder
            .finish_with_authoritative_samples(&full, |phase, _s, _l| {
                assert_eq!(phase, DecodePhase::Tail);
                Ok(SegmentDecodeResult {
                    text: "".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap();
        assert!(outcome.used_commits);
        assert_eq!(outcome.text, "kept sentence");
    }

    #[test]
    fn merge_timings_offsets_and_respects_punctuation_and_cjk_spacing() {
        let committed = vec![SttTimedToken {
            text: "hello".into(),
            start: 0.1,
            end: 0.5,
        }];
        let tail_word = vec![SttTimedToken {
            text: "world".into(),
            start: 0.2,
            end: 0.6,
        }];
        let merged = merge_timings(&committed, &tail_word, 5.5);
        assert_eq!(merged[1].text, " world");
        assert!((merged[1].start - 5.7).abs() < 1e-4);
        assert!((merged[1].end - 6.1).abs() < 1e-4);

        let tail_punct = vec![SttTimedToken {
            text: ",".into(),
            start: 0.1,
            end: 0.2,
        }];
        assert_eq!(merge_timings(&committed, &tail_punct, 5.5)[1].text, ",");

        let cjk_committed = vec![SttTimedToken {
            text: "你".into(),
            start: 0.1,
            end: 0.3,
        }];
        let cjk_tail = vec![SttTimedToken {
            text: "好".into(),
            start: 0.1,
            end: 0.3,
        }];
        assert_eq!(merge_timings(&cjk_committed, &cjk_tail, 2.0)[1].text, "好");
    }

    #[test]
    fn rejects_discontinuous_prefix_decode_error_meeting_busy_limit_and_cancel() {
        // Discontinuous prefix.
        let mut d1 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        let mut seg = tone(5 * SAMPLE_RATE, 0.25);
        seg.extend(silence(SAMPLE_RATE));
        assert!(d1
            .append_and_commit(&seg, false, |_p, _s, _l| {
                Ok(SegmentDecodeResult {
                    text: "ok".into(),
                    tokens: Vec::new(),
                    detected_language: None,
                })
            })
            .unwrap());
        let mut tampered = seg.clone();
        tampered[100] += 0.01;
        assert_eq!(
            d1.finish_with_authoritative_samples(&tampered, |_p, _s, _l| {
                panic!("must not decode tail on discontinuous prefix");
            })
            .unwrap_err(),
            PauseCommitRejection::DiscontinuousPrefix
        );

        // Decode error invalidates.
        let mut d2 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        assert_eq!(
            d2.append_and_commit(&seg, false, |_p, _s, _l| Err("boom".into()))
                .unwrap_err(),
            PauseCommitRejection::DecodeError("boom".into())
        );
        assert!(d2.is_invalidated());

        // Meeting busy yields below hard cap and rejects at hard cap.
        let mut d3 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        assert!(!d3
            .append_and_commit(&seg, true, |_p, _s, _l| {
                panic!("must not commit while meeting is busy");
            })
            .unwrap());
        let rest = silence(22 * SAMPLE_RATE);
        assert_eq!(
            d3.append_and_commit(&rest, true, |_p, _s, _l| {
                panic!("must reject at hard cap while meeting busy");
            })
            .unwrap_err(),
            PauseCommitRejection::PendingLimitExceededWhileBusy
        );

        // Cancel clears state and rejects finish.
        let mut d4 = PauseCommittedDecoder::new(PauseCommitPolicy::default());
        d4.push_samples(&seg);
        d4.cancel();
        assert_eq!(d4.pending_len(), 0);
        assert_eq!(
            d4.finish_with_authoritative_samples(&seg, |_p, _s, _l| {
                panic!("cancelled decoder must not decode");
            })
            .unwrap_err(),
            PauseCommitRejection::Cancelled
        );
    }
}
