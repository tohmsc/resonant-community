<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://www.onresonant.com/brand/resonant-lockup-white.svg">
    <img alt="Resonant" src="https://www.onresonant.com/brand/resonant-lockup-black.svg" height="40">
  </picture>
</p>

# Resonant (Open Source STT)

Resonant is an open-source, local-first speech-to-text, dictation, and meeting
transcription app for macOS (with an experimental Windows build). Hold a hotkey,
speak, and release to paste text into the app you are using. Speech recognition
and deterministic cleanup run locally, with no Resonant account or hosted
infrastructure required.

Created by [sourcetms.com](https://sourcetms.com) ·
[@sourcetms on X](https://x.com/sourcetms)

![Resonant (Open Source STT) Home, with recent dictations, meetings and memos](docs/screenshots/resonant-home.png)

## Download and install

Get the latest build from
[GitHub Releases](https://github.com/tohmsc/resonant-community/releases/latest),
or [build from source](#build-and-run).

- **macOS (Apple Silicon, macOS 14+):** download
  `Resonant-Community-<version>-arm64.dmg` (signed and notarized) and drag
  **Resonant Community** to `/Applications`, or install via Homebrew:

  ```sh
  brew install --cask resonantcom/tap/resonant-community
  # later: brew upgrade --cask resonant-community
  ```

- **Windows (x64, experimental):** download
  `Resonant-Community-<version>-windows-x64.zip`, extract it, and run
  `resonant.exe`. Windows builds are not code signed yet, so SmartScreen may
  warn you: choose **More info → Run anyway**.

Verify downloads against `SHA256SUMS.txt` from the same release
(`shasum -a 256 -c SHA256SUMS.txt --ignore-missing` on macOS, or
`Get-FileHash .\Resonant-Community-<version>-windows-x64.zip -Algorithm SHA256`
on Windows). Speech models download on demand from inside the app.

## What's included

- **Push-to-talk dictation & indicators:** System-wide hold-to-talk dictation
  and paste. On macOS, default builds share the **Glass Pill** (or optional
  **Glass Circle**) across dictation and meetings; on Windows, meetings use the
  **Glass Tab** at the screen edge. Additional legacy indicators are available
  via **Settings › Indicator › Open Labs › Additional indicators** — see
  [docs/indicators.md](docs/indicators.md).
- **Local speech models:** On-device transcription via FluidAudio Core ML
  (Parakeet v3 / Ultra / Unified, Nemotron Streaming / Unified / 3.5 Lite,
  Qwen3-ASR, Bark 3.0 Clean, Cohere Transcribe), Cohere Transcribe 2 and 2
  Nano (GGUF), plus Cohere Transcribe 2 Nano (Core ML/ANE, macOS 15+). See
  [docs/models.md](docs/models.md) for sizes, macOS requirements, and model
  licenses.
- **On-device cleanup:** Punctuation, inverse text normalization, filler
  removal, vocabulary boosting, writing style rules, and per-app formatting.
- **Flexible AI or fully offline:** BYOK (Anthropic, OpenAI, Google Gemini,
  OpenRouter, or custom OpenAI-compatible endpoints, with API keys stored in
  Keychain), local servers (Ollama, LM Studio), local CLIs (Claude Code, Codex
  CLI, Gemini CLI), Apple Intelligence, or pure offline mode.
- **Meetings & organization:** Local meeting recording and transcription,
  meeting templates, optional on-device OCR screen context, Projects/Folders,
  Companies, People, Tags, memos, journal, and dictionary.
- **Integrations & companion apps:** Voice commands (local CLIs or webhooks),
  optional local HTTP API & MCP (plus optional remote MCP over LAN, Tailscale,
  or public tunnels — off by default), optional peer-to-peer Wi-Fi iOS sync
  ([Packages/ResonantSync](Packages/ResonantSync),
  [iOS/ResonantMobile](iOS/ResonantMobile)), and an experimental Windows port
  ([Windows](Windows)).

## Build and run

Requires an Apple Silicon Mac, macOS 14+ (macOS 15+ for Qwen3-ASR, Bark 3.0
Clean, Nemotron 3.5 Lite, Cohere Transcribe Core ML, and Cohere Transcribe 2
Nano ANE), and Swift 6.2 (Xcode 26 or matching Command Line Tools).

```sh
swift build
swift test
RESONANT_DISTRIBUTION=community scripts/package_app.sh debug
RESONANT_DISTRIBUTION=community scripts/run_packaged_app.sh debug
```

For signed release DMGs, CI workflows, and downstream fork configuration, see
[docs/packaging.md](docs/packaging.md).

## Privacy & defaults

- **Disabled by default:** In unconfigured Community builds, hosted endpoints,
  account sign-in, analytics, crash reporting, cloud upload, webhooks, remote
  MCP, and automatic updates all start disabled.
- **Enabled locally by default:** On fresh installs, dictation and meeting audio
  retention, app context metadata, and ambient local context (active after
  onboarding) start **on**. Turn them off in **Settings › Privacy** (**Keep
  audio recordings**, **App context**, and **Ambient local context**).
- **Onboarding agent access:** Local MCP and the HTTP API start off in stored
  defaults, but onboarding preselects **Let AI coding tools use Resonant** when
  a supported coding client is installed. Uncheck it during onboarding, or
  disable both independently afterward: MCP in **Settings › AI › AI apps** and
  the HTTP API in **Settings › Privacy › Local HTTP API › Enable localhost HTTP
  API**.
- **Permissions:** macOS permissions (Microphone, Accessibility/Input
  Monitoring, Screen/System Audio Recording, Contacts, Calendar, Local Network)
  are requested only as features need them.

Review [docs/privacy-and-data.md](docs/privacy-and-data.md) and
[SECURITY.md](SECURITY.md) before using local context/API features or
redistributing builds.

## Contributing & license

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request,
[SUPPORT.md](SUPPORT.md) for community support, and [SECURITY.md](SECURITY.md)
for private security reports. Never attach recordings, transcripts, clipboard
content, database files, or API keys to a public issue.

Resonant source code is available under the [MIT License](LICENSE).
Dependencies, vendored code, and downloaded models retain their own licenses —
see [NOTICE](NOTICE) and [docs/models.md](docs/models.md).
