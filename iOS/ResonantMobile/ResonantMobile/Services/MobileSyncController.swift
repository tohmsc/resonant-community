import Foundation
import Network
import Observation
import ResonantSync
import UIKit

/// Coordinates Bonjour/AWDL discovery, QR pairing, and automatic + manual two-way sync
/// between ResonantMobile on iPhone and Resonant on macOS.
@MainActor
@Observable
final class MobileSyncController {
    private(set) var pairedMacs: [PairedPeerRecord] = []
    private(set) var discoveredPeers: [DiscoveredSyncPeer] = []
    private(set) var progress: SyncProgressState = .idle
    private(set) var isSyncing: Bool = false
    private(set) var lastSyncedAt: Date?
    private(set) var lastSummary: SyncSessionSummary?
    private(set) var lastError: String?

    @ObservationIgnored let identityStore: SyncIdentityStore
    @ObservationIgnored private let client: LocalSyncClient
    @ObservationIgnored private let browser: LocalSyncBrowser
    @ObservationIgnored private let store: MobileMeetingStore
    @ObservationIgnored private var localDeviceIDCache: String = "iphone"
    @ObservationIgnored private var lastAutoSyncAttemptAt: Date?
    @ObservationIgnored private var activeSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeSyncID: UUID?
    @ObservationIgnored private var activeSyncPeerID: String?
    @ObservationIgnored private var pendingResyncPeerID: String?

