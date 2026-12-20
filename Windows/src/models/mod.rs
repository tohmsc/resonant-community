//! Local ONNX speech-to-text, speaker diarization, model catalog, and resumable
//! model downloader for Resonant Windows.

pub mod catalog;
pub mod diarizer;
pub mod downloader;
pub mod pause_commit;
pub mod stt;
pub mod transcribe_ffi;

pub use catalog::{
    DEFAULT_DICTATION_MODEL_ID, DEFAULT_MEETING_BACKEND_ID, DictationModelDTO, DictationModelSpec,
    MeetingBackendSpec, MeetingModelDTO, ModelFileSpec, ModelsSnapshot, SpeakerModelDTO,
    SpeakerModelSpec, SttEngineKind, VoiceProfileStatusDTO, default_models_root,
    dictation_model_catalog, dictation_model_spec, format_model_size,
    is_dictation_model_downloaded, is_meeting_backend_downloaded, is_speaker_model_downloaded,
    meeting_backend_catalog, meeting_backend_spec, model_dir_for, model_maker,
    speaker_model_catalog, speaker_model_spec, supports_speculative_streaming,
};
pub use diarizer::{
    DiarizationOutput, DiarizationTurn, LocalDiarizer, SpeakerVoiceprint, VOICEPRINT_DIM,
    VoiceEnrollmentManager, VoiceEnrollmentState, assign_speakers_to_tokens, cosine_similarity,
    extract_acoustic_voiceprint,
};
pub use downloader::{
    DownloadCancelToken, DownloadError, DownloadPhase, DownloadProgress,
    MIN_FREE_DISK_HEADROOM_BYTES, ModelDownloader, available_disk_space_bytes,
    ensure_disk_space_for_download,
};
pub use stt::{
    ExecutionBackend, LocalSttEngine, PreloadReservation, SttTimedToken, TranscriptionOutput,
    shared_ort_environment,
};
