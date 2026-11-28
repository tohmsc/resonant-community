# Free & Offline Core + Cloudflare D1 Backup / Restore State Machine

Resonant for Mac runs **100% free and offline** with no required account and no consumer Pro paywall.
Signing in is strictly optional and connects the Mac app to either **Resonant Cloud (`https://www.onresonant.com`)** or a user/enterprise **Self-Hosted Cloudflare Worker + D1** endpoint.

## Architecture Mirror
- **Swift pure state machine:** `Sources/Resonant/Cloud/BackupRestoreStateMachine.swift`
- **Endpoint validator:** `Sources/Resonant/Cloud/SelfHostEndpointConfig.swift`
- **HTTP client & deep link parser:** `Sources/Resonant/Cloud/CloudBackupClient.swift`
- **Site TypeScript mirror:** `resonantos-site/lib/state-machines/backup-restore.ts`

## State Diagram

```mermaid
stateDiagram-v2
    [*] --> idle

    idle --> validating_endpoint : beginEndpointValidation(url) [https or localhost]
    validating_endpoint --> idle : endpointValidated [health.ok && d1Connected]
    validating_endpoint --> failed : fail

    idle --> backing_up : beginBackup(deviceName) [endpointVerified]
    synced --> backing_up : beginBackup(deviceName)
    restored --> backing_up : beginBackup(deviceName)
    backing_up --> synced : backupSucceeded(snapshotId, byteSize)
    backing_up --> failed : fail

    idle --> restoring : beginRestore(snapshotId?) [endpointVerified]
    synced --> restoring : beginRestore(snapshotId?)
    restoring --> restored : restoreSucceeded(snapshotId)
    restoring --> failed : fail

    idle --> minting_setup_token : beginMintSetupToken [endpointVerified]
    synced --> minting_setup_token : beginMintSetupToken
    minting_setup_token --> setup_token_ready : setupTokenMinted(token, setupURL, expiresAt)
    minting_setup_token --> failed : fail

    idle --> redeeming_setup_token : beginRedeemSetupToken(token)
    redeeming_setup_token --> restored : restoreSucceeded(snapshotId)
    redeeming_setup_token --> failed : fail

    failed --> idle : reset
    failed --> validating_endpoint : beginEndpointValidation(url)
```

## New Device Deep-Link Bootstrap Flow

1. On an existing Mac (or web `/account/devices`), user clicks **New Device Setup Link** (`POST /api/cloud/device-setup`).
2. Server hashes a fresh random token (`SHA-256`) into Cloudflare D1 `device_setup_tokens` with a 15-minute TTL and returns:
   `resonantmac://setup?token=<opaque>&server=<url>`
3. On the new Mac, opening the deep link parses via `SetupDeepLinkParser.parse(_:)`, validates `server` through `SelfHostEndpointConfig.validate(_:)`, and calls `POST /api/cloud/device-setup/redeem`.
4. Server atomically marks `consumed_at` (preventing replay), registers the new Mac in `devices`, and returns the latest `backup_snapshots` bundle so settings and dictionary entries restore immediately.

## Guard Invariants
- No two network mutations (`validating_endpoint`, `backing_up`, `restoring`, `minting_setup_token`, `redeeming_setup_token`) can overlap.
- Custom self-hosted URLs reject non-HTTPS (except `http://localhost` / `http://127.0.0.1`) and embedded credentials (`user:pass@host`).
- Custom endpoints cannot run backup/restore/setup-token calls until `/api/self-host/health` confirms `ok: true` and `d1Connected: true`.
