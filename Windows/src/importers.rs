//! Audio (WAV/MP3/M4A/OGG/FLAC) and transcript (TXT/MD/SRT/VTT/JSON) importers.
//!
//! WAV files are decoded natively via `hound`. Compressed formats (MP3, M4A, OGG, FLAC)
//! validate container headers/metadata and either delegate to a caller-supplied decoder
//! or return a structured, graceful `ImportError::CodecRequiresExternalDecoder`.
//! Every import invokes [`ImportProgress`] callbacks matching `WebUI/src/bridge.ts:1004`
//! and generates deterministic RFC 4122 v5-style UUIDs for idempotent re-imports.

use std::collections::HashMap;
use std::fmt;
use std::fs;
use std::path::Path;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::archive::ArchiveWriter;
use crate::db::{DataStore, MeetingRecord, Person};

// ---------------------------------------------------------------------------
// Progress, Result & Error types (matching WebUI/src/bridge.ts)
// ---------------------------------------------------------------------------

/// Import progress payload matching `WebUI/src/bridge.ts:1004`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportProgress {
    pub source: String,
    /// `"reading" | "listing" | "fetching" | "transcribing" | "saving"`
    pub phase: String,
    pub done: usize,
    pub total: Option<usize>,
}

/// Summary counts returned after an import run.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportResult {
    pub imported: usize,
    pub skipped: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImportError {
    NotFound(String),
    UnsupportedFormat(String),
    CodecRequiresExternalDecoder {
        format: AudioFormat,
        detail: String,
    },
    InvalidFile(String),
    Io(String),
    Persistence(String),
}

impl fmt::Display for ImportError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotFound(p) => write!(f, "File not found: {p}"),
            Self::UnsupportedFormat(ext) => write!(f, "Unsupported import format: {ext}"),
            Self::CodecRequiresExternalDecoder { format, detail } => {
                write!(f, "{} audio requires an external decoder: {detail}", format.label())
            }
            Self::InvalidFile(msg) => write!(f, "Invalid import file: {msg}"),
            Self::Io(msg) => write!(f, "I/O error during import: {msg}"),
            Self::Persistence(msg) => write!(f, "Could not save imported record: {msg}"),
        }
    }
}

impl std::error::Error for ImportError {}

/// Derives a stable RFC 4122 v5-style UUID from an external import key (matches `ExternalImport.swift:353-359`).
pub fn stable_import_uuid(key: &str) -> Uuid {
    let digest = Sha256::digest(key.as_bytes());
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0F) | 0x50; // version 5-style
    bytes[8] = (bytes[8] & 0x3F) | 0x80; // RFC 4122 variant
    Uuid::from_bytes(bytes)
}

// ---------------------------------------------------------------------------
// Audio Importer (WAV via hound + graceful MP3/M4A/OGG/FLAC inspection)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AudioFormat {
    Wav,
    Mp3,
    M4a,
    Ogg,
    Flac,
}

impl AudioFormat {
    pub fn from_path(path: &Path) -> Option<Self> {
        let ext = path.extension()?.to_str()?.to_ascii_lowercase();
        match ext.as_str() {
            "wav" | "wave" => Some(Self::Wav),
            "mp3" => Some(Self::Mp3),
            "m4a" | "mp4" | "aac" => Some(Self::M4a),
            "ogg" | "oga" | "opus" => Some(Self::Ogg),
            "flac" => Some(Self::Flac),
            _ => None,
        }
    }

    pub fn label(&self) -> &'static str {
        match self {
            Self::Wav => "WAV",
            Self::Mp3 => "MP3",
            Self::M4a => "M4A",
            Self::Ogg => "OGG",
            Self::Flac => "FLAC",
        }
    }
}

/// Decoded mono floating-point audio (`-1.0..=1.0`).
#[derive(Debug, Clone, PartialEq)]
pub struct DecodedAudio {
    pub format: AudioFormat,
    pub sample_rate: u32,
    pub original_channels: u16,
    pub duration_seconds: f64,
    pub samples_mono: Vec<f32>,
}

/// Container metadata inspected from any supported audio file without full decoding.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioFileInfo {
    pub format: AudioFormat,
    pub byte_size: u64,
    pub sample_rate: Option<u32>,
    pub channels: Option<u16>,
    pub duration_seconds: Option<f64>,
    pub natively_decodable: bool,
}

