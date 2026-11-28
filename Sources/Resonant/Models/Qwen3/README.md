# Vendored Qwen3-ASR

FluidAudio removed its experimental Qwen3-ASR backend in 0.15
([FluidAudio#676](https://github.com/FluidInference/FluidAudio/pull/676)).
Resonant still offers Qwen3 as a dictation model and a meeting backend, so the
inference code is vendored here from FluidAudio **v0.14.8**
(Apache License 2.0, © FluidInference).

Changes from upstream:

- Types are `internal` instead of `public`.
- Logging uses `Logger.resonant(_:)`.
- The FluidAudio `DownloadUtils` / `Repo` download path is removed.
  `Qwen3AudioAdapter` downloads through `ResumableModelDownloader` with the
  pinned `ModelFileManifest.qwen3AsrF32`
  (`scripts/generate_model_manifest.py qwen3AsrF32`).
- `Qwen3StreamingManager` and the int8 variant are not vendored (unused).

The cache location is unchanged
(`~/Library/Application Support/FluidAudio/Models/qwen3-asr-0.6b-coreml/f32`),
so existing installs keep working without a re-download.
