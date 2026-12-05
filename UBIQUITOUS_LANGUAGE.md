# Ubiquitous Language

## Capture surfaces
- **Dictation**: short voice capture transcribed and pasted into the active app.
- **Meeting**: multi-speaker capture with notes, transcript, and summary.
- **Memo**: standalone recorded/authored note (distinct from meeting notes).
- **Journal**: dated entry tied to a calendar day.
- **Ambient**: opt-in background app/screen context.

## Models & UI terminology
- **Backend**: transcription engine integration (Parakeet, Qwen3, Cohere).
- **Model**: specific weights artifact loaded by a **Backend** (dictation and meetings may share weights).
- **Notch**: top-of-screen dictation overlay. **Sidebar** + **Pill**: meeting surfaces.
- Resonant desktop core is free and offline; never describe local dictation, meetings, or speech models as requiring a Pro subscription.

## Number formatting house style (ITN)
- Conservative by default: ambiguous phrases stay prose.
- Precedence: currency > time > bare number; symbol-prefixed money (`$5,000`, `€50.20`), casual slang (`fifty bucks`, `a couple hundred`) stays prose.
