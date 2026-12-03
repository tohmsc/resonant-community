# iOS Offline Companion & Local P2P Sync

Resonant's iPhone companion app (`ResonantMobile`) pairs directly with macOS Resonant over **local Wi-Fi and Apple Wireless Direct Link (AWDL / Bluetooth P2P)** with **zero login, zero cloud servers, and end-to-end Curve25519 + ChaCha20-Poly1305 encryption**.

---

## Architecture Overview

### 1. Shared Cross-Platform Package (`Packages/ResonantSync`)
`ResonantSync` is a pure-Swift package supporting **macOS 14+** and **iOS 17+** (zero AppKit/UIKit dependencies):

- **Models (`Sources/ResonantSync/Models/`):**
  - `SyncMeetingRecord`: Canonical Codable/Sendable meeting payload (title, timestamps, duration, word count, notes, post-meeting notes, summary, enhanced notes, markdown transcript, calendar context, speaker aliases, action items, bookmarks, folder/template IDs, pin state, audio filename/size/SHA-256, `needsTranscription`, `syncUpdatedAt`, `syncDeletedAt`, `sourceDeviceID`).
  - `SyncManifest`, `SyncManifestEntry`, `SyncDiffPlan`, `SyncDiffEngine`: Deterministic **Last-Write-Wins (LWW)** diff engine using millisecond-precision `syncUpdatedAt` with lexicographical `sourceDeviceID` tie-breaking. Deletions propagate via `syncDeletedAt` tombstones, and audio is only transferred when missing or when its SHA-256 digest differs.
  - `SyncPairingPayload` & `PairedPeerRecord`: Encodes/parses `resonant-sync://pair?v=1&...` URIs (and JSON fallback) carrying `deviceID`, `deviceName`, Curve25519 signing public key, one-time pairing token, expiry timestamp, Bonjour service name, and optional direct `host`/`port` hint for Simulator testing.

- **Crypto & Identity (`Sources/ResonantSync/Crypto/`):**
  - `SyncIdentityStore`: Generates and persists a device's Curve25519 Ed25519 signing keypair and pinned peer public keys in the Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), with an injectable `InMemorySyncSecretStorage` for unit tests.
  - `SyncWireCrypto`:
    1. **Length-prefixed framing** (4-byte big-endian length header, 16 MiB cap).
    2. **Mutually-authenticated handshake**: Client and server exchange ephemeral `Curve25519.KeyAgreement` public keys + 32-byte nonces, each signed with their long-term Ed25519 signing key over the handshake transcript.
    3. **Authorization**:
       - `mode == .pair`: Server requires an active, non-expired pairing window before establishing the ephemeral ECDH + Ed25519-authenticated `ChaChaPoly` channel. The QR `pairingToken` **never** crosses plaintext TCP: after verifying the Mac's QR-pinned Ed25519 signing key, the client proves possession of `pairingToken` inside the encrypted channel via a transcript-bound `HMAC<SHA256>` proof, and the server atomically validates and consumes that exact session before pinning the peer.
       - `mode == .sync`: Server rejects any peer whose `deviceID` and Curve25519 public key are not pinned in Keychain (and re-checks on every transfer message; unpairing immediately closes live connections). Client likewise verifies the server's pinned key before sending any meeting data.
    4. **Authenticated Encryption**: `HKDF<SHA256>` derives directional `c2s` and `s2c` 256-bit keys bound to the handshake transcript hash. All post-handshake frames use `ChaChaPoly` AEAD with strictly monotonic 64-bit nonces and transcript-hash AAD.

- **P2P Transport (`Sources/ResonantSync/Transport/`):**
  - Built on Apple's `Network.framework` (`NWListener`, `NWBrowser`, `NWConnection`) with `includePeerToPeer = true` and Bonjour service type `_resonant-sync._tcp`.
  - `LocalSyncStorageAdapter` protocol decouples the wire engine from macOS SwiftData (`MacMeetingSyncStorageAdapter`) and iOS Application Support storage (`MobileMeetingSyncAdapter`).
  - Binary M4A audio streams in **256 KiB encrypted chunks** with streaming SHA-256 and byte-count verification before atomically moving into local storage.
  - Wire protocol v2 transfers meeting records larger than 4 MiB in 256 KiB encrypted chunks. The receiver applies the full record after checking its encoded size and meeting ID. A record above the 128 MiB encoded limit fails the sync explicitly. Both devices must run v2 to sync. Existing pairings carry over.