    init(
        store: MobileMeetingStore,
        identityStore: SyncIdentityStore = SyncIdentityStore(storage: KeychainSyncSecretStorage())
    ) {
        self.store = store
        self.identityStore = identityStore
        let deviceName = UIDevice.current.name
        self.client = LocalSyncClient(identityStore: identityStore, defaultDeviceName: deviceName)
        self.browser = LocalSyncBrowser()

        if let identity = try? identityStore.loadOrCreateIdentity(defaultDeviceName: deviceName) {
            self.localDeviceIDCache = identity.deviceID
        }
        self.pairedMacs = identityStore.pairedPeers()
        self.lastSyncedAt = pairedMacs.compactMap(\.lastSyncedAt).max()

        browser.onPeersChanged = { [weak self] peers in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discoveredPeers = peers
                self.maybeAutoSyncOnDiscovery()
            }
        }
        browser.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.lastError = message
            }
        }
    }

    var localDeviceID: String {
        localDeviceIDCache
    }

    var primaryPairedMac: PairedPeerRecord? {
        pairedMacs.first
    }

    func isPeerNearby(_ peer: PairedPeerRecord) -> Bool {
        browser.matchingEndpoint(for: peer) != nil
    }

    func startDiscovery() {
        pairedMacs = identityStore.pairedPeers()
        browser.start()
    }

    func stopDiscovery() {
        browser.stop()
    }

    func handleForegroundActive() {
        startDiscovery()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            await autoSyncIfReady()
        }
    }

    /// Pairs with a Mac from a scanned QR URI or pasted payload string, then immediately kicks off
    /// the initial two-way sync without blocking the pairing sheet on large media transfers.
    func pair(
        rawPayload: String,
        manualHost: String? = nil,
        manualPort: UInt16? = nil
    ) async throws -> PairedPeerRecord {
        lastError = nil
        let payload = try SyncPairingPayload.parse(rawPayload)

        let manualEndpoint: NWEndpoint?
        if let host = manualHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty,
           let port = manualPort, port > 0 {
            manualEndpoint = try LocalSyncClient.directEndpoint(host: host, port: port)
        } else {
            manualEndpoint = nil
        }

        let pairEndpoint = manualEndpoint
            ?? discoveredPeers.first(where: { $0.serviceName == payload.serviceName })?.endpoint

        let paired = try await client.pair(
            payload: payload,
            endpoint: pairEndpoint,
            onProgress: { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.progress = state
                }
            }
        )

        pairedMacs = identityStore.pairedPeers()
        lastAutoSyncAttemptAt = nil

        // Kick off the first two-way sync immediately using the fresh host:port + Bonjour race
        // so meetings and dictionary arrive right away without needing a manual resync.
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncNow(peer: paired, explicitEndpoint: manualEndpoint)
        }
        return paired
    }

    func unpair(deviceID: String) {
        // Immediately cancel any active transfer with the revoked peer before removing its pin.
        if pendingResyncPeerID == deviceID {
            pendingResyncPeerID = nil
        }
        var releasedActiveSlot = false
        if activeSyncPeerID == deviceID {
            activeSyncTask?.cancel()
            activeSyncTask = nil
            activeSyncID = nil
            activeSyncPeerID = nil
            isSyncing = false
            progress = .idle
            releasedActiveSlot = true
        }
        do {
            try identityStore.removePairedPeer(deviceID: deviceID)
            pairedMacs = identityStore.pairedPeers()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        if releasedActiveSlot {
            drainPendingResyncIfIdle()
        }
    }

    func syncNow(
        peer: PairedPeerRecord? = nil,
        explicitEndpoint: NWEndpoint? = nil,
        includeSavedDirectHint: Bool = true
    ) async {
        guard let requestedPeer = peer ?? primaryPairedMac,
              let targetPeer = identityStore.pairedPeer(deviceID: requestedPeer.deviceID) else {
            lastError = "Pair with your Mac first to sync meetings."
            return
        }
        if isSyncing {
            // Queue one automatic follow-up pass when a recording is saved or Sync is tapped
            // while an initial/background sync is already in flight.
            pendingResyncPeerID = targetPeer.deviceID
            return
        }

        isSyncing = true
        lastError = nil
        progress = .connecting
        let syncID = UUID()
        activeSyncID = syncID
        activeSyncPeerID = targetPeer.deviceID

        let resolvedEndpoint: NWEndpoint?
        if let explicitEndpoint {
            resolvedEndpoint = explicitEndpoint
        } else if let nearby = browser.matchingEndpoint(for: targetPeer) {
            resolvedEndpoint = nearby.endpoint
        } else {
            resolvedEndpoint = nil
        }

        let syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeSyncID == syncID {
                    self.activeSyncID = nil
                    self.activeSyncTask = nil
                    self.activeSyncPeerID = nil
                    self.isSyncing = false
                    self.drainPendingResyncIfIdle()
                }
            }

            do {
                guard !Task.isCancelled,
                      self.identityStore.pairedPeer(deviceID: targetPeer.deviceID)?.signingPublicKeyBase64 == targetPeer.signingPublicKeyBase64 else {
                    if self.activeSyncID == syncID { self.progress = .idle }
                    return
                }
                let summary = try await self.client.sync(
                    with: targetPeer,
                    endpoint: resolvedEndpoint,
                    includeSavedDirectHint: includeSavedDirectHint,
                    storage: self.store.makeSyncAdapter(),
                    onProgress: { [weak self] state in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeSyncID == syncID else { return }
                            self.progress = state
                        }
                    }
                )
                guard !Task.isCancelled,
                      self.identityStore.pairedPeer(deviceID: targetPeer.deviceID)?.signingPublicKeyBase64 == targetPeer.signingPublicKeyBase64 else {
                    if self.activeSyncID == syncID { self.progress = .idle }
                    return
                }
                self.pairedMacs = self.identityStore.pairedPeers()
                self.lastSummary = summary
                self.lastSyncedAt = summary.completedAt
                self.lastError = nil
                self.progress = .completed(summary)
            } catch {
                guard !Task.isCancelled,
                      self.identityStore.pairedPeer(deviceID: targetPeer.deviceID)?.signingPublicKeyBase64 == targetPeer.signingPublicKeyBase64 else {
                    if self.activeSyncID == syncID { self.progress = .idle }
                    return
                }
                self.lastError = error.localizedDescription
                self.progress = .failed(error.localizedDescription)
            }
        }

        activeSyncTask = syncTask
        await syncTask.value
    }

    func syncDirect(host: String, port: UInt16) async {
        guard let targetPeer = primaryPairedMac else {
            lastError = "Pair with your Mac first."
            return
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0 else {
            lastError = "Enter a valid host and port."
            return
        }
        do {
            let endpoint = try LocalSyncClient.directEndpoint(host: trimmedHost, port: port)
            try? identityStore.markSynced(
                deviceID: targetPeer.deviceID,
                at: targetPeer.lastSyncedAt ?? Date(),
                host: trimmedHost,
                port: port
            )
            await syncNow(peer: targetPeer, explicitEndpoint: endpoint)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Auto-Sync Throttling

    private func maybeAutoSyncOnDiscovery() {
        Task { @MainActor in
            await autoSyncIfReady()
        }
    }

    private func drainPendingResyncIfIdle() {
        guard !isSyncing, let queuedPeerID = pendingResyncPeerID else { return }
        pendingResyncPeerID = nil
        if let queuedPeer = identityStore.pairedPeer(deviceID: queuedPeerID) {
            Task { @MainActor [weak self] in
                await self?.syncNow(peer: queuedPeer)
            }
        }
    }

    private func autoSyncIfReady() async {
        guard !isSyncing, let targetPeer = primaryPairedMac else { return }
        // Passive discovery/foreground auto-sync only connects to a live Bonjour-advertised
        // Resonant service (never probing stale saved IPs on unrelated Wi-Fi networks).
        // Immediate post-pair sync and manual "Sync now" still race direct host:port + Bonjour.
        guard let discovered = browser.matchingEndpoint(for: targetPeer) else { return }
        if let lastAttempt = lastAutoSyncAttemptAt, Date().timeIntervalSince(lastAttempt) < 15 {
            return
        }
        lastAutoSyncAttemptAt = Date()
        await syncNow(
            peer: targetPeer,
            explicitEndpoint: discovered.endpoint,
            includeSavedDirectHint: false
        )
    }
}