/// Inspects an audio file's container header and metadata.
pub fn inspect_audio_file(path: &Path) -> Result<AudioFileInfo, ImportError> {
    if !path.exists() {
        return Err(ImportError::NotFound(path.display().to_string()));
    }
    let format = AudioFormat::from_path(path).ok_or_else(|| {
        ImportError::UnsupportedFormat(
            path.extension()
                .and_then(|e| e.to_str())
                .unwrap_or("(none)")
                .to_string(),
        )
    })?;
    let meta = fs::metadata(path).map_err(|e| ImportError::Io(e.to_string()))?;
    let byte_size = meta.len();

    match format {
        AudioFormat::Wav => {
            let reader = hound::WavReader::open(path)
                .map_err(|e| ImportError::InvalidFile(format!("WAV header error: {e}")))?;
            let spec = reader.spec();
            let channels = spec.channels.max(1);
            let total_frames = reader.len() as f64 / channels as f64;
            let duration = if spec.sample_rate > 0 {
                total_frames / spec.sample_rate as f64
            } else {
                0.0
            };
            Ok(AudioFileInfo {
                format,
                byte_size,
                sample_rate: Some(spec.sample_rate),
                channels: Some(spec.channels),
                duration_seconds: Some(duration),
                natively_decodable: true,
            })
        }
        AudioFormat::Flac => {
            let bytes = fs::read(path).map_err(|e| ImportError::Io(e.to_string()))?;
            if bytes.len() < 4 || &bytes[0..4] != b"fLaC" {
                return Err(ImportError::InvalidFile(
                    "File does not start with FLAC magic header (fLaC)".to_string(),
                ));
            }
            let (sample_rate, channels, duration) = parse_flac_streaminfo(&bytes);
            Ok(AudioFileInfo {
                format,
                byte_size,
                sample_rate,
                channels,
                duration_seconds: duration,
                natively_decodable: false,
            })
        }
        AudioFormat::Mp3 => {
            let bytes = read_header_bytes(path, 16)?;
            let valid_id3 = bytes.len() >= 3 && &bytes[0..3] == b"ID3";
            let valid_sync = bytes.len() >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0;
            if !valid_id3 && !valid_sync {
                return Err(ImportError::InvalidFile(
                    "File does not have an ID3 tag or MP3 frame sync header".to_string(),
                ));
            }
            Ok(AudioFileInfo {
                format,
                byte_size,
                sample_rate: None,
                channels: None,
                duration_seconds: None,
                natively_decodable: false,
            })
        }
        AudioFormat::M4a => {
            let bytes = read_header_bytes(path, 16)?;
            if bytes.len() < 8 || &bytes[4..8] != b"ftyp" {
                return Err(ImportError::InvalidFile(
                    "File does not contain an ISO BMFF 'ftyp' box for M4A".to_string(),
                ));
            }
            Ok(AudioFileInfo {
                format,
                byte_size,
                sample_rate: None,
                channels: None,
                duration_seconds: None,
                natively_decodable: false,
            })
        }
        AudioFormat::Ogg => {
            let bytes = read_header_bytes(path, 16)?;
            if bytes.len() < 4 || &bytes[0..4] != b"OggS" {
                return Err(ImportError::InvalidFile(
                    "File does not start with Ogg container header (OggS)".to_string(),
                ));
            }
            Ok(AudioFileInfo {
                format,
                byte_size,
                sample_rate: None,
                channels: None,
                duration_seconds: None,
                natively_decodable: false,
            })
        }
    }
}

/// Decodes a WAV file natively via `hound` into mono `f32` samples (`-1.0..=1.0`).
pub fn decode_wav(path: &Path) -> Result<DecodedAudio, ImportError> {
    if !path.exists() {
        return Err(ImportError::NotFound(path.display().to_string()));
    }
    let mut reader = hound::WavReader::open(path)
        .map_err(|e| ImportError::InvalidFile(format!("Failed to open WAV: {e}")))?;
    let spec = reader.spec();
    let channels = spec.channels.max(1) as usize;
    let sample_rate = spec.sample_rate;
    if sample_rate == 0 {
        return Err(ImportError::InvalidFile("WAV sample rate is 0".to_string()));
    }

    let interleaved: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => reader
            .samples::<f32>()
            .map(|s| s.map_err(|e| ImportError::InvalidFile(e.to_string())))
            .collect::<Result<Vec<_>, _>>()?,
        hound::SampleFormat::Int => {
            let max_val = match spec.bits_per_sample {
                0..=8 => i8::MAX as f32,
                9..=16 => i16::MAX as f32,
                17..=24 => ((1i32 << 23) - 1) as f32,
                _ => i32::MAX as f32,
            };
            reader
                .samples::<i32>()
                .map(|s| {
                    s.map(|v| (v as f32 / max_val).clamp(-1.0, 1.0))
                        .map_err(|e| ImportError::InvalidFile(e.to_string()))
                })
                .collect::<Result<Vec<_>, _>>()?
        }
    };

    let samples_mono: Vec<f32> = if channels == 1 {
        interleaved
    } else {
        interleaved
            .chunks_exact(channels)
            .map(|frame| frame.iter().copied().sum::<f32>() / channels as f32)
            .collect()
    };

    let duration_seconds = samples_mono.len() as f64 / sample_rate as f64;
    Ok(DecodedAudio {
        format: AudioFormat::Wav,
        sample_rate,
        original_channels: spec.channels,
        duration_seconds,
        samples_mono,
    })
}

/// Decodes a supported audio file. WAV is decoded natively; MP3/M4A/OGG/FLAC use
/// `external_decoder` if supplied, otherwise return a graceful codec error after
/// validating the file header.
pub fn decode_audio_file<D>(
    path: &Path,
    external_decoder: Option<D>,
) -> Result<DecodedAudio, ImportError>
where
    D: FnOnce(&Path, AudioFormat) -> Result<DecodedAudio, ImportError>,
{
    let info = inspect_audio_file(path)?;
    match info.format {
        AudioFormat::Wav => decode_wav(path),
        other => {
            if let Some(decoder) = external_decoder {
                decoder(path, other)
            } else {
                Err(ImportError::CodecRequiresExternalDecoder {
                    format: other,
                    detail: format!(
                        "Validated {} file ({} bytes). Convert to WAV or supply a Media Foundation / ffmpeg decoder.",
                        other.label(),
                        info.byte_size
                    ),
                })
            }
        }
    }
}

/// Linearly resamples mono audio from `from_rate` to `to_rate` (e.g. 16,000 Hz for Parakeet).
pub fn resample_mono(samples: &[f32], from_rate: u32, to_rate: u32) -> Vec<f32> {
    if samples.is_empty() || from_rate == 0 || to_rate == 0 || from_rate == to_rate {
        return samples.to_vec();
    }
    let ratio = from_rate as f64 / to_rate as f64;
    let out_len = ((samples.len() as f64) / ratio).round().max(1.0) as usize;
    let mut out = Vec::with_capacity(out_len);
    let last_idx = samples.len() - 1;
    for i in 0..out_len {
        let src_pos = i as f64 * ratio;
        let idx = (src_pos.floor() as usize).min(last_idx);
        let next = (idx + 1).min(last_idx);
        let frac = (src_pos - idx as f64) as f32;
        out.push(samples[idx] * (1.0 - frac) + samples[next] * frac);
    }
    out
}

