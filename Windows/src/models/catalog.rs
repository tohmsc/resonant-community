//! Model catalog and WebUI DTOs matching `ModelRegistry.swift`,
//! `WebUIBridge+Models.swift`, `MeetingBackendDownloader.swift`, and `WebUI/src/modelCatalog.ts`.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Default local dictation speech model ID on Windows.
pub const DEFAULT_DICTATION_MODEL_ID: &str = "cohere-transcribe-2-nano-q8";
/// Default meeting transcription backend ID on Windows.
pub const DEFAULT_MEETING_BACKEND_ID: &str = "cohere2Nano";

/// Which ONNX inference engine runs a cataloged dictation/meeting model.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SttEngineKind {
    /// NVIDIA Parakeet FastConformer-TDT (`parakeet_rs::ParakeetTDT`).
    ParakeetTdt,
    /// NVIDIA Parakeet/Nemotron Unified RNNT (`parakeet_rs::ParakeetUnified`).
    ParakeetUnified,
    /// NVIDIA Nemotron streaming ASR (`parakeet_rs::Nemotron`).
    NemotronStreaming,
    /// Cohere Transcribe 2B Conformer + Transformer decoder (`parakeet_rs::CohereASR`).
    CohereTranscribe,
    /// Cohere Transcribe 2 / 2 Nano GGUF via `transcribe.cpp` (`transcribe.dll`).
    CohereTranscribe2,
    /// Qwen3 ASR catalog entry (uses Parakeet TDT local fallback on Windows when ONNX weights are absent).
    Qwen3Fallback,
}

/// One downloadable artifact belonging to a model bundle.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelFileSpec {
    /// Relative path inside the model's local directory (may include subdirectories like `onnx/...`).
    pub relative_path: String,
    /// Direct HuggingFace resolve URL for streaming/resumable download.
    pub url: String,
    /// Approximate expected byte size for progress weighting and disk-space checks.
    pub expected_bytes: u64,
    /// Optional SHA-256 hex digest when pinned.
    pub sha256: Option<String>,
}

/// Static specification of a local dictation model.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DictationModelSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub description: &'static str,
    pub size_bytes: u64,
    pub model_url: &'static str,
    pub maker: &'static str,
    pub engine: SttEngineKind,
    pub supports_auto_language: bool,
    pub supported_languages: &'static [&'static str],
    pub files: Vec<ModelFileSpec>,
}

/// Static specification of a meeting transcription backend.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MeetingBackendSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub description: &'static str,
    pub size_label: &'static str,
    pub is_default: bool,
    pub shares_memory: bool,
    pub shared_dictation_model_id: Option<&'static str>,
    pub unavailable_reason: Option<&'static str>,
    pub note: Option<&'static str>,
    pub maker: &'static str,
    pub is_cloud: bool,
}

/// Static specification of an optional speaker diarization model.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpeakerModelSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub description: &'static str,
    pub size_bytes: u64,
    pub size_label: &'static str,
    pub files: Vec<ModelFileSpec>,
}

