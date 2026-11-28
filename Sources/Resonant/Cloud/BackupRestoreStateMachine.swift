import Foundation

/// Pure, deterministic state machine for Resonant's optional Cloudflare D1
/// backup, restore, new-device setup link, and self-hosted endpoint validation.
/// Mirrors `resonantos-site/lib/state-machines/backup-restore.ts` 1:1.
struct BackupRestoreStateMachine: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
        case idle
        case validatingEndpoint = "validating_endpoint"
        case backingUp = "backing_up"
        case restoring
        case mintingSetupToken = "minting_setup_token"
        case redeemingSetupToken = "redeeming_setup_token"
        case synced
        case restored
        case setupTokenReady = "setup_token_ready"
        case failed
    }

    enum Event: Equatable, Sendable {
        case beginEndpointValidation(serverURL: String)
        case endpointValidated
        case beginBackup(deviceName: String)
        case backupSucceeded(snapshotId: String, byteSize: Int, at: Date)
        case beginRestore(snapshotId: String?)
        case restoreSucceeded(snapshotId: String, at: Date)
        case beginMintSetupToken
        case setupTokenMinted(token: String, setupURL: String, expiresAt: Date)
        case beginRedeemSetupToken(token: String)
        case fail(message: String, recoverable: Bool)
        case reset

        var name: String {
            switch self {
            case .beginEndpointValidation: "BEGIN_ENDPOINT_VALIDATION"
            case .endpointValidated: "ENDPOINT_VALIDATED"
            case .beginBackup: "BEGIN_BACKUP"
            case .backupSucceeded: "BACKUP_SUCCEEDED"
            case .beginRestore: "BEGIN_RESTORE"
            case .restoreSucceeded: "RESTORE_SUCCEEDED"
            case .beginMintSetupToken: "BEGIN_MINT_SETUP_TOKEN"
            case .setupTokenMinted: "SETUP_TOKEN_MINTED"
            case .beginRedeemSetupToken: "BEGIN_REDEEM_SETUP_TOKEN"
            case .fail: "FAIL"
            case .reset: "RESET"
            }
        }
    }

    struct TransitionRecord: Equatable, Sendable {
        let from: Phase
        let event: String
        let to: Phase
        let at: Date
    }

    enum TransitionError: LocalizedError, Equatable, Sendable {
        case invalidTransition(from: Phase, event: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .invalidTransition(_, _, let reason):
                reason
            }
        }
    }

    private static let maxHistory = 32

    private(set) var phase: Phase = .idle
    private(set) var serverURL: String
    private(set) var endpointVerified: Bool
    private(set) var lastSnapshotId: String?
    private(set) var lastSyncedAt: Date?
    private(set) var lastRestoredAt: Date?
    private(set) var lastByteSize: Int?
    private(set) var setupToken: String?
    private(set) var setupURL: String?
    private(set) var setupExpiresAt: Date?
    private(set) var errorMessage: String?
    private(set) var recoverable: Bool = true
    private(set) var history: [TransitionRecord] = []

    init(serverURL: String = SelfHostEndpointConfig.defaultServerURL) {
        let config = SelfHostEndpointConfig(serverURL: serverURL)
        self.serverURL = config.serverURL
        self.endpointVerified = !config.isCustomServer
    }

    private var isIdleLike: Bool {
        switch phase {
        case .idle, .synced, .restored, .setupTokenReady, .failed:
            true
        case .validatingEndpoint, .backingUp, .restoring, .mintingSetupToken, .redeemingSetupToken:
            false
        }
    }

    @discardableResult
    mutating func handle(_ event: Event, now: Date = Date()) -> Result<Phase, TransitionError> {
        switch event {
        case .beginEndpointValidation(let rawURL):
            guard isIdleLike else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot validate endpoint while in \(phase.rawValue)."))
            }
            switch SelfHostEndpointConfig.validate(rawURL) {
            case .failure(let err):
                return .failure(.invalidTransition(from: phase, event: event.name, reason: err.localizedDescription))
            case .success(let normalized):
                serverURL = normalized
                endpointVerified = false
                errorMessage = nil
                record(event: event.name, to: .validatingEndpoint, at: now)
                return .success(phase)
            }

        case .endpointValidated:
            guard phase == .validatingEndpoint else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot complete endpoint validation from \(phase.rawValue)."))
            }
            endpointVerified = true
            errorMessage = nil
            record(event: event.name, to: .idle, at: now)
            return .success(phase)

        case .beginBackup(let deviceName):
            guard isIdleLike else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot start backup while in \(phase.rawValue)."))
            }
            guard endpointVerified else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Server endpoint must be verified before backing up."))
            }
            guard !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Device name is required to create a backup."))
            }
            errorMessage = nil
            record(event: event.name, to: .backingUp, at: now)
            return .success(phase)

        case .backupSucceeded(let snapshotId, let byteSize, let at):
            guard phase == .backingUp else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot complete backup from \(phase.rawValue)."))
            }
            guard !snapshotId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, byteSize >= 0 else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Invalid backup receipt."))
            }
            lastSnapshotId = snapshotId
            lastSyncedAt = at
            lastByteSize = byteSize
            errorMessage = nil
            record(event: event.name, to: .synced, at: at)
            return .success(phase)

        case .beginRestore:
            guard isIdleLike else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot start restore while in \(phase.rawValue)."))
            }
            guard endpointVerified else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Server endpoint must be verified before restoring."))
            }
            errorMessage = nil
            record(event: event.name, to: .restoring, at: now)
            return .success(phase)

        case .restoreSucceeded(let snapshotId, let at):
            guard phase == .restoring || phase == .redeemingSetupToken else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot complete restore from \(phase.rawValue)."))
            }
            guard !snapshotId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Restored snapshot ID is required."))
            }
            lastSnapshotId = snapshotId
            lastRestoredAt = at
            errorMessage = nil
            record(event: event.name, to: .restored, at: at)
            return .success(phase)

        case .beginMintSetupToken:
            guard isIdleLike else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot mint setup token while in \(phase.rawValue)."))
            }
            guard endpointVerified else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Server endpoint must be verified before minting setup token."))
            }
            errorMessage = nil
            record(event: event.name, to: .mintingSetupToken, at: now)
            return .success(phase)

        case .setupTokenMinted(let token, let url, let expiresAt):
            guard phase == .mintingSetupToken else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot store setup token from \(phase.rawValue)."))
            }
            guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  expiresAt > now
            else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Invalid setup token metadata."))
            }
            setupToken = token
            setupURL = url
            setupExpiresAt = expiresAt
            errorMessage = nil
            record(event: event.name, to: .setupTokenReady, at: now)
            return .success(phase)

        case .beginRedeemSetupToken(let token):
            guard isIdleLike else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot redeem setup token while in \(phase.rawValue)."))
            }
            guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Setup token must not be empty."))
            }
            errorMessage = nil
            record(event: event.name, to: .redeemingSetupToken, at: now)
            return .success(phase)

        case .fail(let message, let isRecoverable):
            guard phase != .idle else {
                return .failure(.invalidTransition(from: phase, event: event.name, reason: "Cannot fail from idle without an active operation."))
            }
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            errorMessage = trimmed.isEmpty ? "Operation failed." : trimmed
            recoverable = isRecoverable
            record(event: event.name, to: .failed, at: now)
            return .success(phase)

        case .reset:
            errorMessage = nil
            recoverable = true
            record(event: event.name, to: .idle, at: now)
            return .success(phase)
        }
    }

    private mutating func record(event: String, to next: Phase, at: Date) {
        let entry = TransitionRecord(from: phase, event: event, to: next, at: at)
        phase = next
        history.append(entry)
        if history.count > Self.maxHistory {
            history.removeFirst(history.count - Self.maxHistory)
        }
    }
}