/// Imports an audio file into `DataStore` + `ArchiveWriter` using a caller-supplied
/// transcriber closure (`Fn(&[f32], u32) -> Result<String, ImportError>`), reporting
/// progress via `on_progress`.
pub fn import_audio_file<T, P>(
    path: &Path,
    store: &DataStore,
    archive: &ArchiveWriter,
    transcribe: T,
    mut on_progress: P,
) -> Result<ImportResult, ImportError>
where
    T: FnOnce(&DecodedAudio) -> Result<String, ImportError>,
    P: FnMut(ImportProgress),
{
    let source = "audioFile".to_string();
    on_progress(ImportProgress {
        source: source.clone(),
        phase: "reading".to_string(),
        done: 0,
        total: Some(1),
    });

    let key = format!("audio:{}", path.to_string_lossy().to_lowercase());
    let id = stable_import_uuid(&key).to_string();
    if store
        .get_meeting(&id)
        .map_err(|e| ImportError::Persistence(e.to_string()))?
        .is_some()
    {
        return Ok(ImportResult {
            imported: 0,
            skipped: 1,
        });
    }

    let decoded = decode_audio_file::<fn(&Path, AudioFormat) -> Result<DecodedAudio, ImportError>>(
        path, None,
    )?;

    on_progress(ImportProgress {
        source: source.clone(),
        phase: "transcribing".to_string(),
        done: 0,
        total: Some(1),
    });
    let transcript_text = transcribe(&decoded)?;
    let word_count = transcript_text.split_whitespace().count() as i64;
    let title = path
        .file_stem()
        .and_then(|s| s.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Imported Audio")
        .to_string();

    let started_at = Utc::now();
    let ended_at = started_at
        + chrono::Duration::milliseconds((decoded.duration_seconds * 1000.0).round() as i64);

    let transcript_md = if transcript_text.trim().starts_with("**") {
        transcript_text.trim().to_string()
    } else {
        format!("**Speaker** (0:00)\n{}\n", transcript_text.trim())
    };

    let meeting = MeetingRecord {
        id,
        title,
        started_at: started_at.to_rfc3339(),
        ended_at: Some(ended_at.to_rfc3339()),
        scheduled_start: None,
        scheduled_end: None,
        duration_seconds: decoded.duration_seconds,
        word_count,
        app_name: Some("Imported Audio".to_string()),
        conferencing_url: None,
        organizer: None,
        calendar_name: None,
        location: None,
        calendar_account: None,
        is_recurring: false,
        summary: None,
        enhanced_notes: None,
        user_notes: None,
        post_meeting_notes: None,
        action_items: vec![],
        bookmarks: vec![],
        people: vec![],
        transcript_md: Some(transcript_md),
        refined_transcript_md: None,
        speaker_aliases: HashMap::new(),
        has_audio: true,
        audio_path: Some(path.display().to_string()),
        folder_id: None,
        pinned: false,
        template_id: None,
        active_jsonl_path: None,
        tags: vec![],
        enhanced_notes_engine: None,
        calendar_event_id: None,
        screen_scenes: Vec::new(),
    };

    on_progress(ImportProgress {
        source: source.clone(),
        phase: "saving".to_string(),
        done: 0,
        total: Some(1),
    });
    store
        .insert_meeting(&meeting)
        .map_err(|e| ImportError::Persistence(e.to_string()))?;
    archive
        .write_meeting(&meeting)
        .map_err(|e| ImportError::Persistence(e.to_string()))?;

    on_progress(ImportProgress {
        source,
        phase: "saving".to_string(),
        done: 1,
        total: Some(1),
    });

    Ok(ImportResult {
        imported: 1,
        skipped: 0,
    })
}

fn read_header_bytes(path: &Path, max_len: usize) -> Result<Vec<u8>, ImportError> {
    use std::io::Read;
    let mut file = fs::File::open(path).map_err(|e| ImportError::Io(e.to_string()))?;
    let mut buf = vec![0u8; max_len];
    let n = file.read(&mut buf).map_err(|e| ImportError::Io(e.to_string()))?;
    buf.truncate(n);
    Ok(buf)
}

/// Extracts sample rate, channel count, and duration from a FLAC STREAMINFO metadata block.
fn parse_flac_streaminfo(bytes: &[u8]) -> (Option<u32>, Option<u16>, Option<f64>) {
    // 4-byte "fLaC" + 4-byte block header + 34-byte STREAMINFO = 42 bytes minimum.
    if bytes.len() < 42 {
        return (None, None, None);
    }
    let block_type = bytes[4] & 0x7F;
    if block_type != 0 {
        return (None, None, None);
    }
    let info = &bytes[8..42];
    // Bytes 10..18 of STREAMINFO hold:
    // - 20 bits sample rate
    // - 3 bits (channels - 1)
    // - 5 bits (bits_per_sample - 1)
    // - 36 bits total_samples
    let sample_rate = ((info[10] as u32) << 12)
        | ((info[11] as u32) << 4)
        | ((info[12] as u32) >> 4);
    let channels = (((info[12] >> 1) & 0x07) as u16) + 1;
    let total_samples: u64 = (((info[13] & 0x0F) as u64) << 32)
        | ((info[14] as u64) << 24)
        | ((info[15] as u64) << 16)
        | ((info[16] as u64) << 8)
        | (info[17] as u64);

    let duration = if sample_rate > 0 && total_samples > 0 {
        Some(total_samples as f64 / sample_rate as f64)
    } else {
        None
    };
    (
        (sample_rate > 0).then_some(sample_rate),
        Some(channels),
        duration,
    )
}

// ---------------------------------------------------------------------------
// Transcript Importer (.txt, .md, .srt, .vtt, .json)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TranscriptFormat {
    Txt,
    Md,
    Srt,
    Vtt,
    Json,
}