// MARK: - WebUI Bridge DTOs (exact parity with WebUIBridge+Models.swift & WebUI/src/bridge.ts)

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct DictationModelDTO {
    pub id: String,
    pub display_name: String,
    pub description: String,
    pub size_bytes: u64,
    pub size_label: String,
    pub is_active: bool,
    pub is_downloaded: bool,
    pub is_loaded: bool,
    pub is_downloading: bool,
    pub download_progress: f64,
    pub status_text: Option<String>,
    pub error: Option<String>,
    pub model_url: Option<String>,
    pub supported_language_count: usize,
    pub supports_auto_language: bool,
    pub maker: String,
    pub supported_languages: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MeetingModelDTO {
    pub id: String,
    pub display_name: String,
    pub description: String,
    pub size_label: String,
    pub is_active: bool,
    pub is_default: bool,
    pub is_downloaded: bool,
    pub is_downloading: bool,
    pub download_progress: f64,
    pub shares_memory: bool,
    pub unavailable_reason: Option<String>,
    pub note: Option<String>,
    pub error: Option<String>,
    pub maker: String,
    pub supported_languages: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SpeakerModelDTO {
    pub id: String,
    pub display_name: String,
    pub description: String,
    pub size_label: String,
    pub is_downloaded: bool,
    pub is_downloading: bool,
    pub download_progress: f64,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ModelsSnapshot {
    pub active_dictation_model_id: Option<String>,
    pub is_dictation_busy: bool,
    pub dictation: Vec<DictationModelDTO>,
    pub active_meeting_backend_id: String,
    pub is_meeting_recording: bool,
    pub is_meeting_downloading: bool,
    pub meeting: Vec<MeetingModelDTO>,
    pub speakers: Vec<SpeakerModelDTO>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceProfileStatusDTO {
    pub has_voice_profile: bool,
    pub is_recording: bool,
    pub is_saving: bool,
    pub level: f64,
    pub elapsed: f64,
    pub progress: f64,
    pub can_stop_and_save: bool,
    pub minimum_duration: f64,
    pub error_message: Option<String>,
    pub voiceprint_count: usize,
    pub is_vault_corrupt: bool,
    pub learning_enabled: bool,
    pub save_audio_enabled: bool,
    pub speaker_model_ready: bool,
    pub selected_input_device_available: bool,
}

// Language tables matching Swift adapters & WebUI/src/modelCatalog.ts.
const PARAKEET_V3_LANGS: &[&str] = &[
    "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv",
    "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
];
const NEMOTRON_UNIFIED_LANGS: &[&str] = &[
    "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv",
    "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
];
const ENGLISH_ONLY: &[&str] = &["en"];
const COHERE_LANGS: &[&str] = &[
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
];

/// Returns the default local directory where Resonant stores downloaded ONNX models on Windows.
pub fn default_models_root() -> PathBuf {
    if let Some(dirs) = directories::ProjectDirs::from("com", "resonant", "Resonant") {
        return dirs.data_local_dir().join("models");
    }
    if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
        return PathBuf::from(local_app_data).join("Resonant").join("models");
    }
    std::env::temp_dir().join("Resonant").join("models")
}

/// Returns the on-disk cache directory for a given dictation or speaker model ID.
pub fn model_dir_for(models_root: &Path, model_id: &str) -> PathBuf {
    models_root.join(model_id)
}

/// Formats a byte count into a human label matching Swift `formatModelSize`.
pub fn format_model_size(bytes: u64) -> String {
    if bytes == 0 {
        return "Built-in".to_string();
    }
    let gb = bytes as f64 / 1_000_000_000.0;
    if gb >= 1.0 {
        return format!("~{gb:.1} GB");
    }
    let mb = ((bytes as f64 / 1_000_000.0).round() as u64).max(1);
    format!("~{mb} MB")
}

/// Maps a model ID to its maker brand badge (`nvidia`, `qwen`, `cohere`, `deepgram`, etc.).
pub fn model_maker(id: &str) -> &'static str {
    let lower = id.to_ascii_lowercase();
    if lower.contains("parakeet") || lower.contains("nemotron") {
        "nvidia"
    } else if lower.contains("qwen") {
        "qwen"
    } else if lower.contains("cohere") {
        "cohere"
    } else if lower.contains("deepgram") {
        "deepgram"
    } else if lower.contains("apple") {
        "apple"
    } else {
        "fluid"
    }
}

/// Full local dictation model catalog for Resonant Windows.
pub fn dictation_model_catalog() -> Vec<DictationModelSpec> {
    vec![
        DictationModelSpec {
            id: "parakeet-tdt-0.6b-v3",
            display_name: "Parakeet v3",
            description: "Best accuracy · DirectML / ONNX · ~670 MB",
            size_bytes: 670_000_000,
            model_url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx",
            maker: "nvidia",
            engine: SttEngineKind::ParakeetTdt,
            supports_auto_language: true,
            supported_languages: PARAKEET_V3_LANGS,
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder-model.int8.onnx".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/encoder-model.int8.onnx".into(),
                    expected_bytes: 652_000_000,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint-model.int8.onnx".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/decoder_joint-model.int8.onnx".into(),
                    expected_bytes: 18_200_000,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "vocab.txt".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/vocab.txt".into(),
                    expected_bytes: 94_000,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "parakeet-ultra-0.6b",
            display_name: "Parakeet Ultra",
            description: "Higher-accuracy Parakeet · 25 languages · DirectML / ONNX · ~2.6 GB",
            size_bytes: 2_552_491_649,
            model_url: "https://huggingface.co/altunenes/parakeet-rs/tree/main/parakeet-ultra",
            maker: "nvidia",
            engine: SttEngineKind::ParakeetTdt,
            supports_auto_language: true,
            supported_languages: PARAKEET_V3_LANGS,
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder-model.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-ultra/encoder-model.onnx".into(),
                    expected_bytes: 3_437_572,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "encoder-model.onnx.data".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-ultra/encoder-model.onnx.data".into(),
                    expected_bytes: 2_476_376_064,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint-model.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-ultra/decoder_joint-model.onnx".into(),
                    expected_bytes: 72_584_074,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "vocab.txt".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-ultra/vocab.txt".into(),
                    expected_bytes: 93_939,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "parakeet-unified-en-1120",
            display_name: "Parakeet Unified (English)",
            description: "Best English streaming · transcribes while you speak · DirectML / ONNX · ~2.5 GB",
            size_bytes: 2_518_282_858,
            model_url: "https://huggingface.co/altunenes/parakeet-rs/tree/main/parakeet-unified-en-0.6b",
            maker: "nvidia",
            engine: SttEngineKind::ParakeetUnified,
            supports_auto_language: false,
            supported_languages: ENGLISH_ONLY,
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-unified-en-0.6b/encoder.onnx".into(),
                    expected_bytes: 4_137_221,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "encoder.onnx.data".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-unified-en-0.6b/encoder.onnx.data".into(),
                    expected_bytes: 2_478_047_232,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-unified-en-0.6b/decoder_joint.onnx".into(),
                    expected_bytes: 35_842_420,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "tokenizer.model".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-unified-en-0.6b/tokenizer.model".into(),
                    expected_bytes: 251_056,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "vocab.txt".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/parakeet-unified-en-0.6b/vocab.txt".into(),
                    expected_bytes: 4_929,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "nemotron-unified-multilingual-int8",
            display_name: "Nemotron Unified (Beta)",
            description: "25 European languages · transcribes while you speak · DirectML / ONNX · ~2.6 GB",
            size_bytes: 2_551_958_852,
            model_url: "https://huggingface.co/altunenes/parakeet-rs/tree/main/nemotron-labs-unified-asr-0.6b",
            maker: "nvidia",
            engine: SttEngineKind::ParakeetUnified,
            supports_auto_language: true,
            supported_languages: NEMOTRON_UNIFIED_LANGS,
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-labs-unified-asr-0.6b/encoder.onnx".into(),
                    expected_bytes: 4_176_628,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "encoder.onnx.data".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-labs-unified-asr-0.6b/encoder.onnx.data".into(),
                    expected_bytes: 2_495_885_312,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-labs-unified-asr-0.6b/decoder_joint.onnx".into(),
                    expected_bytes: 51_578_226,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "tokenizer.model".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-labs-unified-asr-0.6b/tokenizer.model".into(),
                    expected_bytes: 296_524,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "vocab.txt".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-labs-unified-asr-0.6b/vocab.txt".into(),
                    expected_bytes: 22_162,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "nemotron-3.5-transcribe-lite",
            display_name: "Nemotron 3.5 Lite (Beta)",
            description: "Ultra-fast streaming · 40 ms word timings · ~2.6 GB",
            size_bytes: 2_597_585_760,
            model_url: "https://huggingface.co/altunenes/parakeet-rs/tree/main/nemotron-3.5-asr-streaming-0.6b-onnx",
            maker: "nvidia",
            engine: SttEngineKind::NemotronStreaming,
            supports_auto_language: false,
            supported_languages: ENGLISH_ONLY,
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3.5-asr-streaming-0.6b-onnx/encoder.onnx".into(),
                    expected_bytes: 4_161_952,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "encoder.onnx.data".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3.5-asr-streaming-0.6b-onnx/encoder.onnx.data".into(),
                    expected_bytes: 2_495_361_024,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint.onnx".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3.5-asr-streaming-0.6b-onnx/decoder_joint.onnx".into(),
                    expected_bytes: 97_653_235,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "tokenizer.model".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3.5-asr-streaming-0.6b-onnx/tokenizer.model".into(),
                    expected_bytes: 406_554,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "config.json".into(),
                    url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3.5-asr-streaming-0.6b-onnx/config.json".into(),
                    expected_bytes: 2_995,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "qwen3-asr-0.6b",
            display_name: "Qwen3 ASR",
            description: "25 European languages · local ONNX fallback via Parakeet v3 on Windows · ~670 MB",
            size_bytes: 670_000_000,
            model_url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx",
            maker: "qwen",
            engine: SttEngineKind::Qwen3Fallback,
            supports_auto_language: true,
            supported_languages: PARAKEET_V3_LANGS,
            // Shares the Parakeet TDT v3 ONNX artifacts on Windows until a dedicated Qwen3 ONNX runtime lands.
            files: vec![
                ModelFileSpec {
                    relative_path: "encoder-model.int8.onnx".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/encoder-model.int8.onnx".into(),
                    expected_bytes: 652_000_000,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "decoder_joint-model.int8.onnx".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/decoder_joint-model.int8.onnx".into(),
                    expected_bytes: 18_200_000,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "vocab.txt".into(),
                    url: "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/main/vocab.txt".into(),
                    expected_bytes: 94_000,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "cohere-transcribe-q8",
            display_name: "Cohere Transcribe (Beta)",
            description: "14 languages · DirectML / ONNX · ~3.1 GB",
            size_bytes: 3_072_524_402,
            model_url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX",
            maker: "cohere",
            engine: SttEngineKind::CohereTranscribe,
            supports_auto_language: false,
            supported_languages: COHERE_LANGS,
            files: vec![
                ModelFileSpec {
                    relative_path: "onnx/encoder_model_quantized.onnx".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/onnx/encoder_model_quantized.onnx".into(),
                    expected_bytes: 1_420_203,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "onnx/encoder_model_quantized.onnx_data".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/onnx/encoder_model_quantized.onnx_data".into(),
                    expected_bytes: 2_096_573_952,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "onnx/encoder_model_quantized.onnx_data_1".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/onnx/encoder_model_quantized.onnx_data_1".into(),
                    expected_bytes: 774_430_720,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "onnx/decoder_model_merged_quantized.onnx".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/onnx/decoder_model_merged_quantized.onnx".into(),
                    expected_bytes: 196_039,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "onnx/decoder_model_merged_quantized.onnx_data".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/onnx/decoder_model_merged_quantized.onnx_data".into(),
                    expected_bytes: 195_903_488,
                    sha256: None,
                },
                ModelFileSpec {
                    relative_path: "tokenizer.json".into(),
                    url: "https://huggingface.co/onnx-community/cohere-transcribe-03-2026-ONNX/resolve/main/tokenizer.json".into(),
                    expected_bytes: 4_000_000,
                    sha256: None,
                },
            ],
        },
        DictationModelSpec {
            id: "cohere-transcribe-2-nano-q8",
            display_name: "Cohere Transcribe 2 Nano",
            description: "14 languages · auto-detect · 10 ms timings · Vulkan / CPU · ~530 MB",
            size_bytes: 527_797_280,
            model_url: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano",
            maker: "cohere",
            engine: SttEngineKind::CohereTranscribe2,
            supports_auto_language: true,
            supported_languages: COHERE_LANGS,
            files: vec![ModelFileSpec {
                relative_path: "cohere-transcribe-2.0-nano-Q8_0.gguf".into(),
                url: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf".into(),
                expected_bytes: 527_797_280,
                sha256: Some(
                    "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89".into(),
                ),
            }],
        },
        DictationModelSpec {
            id: "cohere-transcribe-2-q8",
            display_name: "Cohere Transcribe 2",
            description: "14 languages · auto-detect · 10 ms timings · Vulkan / CPU · ~2.4 GB",
            size_bytes: 2_352_361_856,
            model_url: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0",
            maker: "cohere",
            engine: SttEngineKind::CohereTranscribe2,
            supports_auto_language: true,
            supported_languages: COHERE_LANGS,
            files: vec![ModelFileSpec {
                relative_path: "cohere-transcribe-2.0-Q8_0.gguf".into(),
                url: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/resolve/c5ee570b152bafdede71a08da15a10526d889209/cohere-transcribe-2.0-Q8_0.gguf".into(),
                expected_bytes: 2_352_361_856,
                sha256: Some(
                    "5541edf296d1c2eac72aa299d653ad750dc1161c8986e1a3df560c3f1507d9ca".into(),
                ),
            }],
        },
    ]
}

/// Meeting transcription backend catalog matching `MeetingBackendKind` & `WebUIBridge+Models.swift`.
pub fn meeting_backend_catalog() -> Vec<MeetingBackendSpec> {
    vec![
        MeetingBackendSpec {
            id: "parakeet",
            display_name: "Parakeet v3",
            description: "Best latency (~5 s captions). Shares weights with dictation.",
            size_label: "~670 MB",
            is_default: false,
            shares_memory: true,
            shared_dictation_model_id: Some("parakeet-tdt-0.6b-v3"),
            unavailable_reason: None,
            note: None,
            maker: "nvidia",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "parakeetUltra",
            display_name: "Parakeet Ultra",
            description: "Higher accuracy across English and 25 languages at Parakeet speed.",
            size_label: "~2.6 GB",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: Some("parakeet-ultra-0.6b"),
            unavailable_reason: None,
            note: None,
            maker: "nvidia",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "nemotron35Lite",
            display_name: "Nemotron 3.5 Lite (Beta)",
            description: "Ultra-fast English with 40 ms word timings via ONNX Runtime.",
            size_label: "~2.6 GB",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: Some("nemotron-3.5-transcribe-lite"),
            unavailable_reason: None,
            note: None,
            maker: "nvidia",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "qwen3",
            display_name: "Qwen3 ASR",
            description: "25 European languages via local Parakeet v3 fallback on Windows (~7 s caption lag).",
            size_label: "~670 MB",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: Some("qwen3-asr-0.6b"),
            unavailable_reason: None,
            note: Some("Uses local Parakeet ONNX runtime fallback on Windows."),
            maker: "qwen",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "cohere",
            display_name: "Cohere Transcribe (Beta)",
            description: "14 languages with highest local accuracy on supported languages.",
            size_label: "~3.1 GB",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: Some("cohere-transcribe-q8"),
            unavailable_reason: None,
            note: Some("Uses your Windows system locale (falls back to English when unsupported)."),
            maker: "cohere",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "cohere2Nano",
            display_name: "Cohere Transcribe 2 Nano",
            description: "Fast 450M multilingual model with auto-detect and word timings across 14 languages.",
            size_label: "~530 MB",
            is_default: true,
            shares_memory: true,
            shared_dictation_model_id: Some("cohere-transcribe-2-nano-q8"),
            unavailable_reason: None,
            note: None,
            maker: "cohere",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "cohere2",
            display_name: "Cohere Transcribe 2",
            description: "Highest-accuracy 2B Cohere model with auto-detect and word timings across 14 languages.",
            size_label: "~2.4 GB",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: Some("cohere-transcribe-2-q8"),
            unavailable_reason: None,
            note: None,
            maker: "cohere",
            is_cloud: false,
        },
        MeetingBackendSpec {
            id: "deepgram",
            display_name: "Deepgram Nova-3",
            description: "Cloud transcription through Deepgram Nova-3.",
            size_label: "Cloud API",
            is_default: false,
            shares_memory: false,
            shared_dictation_model_id: None,
            unavailable_reason: Some(
                "Cloud Deepgram transcription is not yet available on Windows. Use a local ONNX model.",
            ),
            note: None,
            maker: "deepgram",
            is_cloud: true,
        },
    ]
}

/// Speaker diarization model catalog matching `WebUIBridge+Models.swift` (`room`, `recording`, `offline`).
pub fn speaker_model_catalog() -> Vec<SpeakerModelSpec> {
    vec![
        SpeakerModelSpec {
            id: "room",
            display_name: "Room speaker model",
            description: "Separates speakers live during in-person Room Mode meetings.",
            size_bytes: 402_167_515,
            size_label: "~402 MB",
            files: vec![ModelFileSpec {
                relative_path: "nemotron3_diar_v3.onnx".into(),
                url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3-diarization/nemotron3_diar_v3.onnx".into(),
                expected_bytes: 402_167_515,
                sha256: None,
            }],
        },
        SpeakerModelSpec {
            id: "recording",
            display_name: "Call & recording speaker model",
            description: "NVIDIA Nemotron 3. Separates up to 8 speakers on calls and imported recordings.",
            size_bytes: 402_167_515,
            size_label: "~402 MB",
            files: vec![ModelFileSpec {
                relative_path: "nemotron3_diar_v3.onnx".into(),
                url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3-diarization/nemotron3_diar_v3.onnx".into(),
                expected_bytes: 402_167_515,
                sha256: None,
            }],
        },
        SpeakerModelSpec {
            id: "offline",
            display_name: "Enhanced speaker & voice recognition",
            description: "Sortformer v3 + acoustic voiceprints. Separates speakers cleanly on Zoom, Teams, Meet, and imported audio.",
            size_bytes: 402_167_515,
            size_label: "~402 MB",
            files: vec![ModelFileSpec {
                relative_path: "nemotron3_diar_v3.onnx".into(),
                url: "https://huggingface.co/altunenes/parakeet-rs/resolve/main/nemotron-3-diarization/nemotron3_diar_v3.onnx".into(),
                expected_bytes: 402_167_515,
                sha256: None,
            }],
        },
    ]
}

pub fn dictation_model_spec(id: &str) -> Option<DictationModelSpec> {
    dictation_model_catalog().into_iter().find(|m| m.id == id)
}

pub fn meeting_backend_spec(id: &str) -> Option<MeetingBackendSpec> {
    meeting_backend_catalog().into_iter().find(|m| m.id == id)
}

pub fn speaker_model_spec(id: &str) -> Option<SpeakerModelSpec> {
    speaker_model_catalog().into_iter().find(|m| m.id == id)
}

/// Checks whether all required files for a dictation model exist and are non-empty on disk.
pub fn is_dictation_model_downloaded(models_root: &Path, model_id: &str) -> bool {
    let Some(spec) = dictation_model_spec(model_id) else {
        return false;
    };
    let dir = model_dir_for(models_root, model_id);
    if !dir.is_dir() {
        return false;
    }

    // GGUF models require exact verified file size (partial downloads never count as ready).
    if spec.engine == SttEngineKind::CohereTranscribe2 {
        return !spec.files.is_empty()
            && spec.files.iter().all(|f| {
                std::fs::metadata(dir.join(&f.relative_path))
                    .map(|m| m.is_file() && m.len() == f.expected_bytes)
                    .unwrap_or(false)
            });
    }

    // Primary check: every file declared in the spec is present and non-empty.
    if all_spec_files_present(&dir, &spec.files) {
        return true;
    }

    // Models whose weights live in external `.onnx.data` / `.onnx_data` shards cannot load without all shards.
    let requires_external_data = spec.files.iter().any(|f| {
        f.relative_path.ends_with(".onnx.data") || f.relative_path.contains(".onnx_data")
    });
    if requires_external_data {
        return false;
    }

    // Also accept fp32 exports placed manually in the model folder (matching parakeet-rs loaders).
    match spec.engine {
        SttEngineKind::ParakeetTdt | SttEngineKind::Qwen3Fallback => {
            let has_enc = non_empty(&dir.join("encoder-model.onnx"))
                || non_empty(&dir.join("encoder.onnx"))
                || non_empty(&dir.join("encoder-model.int8.onnx"));
            let has_dec = non_empty(&dir.join("decoder_joint-model.onnx"))
                || non_empty(&dir.join("decoder_joint-model.int8.onnx"))
                || non_empty(&dir.join("decoder_joint.onnx"));
            has_enc && has_dec && non_empty(&dir.join("vocab.txt"))
        }
        SttEngineKind::ParakeetUnified => {
            let has_enc = non_empty(&dir.join("encoder.onnx"))
                || non_empty(&dir.join("encoder.int8.onnx"))
                || non_empty(&dir.join("encoder-model.onnx"));
            let has_dec = non_empty(&dir.join("decoder_joint.onnx"))
                || non_empty(&dir.join("decoder_joint.int8.onnx"))
                || non_empty(&dir.join("decoder_joint-model.onnx"));
            has_enc && has_dec && non_empty(&dir.join("tokenizer.model"))
        }
        SttEngineKind::NemotronStreaming => {
            non_empty(&dir.join("encoder.onnx"))
                && non_empty(&dir.join("decoder_joint.onnx"))
                && non_empty(&dir.join("tokenizer.model"))
        }
        SttEngineKind::CohereTranscribe => {
            let has_enc = non_empty(&dir.join("onnx/encoder_model_quantized.onnx"))
                || non_empty(&dir.join("encoder_model_quantized.onnx"))
                || non_empty(&dir.join("onnx/encoder_model.onnx"))
                || non_empty(&dir.join("encoder_model.onnx"));
            let has_dec = non_empty(&dir.join("onnx/decoder_model_merged_quantized.onnx"))
                || non_empty(&dir.join("decoder_model_merged_quantized.onnx"))
                || non_empty(&dir.join("onnx/decoder_model_merged.onnx"))
                || non_empty(&dir.join("decoder_model_merged.onnx"));
            has_enc && has_dec && non_empty(&dir.join("tokenizer.json"))
        }
        SttEngineKind::CohereTranscribe2 => false,
    }
}

/// Whether `model_id` supports pause-committed speculative streaming during dictation,
/// matching `supportsSpeculativeStreaming` on macOS (not Bark, only Cohere 2 Nano,
/// excluding Cohere 2 Large, Cohere v1, Qwen3 fallback, and Nemotron 3.5 Lite).
pub fn supports_speculative_streaming(model_id: &str) -> bool {
    matches!(
        model_id,
        "cohere-transcribe-2-nano-q8"
            | "parakeet-tdt-0.6b-v3"
            | "parakeet-ultra-0.6b"
            | "parakeet-unified-en-1120"
            | "nemotron-unified-multilingual-int8"
    )
}

/// Checks whether a meeting backend's underlying model weights are downloaded (cloud backends return `true`).
pub fn is_meeting_backend_downloaded(models_root: &Path, backend_id: &str) -> bool {
    let Some(spec) = meeting_backend_spec(backend_id) else {
        return false;
    };
    if spec.is_cloud {
        return true;
    }
    match spec.shared_dictation_model_id {
        Some(dictation_id) => is_dictation_model_downloaded(models_root, dictation_id),
        None => false,
    }
}

/// Checks whether a speaker diarization model (`room`, `recording`, `offline`) is downloaded on disk.
///
/// All three speaker slots can share a single downloaded `nemotron3_diar_v3.onnx` under
/// `<models_root>/speakers/recording/` or their own slot directory so users don't download
/// the Sortformer model twice.
pub fn is_speaker_model_downloaded(models_root: &Path, speaker_id: &str) -> bool {
    if speaker_model_spec(speaker_id).is_none() {
        return false;
    }
    speaker_model_onnx_path(models_root, speaker_id).is_some()
}

/// Locates the downloaded Sortformer `.onnx` file for a speaker model ID, if available.
pub fn speaker_model_onnx_path(models_root: &Path, speaker_id: &str) -> Option<PathBuf> {
    let candidates = [
        models_root
            .join("speakers")
            .join(speaker_id)
            .join("nemotron3_diar_v3.onnx"),
        models_root
            .join("speakers")
            .join("recording")
            .join("nemotron3_diar_v3.onnx"),
        models_root
            .join("nemotron-3-diarization")
            .join("nemotron3_diar_v3.onnx"),
    ];
    candidates.into_iter().find(|p| non_empty(p))
}

fn all_spec_files_present(dir: &Path, files: &[ModelFileSpec]) -> bool {
    !files.is_empty() && files.iter().all(|f| non_empty(&dir.join(&f.relative_path)))
}

fn non_empty(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|m| m.is_file() && m.len() > 0)
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_matches_webui_model_ids_and_makers() {
        let dictation = dictation_model_catalog();
        let ids: Vec<&str> = dictation.iter().map(|m| m.id).collect();
        assert!(ids.contains(&"parakeet-tdt-0.6b-v3"));
        assert!(ids.contains(&"parakeet-unified-en-1120"));
        assert!(ids.contains(&"nemotron-unified-multilingual-int8"));
        assert!(ids.contains(&"nemotron-3.5-transcribe-lite"));
        assert!(ids.contains(&"qwen3-asr-0.6b"));
        assert!(ids.contains(&"cohere-transcribe-q8"));
        assert!(ids.contains(&"cohere-transcribe-2-nano-q8"));
        assert!(ids.contains(&"cohere-transcribe-2-q8"));

        let parakeet = dictation_model_spec("parakeet-tdt-0.6b-v3").unwrap();
        assert_eq!(parakeet.maker, "nvidia");
        assert!(parakeet.supports_auto_language);
        assert_eq!(parakeet.files.len(), 3);
        assert!(parakeet.files[0].url.contains("istupakov/parakeet-tdt-0.6b-v3-onnx"));

        let cohere = dictation_model_spec("cohere-transcribe-q8").unwrap();
        assert_eq!(cohere.maker, "cohere");
        assert_eq!(cohere.supported_languages.len(), 14);
        assert!(cohere.files[0].url.contains("onnx-community/cohere-transcribe-03-2026-ONNX"));

        let cohere2_nano = dictation_model_spec("cohere-transcribe-2-nano-q8").unwrap();
        assert_eq!(cohere2_nano.maker, "cohere");
        assert!(cohere2_nano.supports_auto_language);
        assert_eq!(cohere2_nano.supported_languages.len(), 14);
        assert_eq!(cohere2_nano.files.len(), 1);
        assert!(cohere2_nano.files[0].sha256.is_some());

        let cohere2 = dictation_model_spec("cohere-transcribe-2-q8").unwrap();
        assert_eq!(cohere2.maker, "cohere");
        assert!(cohere2.supports_auto_language);
        assert_eq!(cohere2.supported_languages.len(), 14);
        assert_eq!(cohere2.files.len(), 1);
        assert!(cohere2.files[0].sha256.is_some());

        let meetings = meeting_backend_catalog();
        let meeting_ids: Vec<&str> = meetings.iter().map(|m| m.id).collect();
        assert_eq!(
            meeting_ids,
            vec![
                "parakeet",
                "parakeetUltra",
                "nemotron35Lite",
                "qwen3",
                "cohere",
                "cohere2Nano",
                "cohere2",
                "deepgram"
            ]
        );

        let speakers = speaker_model_catalog();
        let speaker_ids: Vec<&str> = speakers.iter().map(|s| s.id).collect();
        assert_eq!(speaker_ids, vec!["room", "recording", "offline"]);
        assert_eq!(speakers[0].size_label, "~402 MB");
        assert_eq!(speakers[1].size_label, "~402 MB");

        let deepgram = meeting_backend_spec("deepgram").unwrap();
        assert!(deepgram.unavailable_reason.is_some());
    }

    #[test]
    fn partial_external_weight_shards_are_not_marked_downloaded() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("parakeet-ultra-0.6b");
        std::fs::create_dir_all(&dir).unwrap();
        // Present `.onnx` + vocab, missing `encoder-model.onnx.data` shard: must NOT be ready.
        std::fs::write(dir.join("encoder-model.onnx"), b"stub").unwrap();
        std::fs::write(dir.join("decoder_joint-model.onnx"), b"stub").unwrap();
        std::fs::write(dir.join("vocab.txt"), b"stub").unwrap();
        assert!(!is_dictation_model_downloaded(tmp.path(), "parakeet-ultra-0.6b"));

        std::fs::write(dir.join("encoder-model.onnx.data"), b"weights").unwrap();
        assert!(is_dictation_model_downloaded(tmp.path(), "parakeet-ultra-0.6b"));
    }

    #[test]
    fn cohere2_partial_gguf_is_not_marked_downloaded() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("cohere-transcribe-2-nano-q8");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("cohere-transcribe-2.0-nano-Q8_0.gguf"), b"partial").unwrap();
        assert!(!is_dictation_model_downloaded(
            tmp.path(),
            "cohere-transcribe-2-nano-q8"
        ));
    }

    #[test]
    fn format_model_size_matches_swift_formatting() {
        assert_eq!(format_model_size(0), "Built-in");
        assert_eq!(format_model_size(500_000_000), "~500 MB");
        assert_eq!(format_model_size(1_300_000_000), "~1.3 GB");
        assert_eq!(format_model_size(2_000_000_000), "~2.0 GB");
    }

    #[test]
    fn dto_serializes_camel_case_matching_webui_bridge() {
        let dto = DictationModelDTO {
            id: "parakeet-tdt-0.6b-v3".into(),
            display_name: "Parakeet v3".into(),
            description: "Best accuracy".into(),
            size_bytes: 670_000_000,
            size_label: "~670 MB".into(),
            is_active: true,
            is_downloaded: false,
            is_loaded: false,
            is_downloading: false,
            download_progress: 0.0,
            status_text: None,
            error: None,
            model_url: Some("https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx".into()),
            supported_language_count: 18,
            supports_auto_language: true,
            maker: "nvidia".into(),
            supported_languages: vec!["en".into()],
        };
        let v = serde_json::to_value(&dto).unwrap();
        assert_eq!(v["displayName"], "Parakeet v3");
        assert_eq!(v["sizeBytes"], 670_000_000);
        assert_eq!(v["sizeLabel"], "~670 MB");
        assert_eq!(v["isActive"], true);
        assert_eq!(v["supportedLanguageCount"], 18);
        assert_eq!(v["supportsAutoLanguage"], true);
    }

    #[test]
    fn default_dictation_model_is_cohere2_nano() {
        assert_eq!(DEFAULT_DICTATION_MODEL_ID, "cohere-transcribe-2-nano-q8");
        assert!(dictation_model_spec(DEFAULT_DICTATION_MODEL_ID).is_some());
        assert_eq!(DEFAULT_MEETING_BACKEND_ID, "cohere2Nano");
        let meeting = meeting_backend_spec(DEFAULT_MEETING_BACKEND_ID).unwrap();
        assert!(meeting.is_default);
        assert!(meeting.shares_memory);
        assert_eq!(
            meeting.shared_dictation_model_id,
            Some(DEFAULT_DICTATION_MODEL_ID)
        );
        assert!(!meeting_backend_spec("parakeet").unwrap().is_default);
    }

    #[test]
    fn parakeet_v3_and_ultra_support_all_25_european_languages_including_dutch() {
        for id in ["parakeet-tdt-0.6b-v3", "parakeet-ultra-0.6b"] {
            let spec = dictation_model_spec(id).unwrap();
            assert_eq!(spec.supported_languages.len(), 25, "{id}");
            assert_eq!(spec.supported_languages, NEMOTRON_UNIFIED_LANGS, "{id}");
            for code in ["nl", "en", "da", "el", "et", "fi", "hu", "lt", "lv", "mt", "sv"] {
                assert!(
                    spec.supported_languages.contains(&code),
                    "{id} should support {code}"
                );
            }
        }
    }

    #[test]
    fn windows_qwen3_fallback_reports_parakeet_v3_languages() {
        let qwen = dictation_model_spec("qwen3-asr-0.6b").unwrap();
        assert_eq!(qwen.supported_languages, PARAKEET_V3_LANGS);
        assert_eq!(qwen.supported_languages.len(), 25);
        assert!(qwen.supported_languages.contains(&"nl"));
        assert!(qwen.supported_languages.contains(&"et"));
        assert!(!qwen.supported_languages.contains(&"ja"));
        assert!(!qwen.supported_languages.contains(&"zh"));
    }

    #[test]
    fn supports_speculative_streaming_matches_mac_models() {
        for spec in dictation_model_catalog() {
            let expected = matches!(
                spec.id,
                "cohere-transcribe-2-nano-q8"
                    | "parakeet-tdt-0.6b-v3"
                    | "parakeet-ultra-0.6b"
                    | "parakeet-unified-en-1120"
                    | "nemotron-unified-multilingual-int8"
            );
            assert_eq!(
                supports_speculative_streaming(spec.id),
                expected,
                "unexpected streaming eligibility for {}",
                spec.id
            );
        }
        assert!(!supports_speculative_streaming("cohere-transcribe-2-q8"));
        assert!(!supports_speculative_streaming("cohere-transcribe-q8"));
        assert!(!supports_speculative_streaming("nemotron-3.5-transcribe-lite"));
        assert!(!supports_speculative_streaming("qwen3-asr-0.6b"));
        assert!(!supports_speculative_streaming("underdog-bark-3.0-clean"));
        assert!(!supports_speculative_streaming("unknown-model"));
    }
}
