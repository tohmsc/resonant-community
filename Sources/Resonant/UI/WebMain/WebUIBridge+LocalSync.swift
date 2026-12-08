import Foundation
import ResonantSync

/// Bridge handlers for 100% offline, login-free local Wi-Fi/AWDL iPhone sync in Settings.
extension WebUIBridge {

    struct LocalSyncPairedDeviceDTO: Encodable, Equatable {
        let deviceId: String
        let deviceName: String
        let pairedAt: String
        let lastSyncedAt: String?
    }

    struct LocalSyncPairingSessionDTO: Encodable, Equatable {
        let payloadUri: String
        let qrDataUrl: String?
        let expiresAt: String
        let serviceName: String
        let directHost: String?
        let directPort: Int?
    }

    struct LocalSyncStatusDTO: Encodable, Equatable {
        let enabled: Bool
        let isRunning: Bool
        let serviceName: String?
        let listeningPort: Int?
        let pairedDevices: [LocalSyncPairedDeviceDTO]
        let activePairing: LocalSyncPairingSessionDTO?
        let lastSyncedAt: String?
        let lastSummary: String?
        let lastError: String?
        let pendingTranscriptions: Int
        let isTranscribingMobileAudio: Bool
    }

    private struct LocalSyncSetEnabledParams: Decodable {
        let enabled: Bool
    }

    private struct LocalSyncUnpairParams: Decodable {
        let deviceId: String
    }

    func localSyncStatus(appState: AppState) -> LocalSyncStatusDTO {
        let manager = appState.localMeetingSyncManager
        let iso = ISO8601DateFormatter()

        let devices = manager.pairedPeers.map { peer in
            LocalSyncPairedDeviceDTO(
                deviceId: peer.deviceID,
                deviceName: peer.deviceName,
                pairedAt: iso.string(from: peer.pairedAt),
                lastSyncedAt: peer.lastSyncedAt.map { iso.string(from: $0) }
            )
        }

        let pairing = manager.activePairing.map { session in
            LocalSyncPairingSessionDTO(
                payloadUri: session.payloadURI,
                qrDataUrl: session.qrDataURL,
                expiresAt: iso.string(from: session.expiresAt),
                serviceName: session.serviceName,
                directHost: session.directHost,
                directPort: session.directPort.map(Int.init)
            )
        }

        return LocalSyncStatusDTO(
            enabled: appState.settingsManager.localPhoneSyncEnabled,
            isRunning: manager.isRunning,
            serviceName: manager.serviceName,
            listeningPort: manager.listeningPort.map(Int.init),
            pairedDevices: devices,
            activePairing: pairing,
            lastSyncedAt: manager.lastSyncedAt.map { iso.string(from: $0) },
            lastSummary: manager.lastSyncSummary,
            lastError: manager.lastError,
            pendingTranscriptions: manager.pendingTranscriptionCount,
            isTranscribingMobileAudio: manager.isTranscribingMobileAudio
        )
    }

    func handleLocalSync(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        let manager = appState.localMeetingSyncManager
        await manager.ensureIdentityHydrated()

        switch method {
        case "localSync.status":
            return localSyncStatus(appState: appState)

        case "localSync.setEnabled":
            let decoded = try BridgeParams.decode(
                LocalSyncSetEnabledParams.self,
                from: params,
                errorDescription: "localSync.setEnabled requires an enabled boolean"
            )
            // Setting `localPhoneSyncEnabled` posts `.localPhoneSyncEnabledChanged`,
            // which AppState observes to start/stop `LocalMeetingSyncManager` once.
            appState.settingsManager.localPhoneSyncEnabled = decoded.enabled
            return localSyncStatus(appState: appState)

        case "localSync.startPairing":
            _ = try await manager.startPairingSession()
            return localSyncStatus(appState: appState)

        case "localSync.cancelPairing":
            manager.cancelPairingSession()
            return localSyncStatus(appState: appState)

        case "localSync.unpairDevice":
            let decoded = try BridgeParams.decode(
                LocalSyncUnpairParams.self,
                from: params,
                errorDescription: "localSync.unpairDevice requires a deviceId"
            )
            let trimmed = decoded.deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw BridgeError(errorDescription: "localSync.unpairDevice requires a non-empty deviceId")
            }
            await manager.unpairDeviceAsync(deviceID: trimmed)
            return localSyncStatus(appState: appState)

        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }
}
