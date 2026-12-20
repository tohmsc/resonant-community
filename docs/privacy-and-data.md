# Privacy and Local Data

This document describes Resonant Community Edition's intended behavior when built
without operator service or telemetry configuration. A downstream distributor that
changes configuration or code must publish disclosures matching its build.

## Default network behavior

An unconfigured Community build has no hosted processing or authentication
endpoint. Network activity is limited to actions that the user explicitly starts:

| Destination | Trigger | Data sent |
|---|---|---|
| Hugging Face model repositories | The user downloads a speech/helper model | Standard HTTP request metadata; no transcript or recording |
| User-configured BYOK LLM provider | The user selects BYOK mode with an API key (Anthropic, OpenAI, Google Gemini, OpenRouter, or custom endpoint) | Selected transcript, dictation prompt, or meeting notes needed for that request |
| Local AI endpoint (`127.0.0.1` Ollama / LM Studio) or local subscription CLIs | The user selects Local AI or CLI mode | Local transcript or prompt over loopback or local CLI invocation |
| User-configured meeting or command webhook | The user enables a webhook or routes a voice command to it | Configured meeting or command payload, signed when a secret is set |
| Peer-to-peer local iOS sync (`_resonant-sync._tcp`) | The user pairs an iOS device over local Wi-Fi/peer-to-peer | Synced notes, dictionary, and audio between the user's paired devices |
| Loopback HTTP API | The user enables the local API (or leaves onboarding's preselected agent-access option checked) and a local client connects | Requested local records over `127.0.0.1`, protected by a bearer token |
| Remote MCP (optional, disabled by default) | The user enables Remote MCP and selects a mode | Requested local records over `Local network` (LAN binding beyond loopback), `Tailscale Serve` (private tailnet HTTPS), or public HTTPS (`Cloudflare Quick Tunnel`, `Tailscale Funnel`, or `Custom Domain`), authenticated via OAuth 2.1 or bearer token |

Analytics, crash reporting, automatic updates, cloud processing, workspace upload,
and hosted authentication remain inactive without both user opt-in and distributor
configuration. A distributor-provided service can change the network boundary; ask
that distributor for its privacy policy.

## Data stored on the Mac

Depending on enabled features, Resonant can retain:

- Delivered and raw dictation text, timestamps, modes, and delivery status
- Meeting transcripts, memos, journal entries, dictionary terms, and preferences
- Audio for dictations, memos, or meetings when the matching retention setting is on
- Application, window, browser, focused-field, clipboard, notification, and visible
  text context when context and ambient capture are on
- Recovery audio and metadata while an interrupted capture is being recovered
- Downloaded model weights and compiled Core ML artifacts
- API tokens, webhook secrets, or authentication material in macOS Keychain

Primary Community Edition user content is stored under
`~/Library/Application Support/Resonant Community/`,
including SwiftData, stream, archive, audio, and recovery files. Preferences use
the build's `CFBundleIdentifier` macOS defaults suite, while the Application
Support directory is shared across Community Edition debug, release, and any
downstream fork that has not separately namespaced its storage paths in code.
Models use FluidAudio/Core ML cache locations.

Application-support files are not end-to-end encrypted by Resonant. Protect the
macOS account, enable FileVault, secure backups, and treat copied application data
as sensitive.

The default history retention period is 90 days. On fresh installs, dictation
and meeting audio retention (`saveAudioEnabled`, `meetingSaveAudio`), app
context metadata (`contextMetadataEnabled`), and ambient local context
(`ambientContextEnabled`, active after onboarding) are **enabled by default**;
turn them off in **Settings › Privacy** (**Keep audio recordings**, **App
context**, and **Ambient local context**). Temporary recovery audio may also
exist after an interrupted recording even when long-term audio retention is off;
the recovery flow removes or resolves orphaned files on a later launch.

## Ambient context

Ambient local context is enabled by default on fresh installs and begins
collecting after onboarding (turn it off in **Settings › Privacy › Ambient local
context**). When enabled alongside app context metadata, it can periodically
inspect the frontmost application and may collect window titles, browser
URLs/tabs, focused-field or visible text, clipboard text, code-file information,
notification title/body, and communication recipient metadata.

Password-manager bundle identifiers and sensitive-looking values are filtered,
but no detector is perfect. Exclude sensitive applications and keep ambient
capture off if you work with credentials, health, legal, financial, customer, or
other confidential information. Enabling Accessibility or Screen Recording at the
macOS level does not itself enable ambient capture inside Resonant.

## MCP and local API

Initial stored settings for MCP and the local HTTP API start off. However, on a
Mac with a supported coding client installed, onboarding preselects **Let AI
coding tools use Resonant** — completing onboarding unchanged enables both MCP
registration and the local HTTP API. Uncheck that option during onboarding, or disable both independently afterward:
MCP in **Settings › AI › AI apps** and the HTTP API in **Settings › Privacy ›
Local HTTP API › Enable localhost HTTP API** (disabling MCP alone leaves the
local HTTP API running). Enabling MCP can modify
supported agent configuration files so those agents can read Resonant's local
data. Review each client before registration and disable the integration to
remove it.

The HTTP API listens only on loopback in local mode and requires the bearer
token stored in `~/.resonant-community/api.token`. That `~/.resonant-community/`
directory (including OAuth state) is shared across Community Edition debug,
release, and un-namespaced forks, and MCP registers under the `"resonant"`
server key. Keep that file private. Localhost is a security boundary, not a
guarantee: software running as your macOS user may be able to reach local
services or read user-owned files.

### Remote MCP

Remote MCP is optional and **disabled by default**. When enabled, it supports:

- **Private modes:** `This Mac only` (loopback only), `Local network` (LAN
  interface binding beyond loopback), and `Tailscale Serve` (private to your
  tailnet over HTTPS).
- **Public internet modes:** `Quick Tunnel` (Cloudflare), `Tailscale Funnel`,
  and `Custom Domain` (your own Cloudflare hostname), which expose the server
  over public HTTPS.

Remote MCP uses OAuth 2.1 (DCR + PKCE) or a bearer token for authentication.
Enabling the optional secret-path URL (`/mcp/t/<token>`) embeds the bearer token
directly in the URL path — treat that URL as a secret credential and keep remote
MCP disabled unless you need it.

## Permissions

- **Microphone:** records your voice after a dictation or meeting action.
- **Accessibility/Input Monitoring:** detects the global hotkey and delivers text
  to the frontmost app; it can also enable richer context when enabled.
- **Screen/System Audio Recording:** captures system audio for meetings.
- **Contacts:** reads names locally to improve name handling.
- **Calendar:** optionally supplies meeting hints and titles.
- **Network client:** downloads models and supports explicitly configured services,
  telemetry, updates, or webhooks.

Revoke permissions in macOS System Settings → Privacy & Security. Revocation can
disable the corresponding feature but does not delete content already stored.

## Review, deletion, and uninstall

Use Resonant's history and meeting deletion controls and storage/retention settings
first. Confirm deletions before removing data because they may include recordings
that cannot be recovered.

To fully remove an installation, quit the app, revoke its macOS
permissions, remove its Application Support data, remove its defaults domain and
Keychain items if desired, remove `~/.resonant-community/`, and undo the
`"resonant"` MCP client registrations. Note that un-namespaced Community builds
and forks share those directories and registration keys. Model caches may be
shared with other FluidAudio applications, so inspect them rather than deleting
them indiscriminately.

If you believe data crossed a boundary without consent, preserve only the minimum
synthetic reproduction information and follow [SECURITY.md](../SECURITY.md).
