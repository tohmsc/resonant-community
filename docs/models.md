# Speech and Helper Models

Resonant source code does not include speech-model weights. Selecting a model can
download weights directly from Hugging Face (either through FluidAudio or pinned
GGUF manifests verified by size and SHA-256). Model terms are independent from the
MIT license for this repository.

Approximate sizes below come from the adapters and may change upstream:

| Model | Runtime | Approximate download | Source used by the app | License status |
|---|---|---:|---|---|
| Cohere Transcribe 2 Nano (Q8_0 GGUF, 450M) | macOS 14+ (Metal GPU / CPU via `transcribe.cpp`), Windows (`transcribe.dll`), iOS `ResonantMobile` (on-device dictation) | ~530 MB (`527,797,280` bytes) | [handy-computer/cohere-transcribe-2.0-nano-gguf](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/tree/e964315c3683c5c767418452ccce0819f455ac11) (pinned `cohere-transcribe-2.0-nano-Q8_0.gguf`, SHA-256 `2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89`; upstream [CohereLabs/cohere-transcribe-2.0-nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano)) | Apache-2.0 upstream; verify the pinned GGUF revision and upstream model terms before redistribution |
| Cohere Transcribe 2 (Q8_0 GGUF, 2B) | macOS 14+ (Metal GPU / CPU via `transcribe.cpp`), Windows (`transcribe.dll`) | ~2.4 GB (`2,352,361,856` bytes) | [handy-computer/cohere-transcribe-2.0-gguf](https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/tree/c5ee570b152bafdede71a08da15a10526d889209) (pinned `cohere-transcribe-2.0-Q8_0.gguf`, SHA-256 `5541edf296d1c2eac72aa299d653ad750dc1161c8986e1a3df560c3f1507d9ca`; upstream [CohereLabs/cohere-transcribe-2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)) | Apache-2.0 upstream; verify the pinned GGUF revision and upstream model terms before redistribution |
| Cohere Transcribe 2 Nano (Core ML/ANE, 450M) | macOS 15+, Apple Silicon ANE (via FluidAudio Core ML) | ~585 MB (`585,262,001` bytes) | [FluidInference/cohere-transcribe-2.0-nano-coreml](https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml/tree/79acae34e5ca9a7f6c21615788db8fd67305423e) (pinned 17-file `q8/` Core ML manifest; upstream [CohereLabs/cohere-transcribe-2.0-nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano)) | Apache-2.0 upstream; verify the pinned Core ML derivative revision and upstream model terms before redistribution |
| Parakeet TDT 0.6b v3 Core ML, INT8 | macOS 14+, Apple Neural Engine | 500 MB | [FluidInference/parakeet-tdt-0.6b-v3-coreml](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) | Review the derivative repository and original NVIDIA model notices; attribution is required |
| Parakeet Ultra 0.6b Core ML | macOS 14+, Apple Neural Engine | 630 MB | [FluidInference/parakeet-ultra-coreml](https://huggingface.co/FluidInference/parakeet-ultra-coreml) | Review the derivative repository and upstream model notices before redistribution |
| Parakeet Unified (English) Core ML | macOS 14+, Apple Silicon ANE | 650 MB | [FluidInference/parakeet-unified-en-0.6b-coreml](https://huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml) | Review the derivative repository and original NVIDIA model notices before redistribution |
| Nemotron Streaming 0.6b Core ML | macOS 14+, Apple Silicon ANE | 650 MB | [FluidInference/nemotron-speech-streaming-en-0.6b-coreml](https://huggingface.co/FluidInference/nemotron-speech-streaming-en-0.6b-coreml) | Review the derivative repository and upstream NVIDIA model terms before redistribution |
| Nemotron Unified 0.6b Core ML | macOS 14+, Apple Silicon ANE | 650 MB | [FluidInference/nemotron-labs-unified-asr-0.6b-coreml](https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml) | Review the derivative repository and upstream NVIDIA model terms before redistribution |
| Nemotron 3.5 Lite Core ML | macOS 15+, Apple Neural Engine | 1.3 GB | [FluidInference/nemotron-3.5-transcribe-lite-coreml](https://huggingface.co/FluidInference/nemotron-3.5-transcribe-lite-coreml) | Review the derivative repository and upstream NVIDIA model terms before redistribution |
| Bark 3.0 Clean Core ML | macOS 15+, Apple Neural Engine | 440 MB | [FluidInference/bark-3.0-coreml](https://huggingface.co/FluidInference/bark-3.0-coreml) | Review the derivative repository metadata and upstream license terms before redistribution |
| Qwen3-ASR 0.6b Core ML, F32 | macOS 15+, Apple Neural Engine | 1.75 GB | [FluidInference/qwen3-asr-0.6b-coreml](https://huggingface.co/FluidInference/qwen3-asr-0.6b-coreml) | Repository metadata identifies Apache-2.0; verify the exact revision and upstream model terms |
| Cohere Transcribe Core ML, Q8 | macOS 15+, Apple Neural Engine | 2.0 GB | [FluidInference/cohere-transcribe-03-2026-coreml](https://huggingface.co/FluidInference/cohere-transcribe-03-2026-coreml) | **Ambiguous:** derivative metadata and license text have not consistently agreed; do not assume commercial permission |
| CTC 110m vocabulary helper | Used with Parakeet vocabulary boosting | 98 MB | Downloaded by FluidAudio | Verify the FluidAudio release's model source and terms |
| Silero VAD Core ML v6 | Meeting speech segmentation; optional dictation diagnostics | ~1 MB | [FluidInference/silero-vad-coreml](https://huggingface.co/FluidInference/silero-vad-coreml) | MIT upstream; verify the exact derivative revision before redistribution |

Sizes exclude temporary download space, Core ML compilation artifacts, and multiple
precision variants. Keep several additional gigabytes free.

## Cohere Transcribe 2 & 2 Nano

Cohere Transcribe 2 (`cohere-transcribe-2-q8`, 2B) and Cohere Transcribe 2 Nano
(`cohere-transcribe-2-nano-q8`, 450M) run locally via `transcribe.cpp` using pinned
Q8_0 GGUF artifacts fetched directly from Hugging Face and verified against their
exact byte size and SHA-256 checksum:

- **Supported languages (14):** Arabic (`ar`), Chinese (`zh`), Dutch (`nl`), English (`en`), French (`fr`), German (`de`), Greek (`el`), Italian (`it`), Japanese (`ja`), Korean (`ko`), Polish (`pl`), Portuguese (`pt`), Spanish (`es`), and Vietnamese (`vi`), with native automatic language detection and 10 ms word-level timestamps.
- **Platform support:**
  - **macOS:** Both Cohere Transcribe 2 Nano and Cohere Transcribe 2 for dictation and meeting transcription (Metal GPU with CPU fallback via `CTranscribe.framework`).
  - **Windows:** Both Cohere Transcribe 2 Nano and Cohere Transcribe 2 for dictation and meeting transcription via `transcribe.dll`.
  - **iOS (`ResonantMobile`):** On-device Cohere Transcribe 2 Nano dictation support via `CTranscribeKit`.
- **Best fit recommendations:** Speech model recommendations prioritize **Cohere Transcribe 2 Nano** (fast, compact) and **Cohere Transcribe 2** (highest accuracy) across all 14 supported languages and auto-detect mode.

## License and revision policy

Hugging Face repository metadata, model cards, and files can change independently.
The current downloader follows repository content rather than a documented
immutable revision/checksum manifest. Before distributing a binary or using a
model commercially, a maintainer should:

1. Record the exact repository revision and every downloaded filename.
2. Verify checksums and preserve the model card, license text, and required notices.
3. Confirm that both the original model and Core ML derivative permit the intended
   use and distribution method.
4. Show the applicable terms to users before download.
5. Re-review the evidence whenever the model or FluidAudio version changes.

Until the Cohere derivative's conflicting licensing signals are resolved, treat it
as restricted and seek clarification from the publisher before commercial use or
redistribution. Removing a commercial paywall does not automatically make every
downstream user's use non-commercial.

## Network and deletion

A model download sends ordinary request metadata to Hugging Face but does not need
to send recordings or transcripts. Transcription then runs locally.

The Silero VAD helper is downloaded only as part of a visible meeting-model
download action. Ordinary dictation uses the local energy fallback when VAD is
not already cached; starting a recording does not fetch it silently.

Model caches can be much larger than the nominal download and may be shared through
FluidAudio's cache locations. Use in-app model removal when available. When cleaning
manually, inspect the exact directory and quit every app using FluidAudio before
deleting it.
