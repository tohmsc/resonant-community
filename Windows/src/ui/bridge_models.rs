use std::sync::Arc;

use serde_json::{Map, Value};

use crate::app_state::AppState;
use crate::models::{meeting_backend_spec, speaker_model_catalog};
use crate::ui::bridge::{req_str, BridgeError};

pub async fn handle(
    state: Arc<AppState>,
    method: &str,
    params: &Map<String, Value>,
) -> Result<Value, BridgeError> {
    match method {
        "models.list" => Ok(serde_json::to_value(state.models_snapshot())?),
        "models.selectDictation" => {
            let id = req_str(params, "id")?;
            state.select_dictation_model(&id)?;
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "models.downloadDictation" => {
            let id = req_str(params, "id")?;
            state.spawn_download_dictation_model(&id);
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "models.deleteDictation" => {
            let id = req_str(params, "id")?;
            state.delete_dictation_model(&id)?;
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "models.selectMeeting" => {
            let id = req_str(params, "id")?;
            let spec = meeting_backend_spec(&id)
                .ok_or_else(|| BridgeError::new(format!("Unknown meeting model '{id}'")))?;
            if let Some(reason) = spec.unavailable_reason {
                return Err(BridgeError::new(reason));
            }
            state.settings.update(|s| {
                s.meeting_transcription_backend = id;
            })?;
            let snap = state.models_snapshot();
            state.push("models.changed", serde_json::to_value(&snap)?);
            Ok(serde_json::to_value(snap)?)
        }
        "models.downloadMeeting" => {
            let id = req_str(params, "id")?;
            let spec = meeting_backend_spec(&id)
                .ok_or_else(|| BridgeError::new(format!("Unknown meeting model '{id}'")))?;
            if let Some(reason) = spec.unavailable_reason {
                return Err(BridgeError::new(reason));
            }
            state.spawn_download_meeting_backend(&id);
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "models.downloadSpeaker" => {
            let id = req_str(params, "id")?;
            state.spawn_download_speaker_model(&id);
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "models.ensureSpeakers" => {
            for spec in speaker_model_catalog() {
                if !crate::models::is_speaker_model_downloaded(&state.paths.models_dir, spec.id) {
                    state.spawn_download_speaker_model(spec.id);
                    break;
                }
            }
            Ok(serde_json::to_value(state.models_snapshot())?)
        }
        "voice.status" => Ok(serde_json::to_value(state.voice_status_dto())?),
        "voice.mergeSuggestions" => Ok(serde_json::json!({
            "suggestions": [],
            "voiceprints": [],
            "contactsAuthorized": false
        })),
        "voice.enrollStart" => {
            let (_, routing) = state.resolve_mic_routing();
            let uid = routing.resolved_device.map(|d| d.id);
            state
                .voice_enrollment
                .start_enrollment(uid)
                .map_err(|e| BridgeError::new(e.to_string()))?;
            state.spawn_voice_enrollment_push_loop();
            Ok(serde_json::to_value(state.voice_status_dto())?)
        }
        "voice.enrollSave" => {
            let st_clone = Arc::clone(&state);
            let res = tokio::task::spawn_blocking(move || st_clone.voice_enrollment.stop_and_save_enrollment())
                .await
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let dto = state.voice_status_dto();
            state.push("voice.enrollState", serde_json::to_value(&dto)?);
            if let Err(err) = res {
                return Err(BridgeError::new(err.to_string()));
            }
            Ok(serde_json::to_value(dto)?)
        }
        "voice.enrollCancel" => {
            state.voice_enrollment.cancel_enrollment();
            let dto = state.voice_status_dto();
            state.push("voice.enrollState", serde_json::to_value(&dto)?);
            Ok(serde_json::to_value(dto)?)
        }
        "voice.deleteProfile" => {
            state
                .voice_enrollment
                .delete_self_profile()
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let dto = state.voice_status_dto();
            state.push("voice.enrollState", serde_json::to_value(&dto)?);
            Ok(serde_json::to_value(dto)?)
        }
        "voice.resetVoiceprints" => {
            state
                .voice_enrollment
                .clear_voiceprints()
                .map_err(|e| BridgeError::new(e.to_string()))?;
            let _ = state.store.clear_voiceprints();
            state.person_merges.invalidate_undo_snapshots();
            let dto = state.voice_status_dto();
            state.push("voice.enrollState", serde_json::to_value(&dto)?);
            Ok(serde_json::to_value(dto)?)
        }
        _ => Err(BridgeError::new("Unhandled models bridge method")),
    }
}
