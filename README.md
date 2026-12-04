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
and the deterministic cleanup pipeline run locally on your machine.

![Resonant (Open Source STT) Home, with recent dictations, meetings and memos](docs/screenshots/resonant-home.png)

## Download and install

Get the latest build from
[GitHub Releases](https://github.com/tohmsc/resonant-community/releases/latest),
or [build from source](#build-and-run).

- **macOS (Apple Silicon, macOS 14 or newer):** download
  `Resonant-Community-<version>-arm64.dmg`, open it, and drag
  **Resonant Community** to `/Applications`. Official releases are signed with a
  Developer ID and notarized by Apple. You can also install it with Homebrew:

  ```sh
  brew install --cask resonantcom/tap/resonant-community
  # later: brew upgrade --cask resonant-community
  ```

- **Windows (x64, experimental):** download
  `Resonant-Community-<version>-windows-x64.zip`, extract it, and run
  `resonant.exe`. Windows builds are not code signed yet, so SmartScreen may warn
  you: choose **More info → Run anyway**.

To check a download, compare it with `SHA256SUMS.txt` from the same release:

```sh
# macOS, in the folder with the downloads
shasum -a 256 -c SHA256SUMS.txt --ignore-missing
```

```powershell
# Windows: compare the output with the line in SHA256SUMS.txt
Get-FileHash .\Resonant-Community-<version>-windows-x64.zip -Algorithm SHA256
```

Speech models download separately, from inside the app, when you pick one.

Created by [sourcetms.com](https://sourcetms.com) ·
[@sourcetms on X](https://x.com/sourcetms)

This repository is **Resonant (Open Source STT)** (packaged as Resonant Community Edition).
It is intended to build and remain useful without a Resonant account or
Resonant-operated infrastructure.

> **Project status:** early community release. Read the privacy and model notes
> before distributing a binary or enabling optional integrations.

## What works standalone

- System-wide push-to-talk dictation and paste, with nine dictation indicators and two meeting indicators (see [Indicators](#indicators))
- Local Core ML transcription via FluidAudio (Parakeet v3 / Ultra / Unified, Nemotron Streaming / Unified / 3.5 Lite, Qwen3-ASR, Bark 3.0 Clean, and Cohere Transcribe)
- On-device punctuation, inverse text normalization, filler removal, and vocabulary boosting
- Bring-your-own-key (BYOK) LLM cleanup, transforms, and meeting notes (Anthropic, OpenAI, Google Gemini, OpenRouter, or custom OpenAI-compatible endpoints stored in Keychain), local AI servers (Ollama, LM Studio), local CLI tools (Claude Code, Codex CLI, Gemini CLI), Apple Intelligence, and full offline mode
- Commands for voice-triggered routing to local CLIs or configured webhooks with streaming replies
- Local meeting recording and transcription, meeting templates, Projects/Folders, Companies, People, Tags, and unified memory
- Local history, memos, journal, dictionary, per-app formatting preferences, simplified onboarding, and optional peer-to-peer Wi-Fi/local network iOS companion sync ([Packages/ResonantSync](Packages/ResonantSync), [iOS/ResonantMobile](iOS/ResonantMobile))
- Optional local HTTP API, MCP registration, HMAC-signed meeting webhooks, and experimental Windows port ([Windows](Windows))

Model weights are downloaded separately and have their own licenses and system
requirements. See [docs/models.md](docs/models.md) before selecting or
redistributing a model.

## Indicators

An indicator shows that Resonant is listening. Choose one for dictation and one
for meetings in **Settings › Indicators**.

| | |
|---|---|
| ![Top Notch](docs/screenshots/indicators/01-top-notch.png) **Top Notch** · dictation | ![Bottom Pill](docs/screenshots/indicators/02-bottom-pill.png) **Bottom Pill** · dictation |
| ![Glass Orb](docs/screenshots/indicators/03-glass-orb.png) **Glass Orb** · dictation | ![Caret Dot](docs/screenshots/indicators/04-caret-dot.png) **Caret Dot** · dictation |
| ![Screen Edge](docs/screenshots/indicators/10-meeting-screen-edge.png) **Screen Edge** · meeting | ![Top Notch](docs/screenshots/indicators/11-meeting-top-notch.png) **Top Notch** · meeting |

Bezel Slit, Menu Bar Glyph, Left Margin Sliver, Corner Chamfer and Window
Corner Pip are also available. See [docs/indicators.md](docs/indicators.md) for
all 11 indicators, with sizes and placement.

## What is not included

Some source modules support optional hosted Resonant services, including
account sign-in, cloud enrichment, email delivery, and public sharing. Those
hosted server deployments are not included in this repository. An unconfigured
Community build has no hosted-service endpoint and does not expose hosted
account features, while BYOK, local AI servers, and local subscription CLIs
work standalone.

A distributor can connect a compatible service at package time, but then becomes
responsible for that service, its privacy policy, security, user consent, and
operating costs.

## Safety defaults

In an unconfigured Community build, these features start disabled:

- Analytics and crash reporting
- Cloud processing and workspace upload
- Ambient context, clipboard, browser-tab, notification, and focused-field capture
- Saving dictation audio (passive voice enrollment is not included)
- Meeting recording and meeting-audio retention
- MCP registration and the local HTTP API
- Meeting webhooks, command webhooks, and automatic email footers
- Automatic update checks

Enabling a local feature can still expose sensitive information. For example,
ambient context may read visible text and clipboard content, and MCP clients can
query locally retained dictations. Review [docs/privacy-and-data.md](docs/privacy-and-data.md)
before opting in.

## Requirements

- Apple Silicon Mac
- macOS 14 or newer (macOS 15 or newer for Qwen3-ASR, Bark 3.0 Clean, Nemotron 3.5 Lite, and Cohere Transcribe)
- Swift 6.2 toolchain (Xcode 26 or matching Swift 6.2 Command Line Tools, matching `Package.swift`)
- Several gigabytes of free disk space for dependencies, builds, and models

Parakeet v3 is the default model and supports macOS 14. All Speech models download
weights directly from Hugging Face when you select them; see
[docs/models.md](docs/models.md) for per-model licensing cautions (in particular,
verify upstream notices and check Cohere derivative terms before commercial use
or redistribution).

## Build and run

Clone the repository, then:

```sh
swift build
swift test
scripts/package_app.sh debug
scripts/run_packaged_app.sh debug
```

`swift build` compiles the Swift package. `scripts/package_app.sh` assembles the
runnable `Resonant Community.app`, embeds its frameworks, and uses an Apple Development
identity when available or ad-hoc signing for a local build.

To exercise the production-mode Community package without a private signing
identity or telemetry account:

```sh
RESONANT_DISTRIBUTION=community \
RESONANT_RELEASE_BUILD=1 \
RESONANT_CODESIGN_IDENTITY=- \
scripts/package_app.sh release
```

That artifact is suitable for local verification, not broad distribution:
public downloads should be signed with your own Developer ID and notarized by
your Apple developer account.

The first model download is a separate network operation. The app should show
the selected model and approximate size before downloading it.

### Release packages (for forks and contributors)

`scripts/package_community_release.sh` builds a distributable
`Resonant-Community-<version>-arm64.dmg` and a matching `SHA256SUMS.txt`. It
has no built-in Apple IDs, team IDs, or service URLs, and it scrubs remote
service configuration unless `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1` is set.

```sh
scripts/package_community_release.sh --plain-dmg --output-dir release
```

- Signing uses `RESONANT_CODESIGN_IDENTITY`, else the first
  `Developer ID Application:` identity in your keychain, else ad-hoc signing.
  An ad-hoc DMG is for local testing only: it is not notarized, and Gatekeeper
  blocks it on other Macs.
- With a Developer ID identity and notarization credentials
  (`APPLE_API_KEY` + `APPLE_API_KEY_ID` + `APPLE_API_ISSUER`, or `APPLE_ID` +
  `APPLE_APP_SPECIFIC_PASSWORD` + `APPLE_TEAM_ID`), the script notarizes and
  staples both the app and the DMG. `--skip-notarize` signs without notarizing.
- `--styled-dmg` adds the Finder background and icon layout; it needs a
  logged-in desktop session. `--plain-dmg` is the default in CI.

[`.github/workflows/community-release.yml`](.github/workflows/community-release.yml)
runs on `v*` tags and by hand. It builds the macOS DMG and the Windows zip,
creates the GitHub Release if it does not exist, uploads only assets the release
does not have yet (unless you run it with **overwrite**), and regenerates
`SHA256SUMS.txt`. It works in a fork with no secrets and then produces an
ad-hoc signed DMG. To ship a notarized DMG from CI, add the
`APPLE_DEVELOPER_ID_CERT_P12` (base64) and `APPLE_DEVELOPER_ID_CERT_PASSWORD`
secrets and one set of notarization secrets listed in the workflow file.

### macOS permissions

Resonant asks for permissions as features need them:

| Permission | Why it is used |
|---|---|
| Microphone | Record your voice for dictation and meetings |
| Accessibility and Input Monitoring | Listen for the global hotkey and paste into the frontmost app |
| Screen/System Audio Recording | Capture the other side of a meeting when meeting recording is enabled |
| Contacts | Improve recognition of names, on device |
| Calendar | Optionally detect and title meetings |
| Local Network | Optional peer-to-peer Wi-Fi sync with your paired iPhone |

The app is not sandboxed and disables library validation because it uses global
event taps, Accessibility APIs, and system-audio capture. That makes dependency,
update, and signing hygiene especially important. See [SECURITY.md](SECURITY.md).

## Package-time configuration

No operational keys or service endpoints belong in source control. The package
scripts read optional values from the environment; maintainers may keep local
values in the ignored `.env.local` file.

| Variable | Purpose | Unset behavior |
|---|---|---|
| `RESONANT_DISTRIBUTION` | Select `community` or a downstream `official` flavor | `community` |
| `RESONANT_APP_ENV` | Select development or production defaults for that flavor | Development for debug, production for release |
| `RESONANT_CONVEX_CLOUD_URL` | Compatible hosted processing API | Hosted features unavailable |
| `RESONANT_AUTH_BASE_URL` | Compatible authentication service | Sign-in unavailable |
| `RESONANT_POSTHOG_API_KEY` | Distributor-owned PostHog project | Analytics client does not start |
| `RESONANT_SENTRY_DSN` | Distributor-owned Sentry project | Crash reporting does not start |
| `RESONANT_SPARKLE_FEED_URL` | Distributor-owned Sparkle appcast | Update checks remain disabled |
| `RESONANT_SPARKLE_PUBLIC_ED_KEY` | Public key for that appcast | Update checks remain disabled |
| `RESONANT_BUNDLE_IDENTIFIER` | Bundle identity for a downstream build | Community development identity |
| `RESONANT_CALLBACK_SCHEME` | URL callback scheme for that identity | Community development scheme |
| `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG` | Deliberately allow a downstream Community package to embed the caller's remote-service configuration | Remote configuration is scrubbed |

Hosted service configuration must be supplied as a coherent set; do not point a
fork at somebody else's production service. A distributable release also needs
its own bundle identifier, Developer ID signing identity, notarization, Sparkle
keypair/feed if updates are enabled, and privacy disclosures.

Local data, API token paths, and MCP registration names derive from the bundle
identifier and development/production environment. Use a bundle identifier you
control for a fork; this prevents it from reading or deleting another edition's
workspace.

## Public snapshot

Maintainers can export the reviewed public tree from a committed ref:

```sh
scripts/export_public_snapshot.sh --ref HEAD /tmp/resonant-public
```

Or include current tracked and untracked, non-ignored work without modifying the
real Git index:

```sh
scripts/export_public_snapshot.sh --working-tree /tmp/resonant-public
```

The exporter removes internal release operations and rejects known internal
identifiers and broken local Markdown links. Run a full history-aware secret
scan before publishing the resulting repository.

## Contributing and support

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request. Community
support expectations are in [SUPPORT.md](SUPPORT.md), and security reports belong
through the private process in [SECURITY.md](SECURITY.md).

Please do not attach recordings, transcripts, clipboard content, database files,
or API keys to a public issue.

## License

Resonant source code is available under the [MIT License](LICENSE). Dependencies,
vendored code, and downloaded models retain their own licenses. See [NOTICE](NOTICE)
and [docs/models.md](docs/models.md).