### 2. Mac-Offloaded Local Transcription Flow
1. On iPhone, record an in-person meeting in **Room Mode** (`MobileAudioRecorder` writes compressed AAC `.m4a` with background audio enabled) or import an existing audio file (`.m4a`, `.wav`, `.mp3`, `.caf`).
2. `MobileMeetingStore` stores the meeting locally with `needsTranscription = true` and marks it with a **"Waiting for Mac transcription"** badge.
3. When the iPhone comes near the paired Mac (same Wi-Fi or AWDL), `MobileSyncController` automatically connects and pushes the meeting record + chunked `.m4a` audio to `LocalMeetingSyncManager` in byte-budgeted frames (4 MiB target batch, safely under the 16 MiB frame ceiling).
4. macOS verifies the SHA-256 checksum against the winning revision, persists the `MeetingEntry` + audio tagged `offlineSyncOnly = true`, and automatically queues Resonant's strictly local `MeetingRecorderManager.importAudioFile(..., localOnly: true)` pipeline (never routing to Deepgram, Convex email, remote AI providers, or webhooks).
5. Once local transcription and speaker diarization finish on Mac, Resonant non-destructively merges transcription-derived fields into the live `MeetingEntry` (without overwriting newer user notes or resurrecting deleted rows), sets `needsRemoteTranscription = false`, marks `audioOmittedByPolicy = true` if macOS "Save Audio" is off, and stamps `syncUpdatedAt = Date()`.
6. On the next sync, the full transcript and summary sync straight back to the iPhone with zero duplicate meetings and zero audio re-transfer (and without re-uploading discarded audio when Mac Save Audio is off).

---

## Building & Running on iPhone (Xcode)

1. Open `iOS/ResonantMobile/ResonantMobile.xcodeproj` in **Xcode 16+** (SwiftPM automatically resolves the local `../../Packages/ResonantSync` package).
2. Select the **ResonantMobile** target → **Signing & Capabilities**:
   - Choose your Apple Developer **Team** (Personal Team works for local development).
   - If needed, customize the Bundle Identifier (default: `com.resonance.resonant.mobile`).
3. Connect a physical iPhone (iOS 17+) via USB/Wi-Fi, select it as the run destination, and press **⌘R**.
4. Accept the **Local Network**, **Microphone**, **Camera** (for QR pairing), and optional **Calendar** prompts on first use.

> **Tip (iOS Simulator):** To build from the command line once Xcode is installed:
> ```bash
> xcodebuild \
>   -project iOS/ResonantMobile/ResonantMobile.xcodeproj \
>   -scheme ResonantMobile \
>   -destination 'platform=iOS Simulator,name=iPhone 16' \
>   build
> ```

---

## Pairing & Testing Sync

### On a Physical iPhone (Wi-Fi / AWDL)
1. Launch **Resonant** on your Mac and open **Settings → Meetings → iPhone Sync (Offline)**.
2. Ensure **Sync meetings directly with iPhone** is enabled (on by default), then click **Pair iPhone**.
   - A 5-minute QR code and copyable `resonant-sync://pair?...` code appear.
3. On iPhone, open **ResonantMobile → Sync → Pair with Mac** (or tap the sync banner on the Meetings tab).
4. Point the camera at the QR code on your Mac.
   - The devices complete the Curve25519 handshake, pin each other's public keys in Keychain, and immediately perform an initial two-way sync.