impl TranscriptFormat {
    pub fn from_path(path: &Path) -> Option<Self> {
        let ext = path.extension()?.to_str()?.to_ascii_lowercase();
        match ext.as_str() {
            "txt" => Some(Self::Txt),
            "md" | "markdown" => Some(Self::Md),
            "srt" => Some(Self::Srt),
            "vtt" => Some(Self::Vtt),
            "json" => Some(Self::Json),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptTurn {
    pub speaker: String,
    pub start_seconds: f64,
    pub end_seconds: Option<f64>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ParsedTranscript {
    pub title: String,
    pub started_at: Option<String>,
    pub duration_seconds: f64,
    pub word_count: i64,
    pub people: Vec<Person>,
    pub summary: Option<String>,
    pub turns: Vec<TranscriptTurn>,
    pub markdown: String,
}

/// Parses a transcript file (`.txt`, `.md`, `.srt`, `.vtt`, `.json`) from disk.
pub fn parse_transcript_file(path: &Path) -> Result<ParsedTranscript, ImportError> {
    if !path.exists() {
        return Err(ImportError::NotFound(path.display().to_string()));
    }
    let format = TranscriptFormat::from_path(path).ok_or_else(|| {
        ImportError::UnsupportedFormat(
            path.extension()
                .and_then(|e| e.to_str())
                .unwrap_or("(none)")
                .to_string(),
        )
    })?;
    let content = fs::read_to_string(path).map_err(|e| ImportError::Io(e.to_string()))?;
    let fallback_title = path
        .file_stem()
        .and_then(|s| s.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("Imported Transcript");

    parse_transcript_str(&content, format, fallback_title)
}

/// Parses transcript content for a given [`TranscriptFormat`].
pub fn parse_transcript_str(
    content: &str,
    format: TranscriptFormat,
    fallback_title: &str,
) -> Result<ParsedTranscript, ImportError> {
    let cleaned = content.trim_start_matches('\u{FEFF}');
    match format {
        TranscriptFormat::Txt => parse_txt(cleaned, fallback_title),
        TranscriptFormat::Md => parse_md(cleaned, fallback_title),
        TranscriptFormat::Srt => parse_srt(cleaned, fallback_title),
        TranscriptFormat::Vtt => parse_vtt(cleaned, fallback_title),
        TranscriptFormat::Json => parse_json(cleaned, fallback_title),
    }
}

/// Imports one or more transcript files into `DataStore` + `ArchiveWriter` with
/// progress notifications (`reading` -> `saving`). Idempotent by file path + content hash.
pub fn import_transcript_files<P>(
    paths: &[&Path],
    store: &DataStore,
    archive: &ArchiveWriter,
    mut on_progress: P,
) -> Result<ImportResult, ImportError>
where
    P: FnMut(ImportProgress),
{
    let source = "transcriptFile".to_string();
    let total = paths.len();
    let mut imported = 0usize;
    let mut skipped = 0usize;

    for (index, path) in paths.iter().enumerate() {
        on_progress(ImportProgress {
            source: source.clone(),
            phase: "reading".to_string(),
            done: index,
            total: Some(total),
        });

        let parsed = parse_transcript_file(path)?;
        let dedupe_key = format!(
            "transcript:{}:{}",
            path.file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_lowercase(),
            hex::encode(Sha256::digest(parsed.markdown.as_bytes()))
        );
        let id = stable_import_uuid(&dedupe_key).to_string();
        if store
            .get_meeting(&id)
            .map_err(|e| ImportError::Persistence(e.to_string()))?
            .is_some()
        {
            skipped += 1;
            continue;
        }

        let started_at = parsed
            .started_at
            .clone()
            .unwrap_or_else(|| Utc::now().to_rfc3339());
        let ended_at = DateTime::parse_from_rfc3339(&started_at)
            .ok()
            .map(|dt| {
                (dt.with_timezone(&Utc)
                    + chrono::Duration::milliseconds((parsed.duration_seconds * 1000.0).round() as i64))
                .to_rfc3339()
            });

        let meeting = MeetingRecord {
            id,
            title: parsed.title,
            started_at,
            ended_at,
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: parsed.duration_seconds,
            word_count: parsed.word_count,
            app_name: Some("Imported Transcript".to_string()),
            conferencing_url: None,
            organizer: None,
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: parsed.summary,
            enhanced_notes: None,
            user_notes: None,
            post_meeting_notes: None,
            action_items: vec![],
            bookmarks: vec![],
            people: parsed.people,
            transcript_md: Some(parsed.markdown),
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: vec![],
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        };

        on_progress(ImportProgress {
            source: source.clone(),
            phase: "saving".to_string(),
            done: index,
            total: Some(total),
        });
        store
            .insert_meeting(&meeting)
            .map_err(|e| ImportError::Persistence(e.to_string()))?;
        archive
            .write_meeting(&meeting)
            .map_err(|e| ImportError::Persistence(e.to_string()))?;
        imported += 1;
    }

    on_progress(ImportProgress {
        source,
        phase: "saving".to_string(),
        done: total,
        total: Some(total),
    });

    Ok(ImportResult { imported, skipped })
}

// ---------------------------------------------------------------------------
// Format parsers
// ---------------------------------------------------------------------------

fn parse_txt(content: &str, fallback_title: &str) -> Result<ParsedTranscript, ImportError> {
    let mut turns: Vec<TranscriptTurn> = Vec::new();
    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let (ts, rest) = strip_leading_bracket_timestamp(line);
        if let Some((speaker, body)) = split_speaker_prefix(rest) {
            turns.push(TranscriptTurn {
                speaker: speaker.to_string(),
                start_seconds: ts.unwrap_or(0.0),
                end_seconds: None,
                text: body.to_string(),
            });
        } else if let Some(last) = turns.last_mut() {
            if ts.is_none() {
                last.text.push(' ');
                last.text.push_str(rest);
                continue;
            }
            turns.push(TranscriptTurn {
                speaker: "Speaker".to_string(),
                start_seconds: ts.unwrap_or(0.0),
                end_seconds: None,
                text: rest.to_string(),
            });
        } else {
            turns.push(TranscriptTurn {
                speaker: "Speaker".to_string(),
                start_seconds: ts.unwrap_or(0.0),
                end_seconds: None,
                text: rest.to_string(),
            });
        }
    }

    if turns.is_empty() {
        return Err(ImportError::InvalidFile(
            "TXT transcript file is empty".to_string(),
        ));
    }

    Ok(finalize_parsed_transcript(
        fallback_title.to_string(),
        None,
        None,
        Vec::new(),
        turns,
    ))
}

fn parse_md(content: &str, fallback_title: &str) -> Result<ParsedTranscript, ImportError> {
    let (frontmatter, body) = split_yaml_frontmatter(content);
    let mut title = frontmatter
        .get("title")
        .cloned()
        .unwrap_or_else(|| fallback_title.to_string());
    let started_at = frontmatter.get("date").cloned();
    let mut turns: Vec<TranscriptTurn> = Vec::new();

    let mut current_speaker: Option<(String, f64)> = None;
    let mut buffer: Vec<String> = Vec::new();

    let flush = |current: &mut Option<(String, f64)>, buf: &mut Vec<String>, out: &mut Vec<TranscriptTurn>| {
        if let Some((speaker, start)) = current.take() {
            let text = buf.join(" ").trim().to_string();
            buf.clear();
            if !text.is_empty() {
                out.push(TranscriptTurn {
                    speaker,
                    start_seconds: start,
                    end_seconds: None,
                    text,
                });
            }
        }
    };

    for raw_line in body.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(h1) = line.strip_prefix("# ") {
            if title == fallback_title && !h1.trim().is_empty() {
                title = h1.trim().to_string();
            }
            continue;
        }
        if line.starts_with("## ") {
            flush(&mut current_speaker, &mut buffer, &mut turns);
            continue;
        }
        if let Some((speaker, secs)) = parse_resonant_turn_header(line) {
            flush(&mut current_speaker, &mut buffer, &mut turns);
            current_speaker = Some((speaker, secs));
            continue;
        }
        if current_speaker.is_some() {
            buffer.push(line.to_string());
        } else if let Some((speaker, text)) = split_speaker_prefix(line) {
            turns.push(TranscriptTurn {
                speaker: speaker.to_string(),
                start_seconds: 0.0,
                end_seconds: None,
                text: text.to_string(),
            });
        } else {
            turns.push(TranscriptTurn {
                speaker: "Speaker".to_string(),
                start_seconds: 0.0,
                end_seconds: None,
                text: line.to_string(),
            });
        }
    }
    flush(&mut current_speaker, &mut buffer, &mut turns);

    if turns.is_empty() {
        return Err(ImportError::InvalidFile(
            "Markdown transcript has no content".to_string(),
        ));
    }

    Ok(finalize_parsed_transcript(
        title,
        started_at,
        None,
        Vec::new(),
        turns,
    ))
}

fn parse_srt(content: &str, fallback_title: &str) -> Result<ParsedTranscript, ImportError> {
    let normalized = content.replace("\r\n", "\n").replace('\r', "\n");
    let mut turns: Vec<TranscriptTurn> = Vec::new();

    for block in normalized.split("\n\n") {
        let lines: Vec<&str> = block
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .collect();
        if lines.is_empty() {
            continue;
        }
        let timing_idx = match lines.iter().position(|l| l.contains("-->")) {
            Some(i) => i,
            None => continue,
        };
        let Some((start, end)) = parse_cue_timing(lines[timing_idx]) else {
            continue;
        };
        let raw_text = lines[timing_idx + 1..].join(" ");
        let cleaned = strip_html_tags(&raw_text);
        let trimmed = cleaned.trim();
        if trimmed.is_empty() {
            continue;
        }
        let (speaker, body) = match split_speaker_prefix(trimmed) {
            Some((s, b)) => (s.to_string(), b.to_string()),
            None => ("Speaker".to_string(), trimmed.to_string()),
        };
        turns.push(TranscriptTurn {
            speaker,
            start_seconds: start,
            end_seconds: Some(end),
            text: body,
        });
    }

    if turns.is_empty() {
        return Err(ImportError::InvalidFile(
            "No valid SRT subtitle cues found".to_string(),
        ));
    }

    Ok(finalize_parsed_transcript(
        fallback_title.to_string(),
        None,
        None,
        Vec::new(),
        turns,
    ))
}

fn parse_vtt(content: &str, fallback_title: &str) -> Result<ParsedTranscript, ImportError> {
    let normalized = content.replace("\r\n", "\n").replace('\r', "\n");
    let mut turns: Vec<TranscriptTurn> = Vec::new();

    for block in normalized.split("\n\n") {
        let lines: Vec<&str> = block
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .collect();
        if lines.is_empty() {
            continue;
        }
        let first = lines[0];
        if first.starts_with("WEBVTT")
            || first.starts_with("NOTE")
            || first.starts_with("STYLE")
            || first.starts_with("REGION")
        {
            continue;
        }
        let timing_idx = match lines.iter().position(|l| l.contains("-->")) {
            Some(i) => i,
            None => continue,
        };
        let Some((start, end)) = parse_cue_timing(lines[timing_idx]) else {
            continue;
        };
        let raw_text = lines[timing_idx + 1..].join(" ");
        let (vtt_speaker, without_v) = extract_vtt_voice_tag(&raw_text);
        let cleaned = strip_html_tags(&without_v);
        let trimmed = cleaned.trim();
        if trimmed.is_empty() {
            continue;
        }
        let (speaker, body) = if let Some(s) = vtt_speaker {
            (s, trimmed.to_string())
        } else if let Some((s, b)) = split_speaker_prefix(trimmed) {
            (s.to_string(), b.to_string())
        } else {
            ("Speaker".to_string(), trimmed.to_string())
        };
        turns.push(TranscriptTurn {
            speaker,
            start_seconds: start,
            end_seconds: Some(end),
            text: body,
        });
    }

    if turns.is_empty() {
        return Err(ImportError::InvalidFile(
            "No valid WebVTT cues found".to_string(),
        ));
    }

    Ok(finalize_parsed_transcript(
        fallback_title.to_string(),
        None,
        None,
        Vec::new(),
        turns,
    ))
}

fn parse_json(content: &str, fallback_title: &str) -> Result<ParsedTranscript, ImportError> {
    let root: Value = serde_json::from_str(content)
        .map_err(|e| ImportError::InvalidFile(format!("Invalid JSON: {e}")))?;

    let mut title = fallback_title.to_string();
    let mut started_at: Option<String> = None;
    let mut summary: Option<String> = None;
    let mut people: Vec<Person> = Vec::new();
    let mut explicit_duration: Option<f64> = None;

    let segment_array: Option<&Vec<Value>> = if let Some(arr) = root.as_array() {
        Some(arr)
    } else if let Some(obj) = root.as_object() {
        if let Some(t) = obj.get("title").and_then(Value::as_str).map(str::trim) {
            if !t.is_empty() {
                title = t.to_string();
            }
        }
        started_at = obj
            .get("startedAt")
            .or_else(|| obj.get("date"))
            .or_else(|| obj.get("createdAt"))
            .and_then(Value::as_str)
            .map(str::to_string);
        summary = obj
            .get("summary")
            .and_then(|v| {
                v.as_str()
                    .map(str::to_string)
                    .or_else(|| v.get("overview").and_then(Value::as_str).map(str::to_string))
            })
            .filter(|s| !s.trim().is_empty());
        explicit_duration = obj
            .get("durationSeconds")
            .or_else(|| obj.get("duration"))
            .and_then(Value::as_f64);

        if let Some(att) = obj
            .get("people")
            .or_else(|| obj.get("attendees"))
            .or_else(|| obj.get("participants"))
            .and_then(Value::as_array)
        {
            for item in att {
                if let Some(s) = item.as_str() {
                    if s.contains('@') {
                        people.push(Person {
                            name: None,
                            email: Some(s.to_string()),
                        });
                    } else {
                        people.push(Person {
                            name: Some(s.to_string()),
                            email: None,
                        });
                    }
                } else if let Some(m) = item.as_object() {
                    let name = m
                        .get("name")
                        .or_else(|| m.get("displayName"))
                        .and_then(Value::as_str)
                        .map(str::to_string);
                    let email = m.get("email").and_then(Value::as_str).map(str::to_string);
                    if name.is_some() || email.is_some() {
                        people.push(Person { name, email });
                    }
                }
            }
        }

        obj.get("segments")
            .or_else(|| obj.get("utterances"))
            .or_else(|| obj.get("sentences"))
            .or_else(|| obj.get("turns"))
            .and_then(Value::as_array)
    } else {
        None
    };

    let mut turns: Vec<TranscriptTurn> = Vec::new();
    if let Some(arr) = segment_array {
        for seg in arr {
            let Some(m) = seg.as_object() else {
                continue;
            };
            let text = m
                .get("text")
                .or_else(|| m.get("transcript"))
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("");
            if text.is_empty() {
                continue;
            }
            let speaker = m
                .get("speaker")
                .or_else(|| m.get("speaker_name"))
                .or_else(|| m.get("speakerName"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Speaker")
                .to_string();
            let start = m
                .get("start")
                .or_else(|| m.get("start_time"))
                .or_else(|| m.get("startSeconds"))
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let end = m
                .get("end")
                .or_else(|| m.get("end_time"))
                .or_else(|| m.get("endSeconds"))
                .and_then(Value::as_f64);
            turns.push(TranscriptTurn {
                speaker,
                start_seconds: start.max(0.0),
                end_seconds: end.map(|e| e.max(0.0)),
                text: text.to_string(),
            });
        }
    } else if let Some(obj) = root.as_object() {
        if let Some(text) = obj
            .get("transcript")
            .or_else(|| obj.get("text"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            turns.push(TranscriptTurn {
                speaker: "Speaker".to_string(),
                start_seconds: 0.0,
                end_seconds: explicit_duration,
                text: text.to_string(),
            });
        }
    }

    if turns.is_empty() {
        return Err(ImportError::InvalidFile(
            "JSON transcript contained no segments or text".to_string(),
        ));
    }

    let mut parsed = finalize_parsed_transcript(title, started_at, summary, people, turns);
    if let Some(dur) = explicit_duration {
        if dur > parsed.duration_seconds {
            parsed.duration_seconds = dur;
        }
    }
    Ok(parsed)
}

fn finalize_parsed_transcript(
    title: String,
    started_at: Option<String>,
    summary: Option<String>,
    people: Vec<Person>,
    turns: Vec<TranscriptTurn>,
) -> ParsedTranscript {
    let mut duration_seconds = 0.0f64;
    let mut word_count = 0i64;
    let mut markdown = String::new();

    // Merge consecutive turns from the same speaker when rendering Resonant markdown.
    let mut current_speaker: Option<String> = None;
    let mut current_start = 0.0f64;
    let mut buffer: Vec<String> = Vec::new();

    let flush = |spk: &mut Option<String>, start: f64, buf: &mut Vec<String>, md: &mut String| {
        if let Some(speaker) = spk.take() {
            if !buf.is_empty() {
                let total = start.max(0.0) as u64;
                md.push_str(&format!(
                    "**{}** ({}:{:02})\n{}\n\n",
                    speaker,
                    total / 60,
                    total % 60,
                    buf.join(" ")
                ));
                buf.clear();
            }
        }
    };

    for turn in &turns {
        word_count += turn.text.split_whitespace().count() as i64;
        let end_candidate = turn.end_seconds.unwrap_or(turn.start_seconds);
        if end_candidate > duration_seconds {
            duration_seconds = end_candidate;
        }
        if current_speaker.as_deref() != Some(turn.speaker.as_str()) {
            flush(&mut current_speaker, current_start, &mut buffer, &mut markdown);
            current_speaker = Some(turn.speaker.clone());
            current_start = turn.start_seconds;
        }
        buffer.push(turn.text.clone());
    }
    flush(&mut current_speaker, current_start, &mut buffer, &mut markdown);

    ParsedTranscript {
        title,
        started_at,
        duration_seconds,
        word_count,
        people,
        summary,
        turns,
        markdown: markdown.trim_end().to_string(),
    }
}

// ---------------------------------------------------------------------------
// Low-level parsing helpers
// ---------------------------------------------------------------------------

fn strip_leading_bracket_timestamp(line: &str) -> (Option<f64>, &str) {
    if let Some(rest) = line.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            let inside = &rest[..end];
            if let Some(secs) = parse_timestamp_seconds(inside) {
                return (Some(secs), rest[end + 1..].trim());
            }
        }
    }
    (None, line)
}

fn split_speaker_prefix(line: &str) -> Option<(&str, &str)> {
    let (candidate, rest) = line.split_once(':')?;
    let speaker = candidate.trim();
    let body = rest.trim();
    // Avoid misclassifying URLs ("https://...") or long sentences as speaker names.
    if speaker.is_empty()
        || body.is_empty()
        || body.starts_with("//")
        || speaker.len() > 40
        || speaker.split_whitespace().count() > 4
    {
        return None;
    }
    Some((speaker, body))
}

fn parse_resonant_turn_header(line: &str) -> Option<(String, f64)> {
    let rest = line.strip_prefix("**")?;
    let (speaker, after) = rest.split_once("**")?;
    let speaker = speaker.trim();
    if speaker.is_empty() {
        return None;
    }
    let after = after.trim();
    let secs = after
        .strip_prefix('(')
        .and_then(|s| s.strip_suffix(')'))
        .and_then(parse_timestamp_seconds)
        .unwrap_or(0.0);
    Some((speaker.to_string(), secs))
}

fn split_yaml_frontmatter(content: &str) -> (HashMap<String, String>, &str) {
    let mut map = HashMap::new();
    let Some(rest) = content
        .strip_prefix("---\r\n")
        .or_else(|| content.strip_prefix("---\n"))
    else {
        return (map, content);
    };
    let Some(end_idx) = rest.find("\n---") else {
        return (map, content);
    };
    let fm_block = &rest[..end_idx];
    for line in fm_block.lines() {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_lowercase();
            let val = v.trim().trim_matches('"').trim_matches('\'').to_string();
            if !key.is_empty() && !val.is_empty() {
                map.insert(key, val);
            }
        }
    }
    let after_marker = &rest[end_idx + 4..];
    let body = after_marker
        .strip_prefix("\r\n")
        .or_else(|| after_marker.strip_prefix('\n'))
        .unwrap_or(after_marker);
    (map, body)
}

fn parse_cue_timing(line: &str) -> Option<(f64, f64)> {
    let (lhs, rhs) = line.split_once("-->")?;
    let start = parse_timestamp_seconds(lhs.trim())?;
    // WebVTT allows cue settings after end time (e.g., "00:01:02.000 align:start").
    let end_token = rhs.trim().split_whitespace().next()?;
    let end = parse_timestamp_seconds(end_token)?;
    Some((start, end))
}

fn parse_timestamp_seconds(raw: &str) -> Option<f64> {
    let normalized = raw.trim().replace(',', ".");
    let parts: Vec<&str> = normalized.split(':').collect();
    match parts.len() {
        2 => {
            let m: f64 = parts[0].parse().ok()?;
            let s: f64 = parts[1].parse().ok()?;
            Some(m * 60.0 + s)
        }
        3 => {
            let h: f64 = parts[0].parse().ok()?;
            let m: f64 = parts[1].parse().ok()?;
            let s: f64 = parts[2].parse().ok()?;
            Some(h * 3600.0 + m * 60.0 + s)
        }
        _ => None,
    }
}

fn extract_vtt_voice_tag(raw: &str) -> (Option<String>, String) {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("<v ") {
        if let Some(close) = rest.find('>') {
            let speaker = rest[..close].trim().to_string();
            let body = rest[close + 1..].replace("</v>", "");
            if !speaker.is_empty() {
                return (Some(speaker), body);
            }
        }
    }
    (None, raw.to_string())
}

fn strip_html_tags(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut in_tag = false;
    for ch in input.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            c if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::paths::AppPaths;
    use tempfile::TempDir;

    fn write_test_wav(path: &Path, sample_rate: u32, channels: u16, frames: usize) {
        let spec = hound::WavSpec {
            channels,
            sample_rate,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        let mut writer = hound::WavWriter::create(path, spec).unwrap();
        for i in 0..frames {
            let sample = (((i as f32) * 0.05).sin() * i16::MAX as f32) as i16;
            for _ in 0..channels {
                writer.write_sample(sample).unwrap();
            }
        }
        writer.finalize().unwrap();
    }

    #[test]
    fn wav_decode_resample_and_audio_import_with_progress() {
        let tmp = TempDir::new().unwrap();
        let wav_path = tmp.path().join("standup.wav");
        write_test_wav(&wav_path, 48_000, 2, 48_000); // 1.0s stereo

        let decoded = decode_wav(&wav_path).unwrap();
        assert_eq!(decoded.sample_rate, 48_000);
        assert_eq!(decoded.original_channels, 2);
        assert_eq!(decoded.samples_mono.len(), 48_000);
        assert!((decoded.duration_seconds - 1.0).abs() < 1e-3);

        let resampled = resample_mono(&decoded.samples_mono, 48_000, 16_000);
        assert_eq!(resampled.len(), 16_000);

        let paths = AppPaths::from_root(tmp.path().join("data"));
        let store = DataStore::open(&paths.db_path).unwrap();
        let archive = ArchiveWriter::new(paths);

        let mut phases = Vec::new();
        let res = import_audio_file(
            &wav_path,
            &store,
            &archive,
            |_audio| Ok("Hello from Parakeet DirectML".to_string()),
            |p| phases.push(p.phase),
        )
        .unwrap();
        assert_eq!(res, ImportResult { imported: 1, skipped: 0 });
        assert_eq!(phases, vec!["reading", "transcribing", "saving", "saving"]);
        assert_eq!(store.count_completed_meetings().unwrap(), 1);

        // Idempotent re-import skips duplicate.
        let res2 = import_audio_file(
            &wav_path,
            &store,
            &archive,
            |_| Ok("Should not run".to_string()),
            |_| {},
        )
        .unwrap();
        assert_eq!(res2, ImportResult { imported: 0, skipped: 1 });
    }

    #[test]
    fn compressed_audio_formats_report_gracefully() {
        let tmp = TempDir::new().unwrap();

        let mp3 = tmp.path().join("clip.mp3");
        fs::write(&mp3, b"ID3\x04\x00\x00\x00\x00\x00\x00").unwrap();
        let err = decode_audio_file::<fn(&Path, AudioFormat) -> Result<DecodedAudio, ImportError>>(
            &mp3, None,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            ImportError::CodecRequiresExternalDecoder {
                format: AudioFormat::Mp3,
                ..
            }
        ));

        let ogg = tmp.path().join("clip.ogg");
        fs::write(&ogg, b"OggS\x00\x02\x00\x00").unwrap();
        assert_eq!(inspect_audio_file(&ogg).unwrap().format, AudioFormat::Ogg);

        let m4a = tmp.path().join("clip.m4a");
        fs::write(&m4a, b"\x00\x00\x00\x18ftypM4A ").unwrap();
        assert_eq!(inspect_audio_file(&m4a).unwrap().format, AudioFormat::M4a);

        let flac = tmp.path().join("clip.flac");
        let mut flac_bytes = vec![0u8; 42];
        flac_bytes[0..4].copy_from_slice(b"fLaC");
        flac_bytes[4] = 0x80; // last metadata block, type 0 = STREAMINFO
        // Encode 16000 Hz (0x03E80) in info[10..13] (bytes 18..21)
        flac_bytes[18] = 0x03;
        flac_bytes[19] = 0xE8;
        flac_bytes[20] = 0x00; // channels = 1 (0+1)
        flac_bytes[25] = 0x40; // total_samples = 64
        fs::write(&flac, &flac_bytes).unwrap();
        let flac_info = inspect_audio_file(&flac).unwrap();
        assert_eq!(flac_info.format, AudioFormat::Flac);
        assert_eq!(flac_info.sample_rate, Some(16_000));
        assert_eq!(flac_info.channels, Some(1));
    }

    #[test]
    fn parse_all_five_transcript_formats_and_import() {
        let srt = "1\n00:00:01,000 --> 00:00:04,500\n<i>Alice:</i> Welcome everyone.\n\n2\n00:00:05,000 --> 00:00:09,000\nBob: Thanks Alice.\n";
        let parsed_srt = parse_transcript_str(srt, TranscriptFormat::Srt, "sync").unwrap();
        assert_eq!(parsed_srt.turns.len(), 2);
        assert_eq!(parsed_srt.turns[0].speaker, "Alice");
        assert!((parsed_srt.duration_seconds - 9.0).abs() < 1e-6);
        assert!(parsed_srt.markdown.contains("**Alice** (0:01)"));

        let vtt = "WEBVTT\n\nNOTE header comment\n\n00:02.000 --> 00:06.500 align:start\n<v Carol>Let's ship it.</v>\n";
        let parsed_vtt = parse_transcript_str(vtt, TranscriptFormat::Vtt, "demo").unwrap();
        assert_eq!(parsed_vtt.turns.len(), 1);
        assert_eq!(parsed_vtt.turns[0].speaker, "Carol");
        assert_eq!(parsed_vtt.turns[0].text, "Let's ship it.");

        let txt = "[00:01:05] Dan: Checking build status.\nAll tests green.\n";
        let parsed_txt = parse_transcript_str(txt, TranscriptFormat::Txt, "notes").unwrap();
        assert_eq!(parsed_txt.turns.len(), 1);
        assert!((parsed_txt.turns[0].start_seconds - 65.0).abs() < 1e-6);
        assert!(parsed_txt.turns[0].text.contains("All tests green."));

        let md = "---\ntitle: \"Arch Review\"\ndate: \"2026-12-01T11:00:00Z\"\n---\n\n# Arch Review\n\n**Eve** (1:30)\nDirectML works great.\n";
        let parsed_md = parse_transcript_str(md, TranscriptFormat::Md, "fallback").unwrap();
        assert_eq!(parsed_md.title, "Arch Review");
        assert_eq!(parsed_md.started_at.as_deref(), Some("2026-12-01T11:00:00Z"));
        assert_eq!(parsed_md.turns[0].speaker, "Eve");

        let json_str = r#"{
            "title": "Customer Call",
            "date": "2026-12-01T12:00:00Z",
            "summary": "Positive feedback",
            "attendees": [{"name": "Frank", "email": "frank@acme.com"}],
            "sentences": [
                {"speaker_name": "Frank", "start_time": 12.0, "text": "Love the speed."}
            ]
        }"#;
        let parsed_json = parse_transcript_str(json_str, TranscriptFormat::Json, "call").unwrap();
        assert_eq!(parsed_json.title, "Customer Call");
        assert_eq!(parsed_json.people.len(), 1);
        assert_eq!(parsed_json.summary.as_deref(), Some("Positive feedback"));

        // Import into DataStore + ArchiveWriter
        let tmp = TempDir::new().unwrap();
        let file_path = tmp.path().join("call.json");
        fs::write(&file_path, json_str).unwrap();

        let paths = AppPaths::from_root(tmp.path().join("data"));
        let store = DataStore::open(&paths.db_path).unwrap();
        let archive = ArchiveWriter::new(paths);

        let mut progress_events = Vec::new();
        let result = import_transcript_files(&[file_path.as_path()], &store, &archive, |p| {
            progress_events.push(p);
        })
        .unwrap();
        assert_eq!(result, ImportResult { imported: 1, skipped: 0 });
        assert!(!progress_events.is_empty());
        assert_eq!(store.count_completed_meetings().unwrap(), 1);
    }
}