### On iOS Simulator (Manual Code Paste Fallback)
1. Click **Pair iPhone** on macOS Resonant and click **Copy pairing code**.
2. In **ResonantMobile → Pair with Mac**, tap **Paste** in the **Pairing Code Fallback** box (the copied URI already embeds your Mac's local IP and ephemeral listener port for direct fallback) and tap **Pair with Mac**.
3. For subsequent manual syncs in Simulator, use **Sync → Direct Connect (Simulator / LAN)** with `127.0.0.1` and the listening port shown on your Mac.

### Running Automated Protocol & Loopback Tests
```bash
cd Packages/ResonantSync
swift test
```
The suite verifies manifest diffing, LWW conflict resolution, tombstones, pairing URI/JSON parsing, Curve25519 + ChaChaPoly AEAD tamper rejection, custom dictionary sync + `SyncDictionaryApplier`, and a full loopback `LocalSyncServer` ↔ `LocalSyncClient` session with QR pairing, unpaired-peer rejection, note edit convergence, deletion tombstones, and multi-chunk binary audio transfer.

---

## Offline Voice-Typing Keyboard (`ResonantKeyboard`) & Dictionary Sync

`ResonantKeyboard` is a **100% documented, App Store–safe iOS keyboard extension** (`com.apple.keyboard-service`) that enables voice typing in Messages, Slack, Mail, Notes, and any other iOS text field without cloud servers or private APIs.

### How the Authenticated App Group IPC & Voice Session Works
Because iOS keyboard extensions cannot record from the microphone directly — and iOS suspends an idle containing app in the background (Darwin notifications do not wake a suspended app) — Resonant uses Apple's documented App Group IPC + containing-app on-device Speech architecture (fully compliant with App Review §2.5.4 and §4.4.1, with zero silent audio keep-alive hacks and zero `openURL:` selector dispatch from the keyboard):

1. **Separated App Group Channels & Darwin Doorbell (`iOS/ResonantMobile/Shared/SharedDictationIPC.swift`):**
   - Both `ResonantMobile` and `ResonantKeyboard` share App Group `group.com.resonance.resonant.mobile` and declare `PrivacyInfo.xcprivacy` (`1C8F.1`).
   - **App-owned status file (`shared-dictation-status.json`)** records foreground state, active capture, and the destination of the last completed transcript. The keyboard can start a capture while the armed app is in the foreground and stop a live capture after switching apps.
   - **Keyboard-owned command queue (`shared-dictation-commands.json`)** is written exclusively by `ResonantKeyboard` via `NSFileCoordinator` with monotonic sequences and immutable `(captureID, documentID)` bindings, so heartbeats never overwrite Start/Stop/Cancel commands and rapid hold+release cannot clobber Start.
   - **Volatile audio level channel** writes RMS meter levels at ≤ 10 Hz to App Group `UserDefaults` (zero JSON file I/O per audio buffer).
   - `CFNotificationCenterGetDarwinNotifyCenter()` acts purely as a wake-up doorbell; `WarmDictationSessionManager` never starts capture without an explicitly armed session and fresh queued commands.
2. **Two Honest Offline Dictation Workflows:**
   - **Active Live Capture Handoff:** Tap **Dictate** in `ResonantMobile › Sync` (or launch `resonantmobile://dictate/warm` from a Shortcut) to begin real on-device audio capture immediately. While capture is actively running (`UIBackgroundModes: audio`), switching back to Messages/Notes/Slack lets `ResonantKeyboard` stop and insert the live transcript directly into the focused field.
   - **In-App Dictate → 1-Tap Keyboard Insert:** Dictate offline inside `ResonantMobile` and tap **Stop**; the dictionary-corrected transcript is saved to `readyForInsertTranscript` in the App Group container so `ResonantKeyboard` can insert it with **1 tap** in any app even after iOS suspends `ResonantMobile`.
   - **Document-Scoped Binding & Verified Undo:** Every keyboard-initiated capture binds `(captureID, documentIdentifier)` at Start; stopping in a different text field cancels instead of routing text to the wrong field. Verified Undo checks `documentContextBeforeInput` still ends with the exact inserted text before deleting it and clears automatically on selection/field changes.
   - **On-Device Speech Engine (`OnDeviceDictationEngine`):** Runs 100% on-device `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`) with per-session callback/timeout isolation, plus an iOS 26 `SpeechAnalyzer` seam and `MobileDictationEngine` protocol ready for local `FluidAudio` Parakeet.

### Offline Custom Dictionary Sync
- `Packages/ResonantSync` extends the encrypted P2P sync protocol with `SyncDictionaryEntry` (`spoken`, `written`, `isSuppressed`, `updatedAt`, `deletedAt`, `sourceDeviceID`) and deterministic LWW merging (`SyncDictionaryDiffEngine`).
- macOS `LocalMeetingSyncManager` exposes active and suppressed `DictionaryWord` entries (preserving `syncSourceDeviceID`) plus deletion tombstones from `DataStore`, retiring duplicate UUIDs on same-spelling collisions to prevent multi-Mac ping-pong.
- `MobileMeetingStore` persists synced entries and mirrors them into `SharedDictionaryCache` inside the App Group container so `SyncDictionaryApplier` applies whole-word, case-insensitive replacements on iPhone with zero network calls.

### Setting Up `ResonantKeyboard` in Xcode & iOS
1. Open `iOS/ResonantMobile/ResonantMobile.xcodeproj` in **Xcode 16+**.
2. Set your Apple Developer **Team** on **both** targets (`ResonantMobile` and `ResonantKeyboard`) and ensure both targets list the same App Group (`group.com.resonance.resonant.mobile`, or a team-prefixed group if required by your account — if customized, update `SharedDictationConstants.appGroupID` to match).
3. Build & run `ResonantMobile` on your iPhone (this automatically embeds `ResonantKeyboard.appex`).
4. On your iPhone, enable the keyboard:
   - Open **Settings → General → Keyboard → Keyboards → Add New Keyboard… → Resonant**.
   - Tap **Resonant Voice** and enable **Allow Full Access**.
   - *Why Full Access is needed:* iOS requires Full Access solely so the keyboard extension can read/write the local App Group container and exchange Darwin IPC signals with `ResonantMobile`. Neither the keyboard nor the app sends any dictation audio or keystrokes to the cloud.
