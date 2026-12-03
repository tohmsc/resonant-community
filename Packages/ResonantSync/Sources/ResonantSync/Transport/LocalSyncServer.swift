import Foundation
import Network

public enum LocalSyncServerState: Sendable, Equatable {
    case stopped
    case starting
    case listening(port: UInt16, serviceName: String)
    case failed(String)
}

/// Local Wi-Fi + AWDL/Bluetooth P2P sync server hosted on macOS Resonant.
/// Uses `NWListener` advertising Bonjour `_resonant-sync._tcp` with `includePeerToPeer = true`.
public final class LocalSyncServer: @unchecked Sendable {
    private struct ActiveConnectionEntry {
        let channel: NWConnectionChannel
        let task: Task<Void, Never>
        var peerDeviceID: String?
    }

    public let identityStore: SyncIdentityStore
    public let storage: any LocalSyncStorageAdapter
    private let defaultDeviceName: String
    private let advertiseBonjour: Bool
    private let requestedPort: UInt16
    private let maxResponseBatchBytes: Int

    private let lock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.resonance.resonant.sync.listener", qos: .userInitiated)
    private var listener: NWListener?
    private var startStateBox: ContinuationStateBox<UInt16>?
    private var cachedIdentity: LocalDeviceIdentity?
    private var currentState: LocalSyncServerState = .stopped
    private var currentPairingSession: ActivePairingSession?
    private var activeConnections: [UUID: ActiveConnectionEntry] = [:]

    public var onPeerPaired: (@Sendable (PairedPeerRecord) -> Void)?
    public var onSyncCompleted: (@Sendable (SyncSessionSummary) -> Void)?
    public var onStateChanged: (@Sendable (LocalSyncServerState) -> Void)?

    public init(
        identityStore: SyncIdentityStore,
        storage: any LocalSyncStorageAdapter,
        defaultDeviceName: String,
        port: UInt16 = 0,
        advertiseBonjour: Bool = true,
        maxResponseBatchBytes: Int = SyncWireBatching.defaultTargetBatchBytes
    ) {
        self.identityStore = identityStore
        self.storage = storage
        self.defaultDeviceName = defaultDeviceName
        self.requestedPort = port
        self.advertiseBonjour = advertiseBonjour
        self.maxResponseBatchBytes = maxResponseBatchBytes
    }

    deinit {
        stop()
    }

    public var state: LocalSyncServerState {
        lock.withLock { currentState }
    }

    public var isRunning: Bool {
        if case .listening = state { return true }
        return false
    }

    public var actualPort: UInt16? {
        if case .listening(let port, _) = state { return port }
        return nil
    }

    public var activePairingSession: ActivePairingSession? {
        lock.withLock {
            guard let session = currentPairingSession else { return nil }
            if Date() >= session.expiresAt {
                currentPairingSession = nil
                return nil
            }
            return session
        }
    }

    public func localIdentity() throws -> LocalDeviceIdentity {
        if let existing = lock.withLock({ cachedIdentity }) {
            return existing
        }
        let loaded = try identityStore.loadOrCreateIdentity(defaultDeviceName: defaultDeviceName)
        lock.withLock { cachedIdentity = loaded }
        return loaded
    }

    /// Starts the `NWListener` and waits until it is bound and ready (or fails).
    @discardableResult
    public func start() async throws -> UInt16 {
        try Task.checkCancellation()
        let identity = try localIdentity()
        let serviceName = Self.bonjourServiceName(for: identity)

        if let existingPort = beginStartingIfNeeded() {
            return existingPort
        }
        onStateChanged?(.starting)

        let parameters = NWParameters.makeResonantSyncParameters()
        let nwListener: NWListener
        if requestedPort > 0, let nwPort = NWEndpoint.Port(rawValue: requestedPort) {
            nwListener = try NWListener(using: parameters, on: nwPort)
        } else {
            nwListener = try NWListener(using: parameters)
        }

        if advertiseBonjour {
            nwListener.service = NWListener.Service(
                name: serviceName,
                type: SyncPairingPayload.bonjourServiceType
            )
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.acceptConnection(connection)
        }

        let boundPort: UInt16 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let stateBox = ContinuationStateBox<UInt16>(continuation: continuation)
                self.lock.withLock {
                    self.startStateBox = stateBox
                    self.listener = nwListener
                }

                nwListener.stateUpdateHandler = { [weak self] newState in
                    guard let self else { return }
                    switch newState {
                    case .ready:
                        let port = nwListener.port?.rawValue ?? 0
                        let listeningState = LocalSyncServerState.listening(port: port, serviceName: serviceName)
                        let box: ContinuationStateBox<UInt16>? = self.lock.withLock {
                            self.currentState = listeningState
                            let taken = self.startStateBox
                            self.startStateBox = nil
                            return taken
                        }
                        self.onStateChanged?(listeningState)
                        box?.resume(with: .success(port))

                    case .failed(let error):
                        let failedState = LocalSyncServerState.failed(error.localizedDescription)
                        let box: ContinuationStateBox<UInt16>? = self.lock.withLock {
                            self.currentState = failedState
                            self.listener = nil
                            let taken = self.startStateBox
                            self.startStateBox = nil
                            return taken
                        }
                        self.onStateChanged?(failedState)
                        box?.resume(with: .failure(error))

                    case .cancelled:
                        let box: ContinuationStateBox<UInt16>? = self.lock.withLock {
                            self.currentState = .stopped
                            self.listener = nil
                            let taken = self.startStateBox
                            self.startStateBox = nil
                            return taken
                        }
                        self.onStateChanged?(.stopped)
                        box?.resume(with: .failure(SyncTransferError.connectionFailed("Listener cancelled before becoming ready.")))

                    default:
                        break
                    }
                }

                if Task.isCancelled {
                    self.stop()
                } else {
                    nwListener.start(queue: self.listenerQueue)
                }
            }
        } onCancel: { [weak self] in
            self?.stop()
        }

        if Task.isCancelled {
            stop()
            throw CancellationError()
        }
        return boundPort
    }

    /// Stops the listener, cancels any in-flight start continuation, and immediately closes all active connections.
    public func stop() {
        _ = stopAndTakeActiveEntries()
    }

    /// Stops the listener, closes all active connections, and awaits completion of every in-flight
    /// connection task so all storage adapter writes are fully drained before destructive operations
    /// (such as Clear Workspace) snapshot or wipe data.
    public func stopAndDrain() async {
        let entries = stopAndTakeActiveEntries()
        for entry in entries {
            await entry.task.value
        }
    }

    private func stopAndTakeActiveEntries() -> [ActiveConnectionEntry] {
        let snapshot: (NWListener?, ContinuationStateBox<UInt16>?, [ActiveConnectionEntry]) = lock.withLock {
            let activeListener = listener
            listener = nil
            let pendingStart = startStateBox
            startStateBox = nil
            let entries = Array(activeConnections.values)
            currentPairingSession = nil
            currentState = .stopped
            return (activeListener, pendingStart, entries)
        }

        snapshot.1?.resume(with: .failure(SyncTransferError.connectionFailed("Sync server stopped.")))
        snapshot.0?.stateUpdateHandler = nil
        snapshot.0?.newConnectionHandler = nil
        snapshot.0?.cancel()

        for entry in snapshot.2 {
            entry.channel.close()
            entry.task.cancel()
        }
        onStateChanged?(.stopped)
        return snapshot.2
    }

    /// Immediately terminates any active connection belonging to a revoked/unpaired peer.
    public func disconnectPeer(deviceID: String) {
        let matching: [ActiveConnectionEntry] = lock.withLock {
            activeConnections.values.filter { $0.peerDeviceID == deviceID }
        }
        for entry in matching {
            entry.channel.close()
            entry.task.cancel()
        }
    }

    /// Creates a timed one-time pairing session (default 5 minutes) and returns its QR/URI payload.
    public func startPairingSession(
        ttl: TimeInterval = 300,
        directHost: String? = nil
    ) throws -> SyncPairingPayload {
        let identity = try localIdentity()
        let token = SyncWireFraming.randomBytes(count: 24)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let expiresAt = Date().addingTimeInterval(max(10, ttl))
        let serviceName = Self.bonjourServiceName(for: identity)
        let payload = SyncPairingPayload(
            deviceID: identity.deviceID,
            deviceName: identity.deviceName,
            signingPublicKeyBase64: identity.signingPublicKeyBase64,
            pairingToken: token,
            expiresAt: expiresAt,
            serviceName: serviceName,
            directHost: directHost,
            directPort: actualPort
        )
        let session = ActivePairingSession(token: token, expiresAt: expiresAt, payload: payload)
        lock.withLock {
            currentPairingSession = session
        }
        return payload
    }

    public func cancelPairingSession() {
        lock.withLock {
            currentPairingSession = nil
        }
    }

    public static func bonjourServiceName(for identity: LocalDeviceIdentity) -> String {
        let suffix = String(identity.deviceID.prefix(8))
        let cleaned = identity.deviceName
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "Resonant Mac" : String(cleaned.prefix(40))
        return "\(base) (\(suffix))"
    }

    // MARK: - Connection Handling

    private func beginStartingIfNeeded() -> UInt16? {
        lock.withLock {
            if case .listening(let port, _) = currentState {
                return port
            }
            currentState = .starting
            return nil
        }
    }

    /// Atomically verifies the encrypted transcript-bound pairing proof against the live session
    /// using the current wall-clock time and consumes that exact session so at most ONE device can pair.
    private func consumePairingSession(
        proof: Data,
        transcriptHash: Data,
        clientDeviceID: String,
        now: Date = Date()
    ) -> Bool {
        lock.withLock {
            guard let session = currentPairingSession else { return false }
            guard session.isActive(at: now) else {
                currentPairingSession = nil
                return false
            }
            guard SyncWireCrypto.verifyPairingProof(
                proof,
                token: session.token,
                transcriptHash: transcriptHash,
                clientDeviceID: clientDeviceID
            ) else {
                return false
            }
            // Consume this exact session atomically before persisting the peer.
            currentPairingSession = nil
            return true
        }
    }

    private func registerPeerDeviceID(_ deviceID: String, forConnectionID connectionID: UUID) {
        lock.withLock {
            activeConnections[connectionID]?.peerDeviceID = deviceID
        }
    }

    private func removeConnection(id: UUID) {
        lock.withLock {
            _ = activeConnections.removeValue(forKey: id)
        }
    }

    private func acceptConnection(_ connection: NWConnection) {
        let connectionID = UUID()
        let rawChannel = NWConnectionChannel(connection: connection)

        let accepted = lock.withLock {
            guard case .listening = currentState else { return false }
            let task = Task { [weak self] in
                defer { rawChannel.close() }
                guard let self else { return }
                defer { self.removeConnection(id: connectionID) }
                await self.handleConnection(connectionID: connectionID, rawChannel: rawChannel)
            }
            activeConnections[connectionID] = ActiveConnectionEntry(channel: rawChannel, task: task, peerDeviceID: nil)
            return true
        }
        if !accepted { rawChannel.close() }
    }

    private func handleConnection(connectionID: UUID, rawChannel: NWConnectionChannel) async {
        do {
            try await rawChannel.startAndWaitUntilReady(timeoutSeconds: 15)
            let identity = try localIdentity()

            let handshake = try await SyncWireCrypto.performServerHandshake(
                transport: rawChannel,
                localIdentity: identity,
                identityStore: identityStore,
                hasActivePairingSession: { [weak self] in
                    self?.activePairingSession != nil
                }
            )

            registerPeerDeviceID(handshake.remoteDeviceID, forConnectionID: connectionID)

            switch handshake.mode {
            case .pair:
                try await handlePairSession(handshake: handshake, localIdentity: identity)
            case .sync:
                try await handleSyncSession(handshake: handshake, localIdentity: identity)
            }
        } catch {
            // Connection rejected, tampered, timed out, or closed.
        }
    }

    private func handlePairSession(
        handshake: AuthenticatedHandshakeResult,
        localIdentity: LocalDeviceIdentity
    ) async throws {
        let channel = handshake.channel
        let confirmMsg = try await channel.receiveJSON(SyncWireMessage.self)
        guard case let .pairConfirm(clientDeviceID, clientDeviceName, proofBase64) = confirmMsg,
              clientDeviceID == handshake.remoteDeviceID,
              let proofData = Data(base64Encoded: proofBase64) else {
            try? await channel.sendJSON(SyncWireMessage.error(message: "Malformed pairing confirmation."))
            throw SyncTransferError.protocolViolation("Expected pairConfirm message.")
        }

        guard consumePairingSession(
            proof: proofData,
            transcriptHash: handshake.transcriptHash,
            clientDeviceID: clientDeviceID
        ) else {
            try? await channel.sendJSON(SyncWireMessage.error(message: SyncCryptoError.pairingTokenInvalid.localizedDescription))
            throw SyncCryptoError.pairingTokenInvalid
        }

        let peer = PairedPeerRecord(
            deviceID: handshake.remoteDeviceID,
            deviceName: clientDeviceName.isEmpty ? handshake.remoteDeviceName : clientDeviceName,
            signingPublicKeyBase64: handshake.remoteSigningPublicKeyBase64,
            pairedAt: Date(),
            lastSyncedAt: nil,
            serviceName: nil
        )
        try identityStore.savePairedPeer(peer)

        let serviceName = Self.bonjourServiceName(for: localIdentity)
        try await channel.sendJSON(SyncWireMessage.pairConfirmed(
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName,
            serviceName: serviceName
        ))

        onPeerPaired?(peer)
    }

    private func handleSyncSession(
        handshake: AuthenticatedHandshakeResult,
        localIdentity: LocalDeviceIdentity
    ) async throws {
        let channel = handshake.channel

        // Step 1: Receive client manifest, send server manifest (including dictionary entries)
        let firstMsg = try await channel.receiveJSON(SyncWireMessage.self)
        guard case let .manifest(clientManifest) = firstMsg else {
            throw SyncTransferError.protocolViolation("Expected client manifest.")
        }
        let rawServerManifest = try await storage.fetchSyncManifest(
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName
        )
        let serverDictionaryManifest: [SyncDictionaryManifestEntry]
        if let existing = rawServerManifest.dictionaryEntries {
            serverDictionaryManifest = existing
        } else {
            serverDictionaryManifest = try await storage.fetchSyncDictionaryManifestEntries(
                deviceID: localIdentity.deviceID
            )
        }
        let serverManifest = SyncManifest(
            protocolVersion: rawServerManifest.protocolVersion,
            deviceID: rawServerManifest.deviceID,
            deviceName: rawServerManifest.deviceName,
            generatedAt: rawServerManifest.generatedAt,
            entries: rawServerManifest.entries,
            dictionaryEntries: serverDictionaryManifest
        )
        try await channel.sendJSON(SyncWireMessage.manifest(serverManifest))

        let audioUploads = Set(SyncDiffEngine.computePlan(local: clientManifest, remote: serverManifest).audioIDsToPush)
        // Step 2: Client-driven transfer loop
        var recordsSent = 0
        var recordsReceived = 0
        var audioSent = 0
        var audioReceived = 0
        var dictionarySent = 0
        var dictionaryReceived = 0
        var bytesTransferred: Int64 = 0

        loop: while true {
            try Task.checkCancellation()
            // Re-verify peer is still paired before processing each transfer message.
            guard identityStore.pairedPeer(deviceID: handshake.remoteDeviceID) != nil else {
                try? await channel.sendJSON(SyncWireMessage.error(message: "Device was unpaired."))
                throw SyncCryptoError.peerNotPaired
            }

            let msg = try await channel.receiveJSON(SyncWireMessage.self)
            switch msg {
            case let .requestRecords(ids):
                let allRecords = try await storage.fetchSyncRecords(ids: ids)
                let packed = SyncWireBatching.packRecordsPrefix(
                    allRecords,
                    maxBatchBytes: maxResponseBatchBytes
                )
                recordsSent += packed.count
                try await SyncRecordStream.send(packed, pushing: false, over: channel)

            case let .streamedRecord(id, byteCount):
                let record: SyncMeetingRecord = try await SyncRecordStream.receive(id: id, byteCount: byteCount, over: channel)
                try await storage.upsertSyncRecords([record])
                recordsReceived += 1
                try await channel.sendJSON(SyncWireMessage.ack)

            case let .pushRecords(incomingRecords):
                if !incomingRecords.isEmpty {
                    try await storage.upsertSyncRecords(incomingRecords)
                    recordsReceived += incomingRecords.count
                }
                try await channel.sendJSON(SyncWireMessage.ack)

            case let .requestDictionaryEntries(ids):
                let allEntries = try await storage.fetchSyncDictionaryEntries(ids: ids)
                let packed = SyncWireBatching.packDictionaryPrefix(
                    allEntries,
                    maxBatchBytes: maxResponseBatchBytes
                )
                dictionarySent += packed.count
                try await SyncRecordStream.send(packed, pushing: false, over: channel)

            case let .streamedDictionaryEntry(id, byteCount):
                let entry = try await SyncRecordStream.receive(SyncDictionaryEntry.self, id: id, byteCount: byteCount, over: channel)
                try await storage.upsertSyncDictionaryEntries([entry])
                dictionaryReceived += 1
                try await channel.sendJSON(SyncWireMessage.ack)

            case let .pushDictionaryEntries(incomingEntries):
                if !incomingEntries.isEmpty {
                    try await storage.upsertSyncDictionaryEntries(incomingEntries)
                    dictionaryReceived += incomingEntries.count
                }
                try await channel.sendJSON(SyncWireMessage.ack)

            case let .requestAudio(meetingID):
                if let audioURL = try await storage.audioFileURL(forMeetingID: meetingID),
                   FileManager.default.fileExists(atPath: audioURL.path) {
                    let sent = try await SyncAudioStreamIO.sendAudioFile(
                        meetingID: meetingID,
                        fileURL: audioURL,
                        over: channel
                    )
                    audioSent += 1
                    bytesTransferred += sent
                } else {
                    try await channel.sendJSON(SyncWireMessage.audioUnavailable(meetingID: meetingID))
                }

            case let .audioStart(meetingID, fileName, byteCount, sha256):
                guard audioUploads.contains(meetingID),
                      let sender = clientManifest.entries.first(where: { $0.id == meetingID }) else {
                    throw SyncTransferError.protocolViolation("Unexpected audio upload.")
                }
                let revision = SyncAudioTransferRevision(sender: sender, receiver: serverManifest.entries.first { $0.id == meetingID })
                let received = try await SyncAudioStreamIO.receiveAudioStream(
                    meetingID: meetingID,
                    fileName: fileName,
                    expectedByteCount: byteCount,
                    expectedSHA256: sha256,
                    revision: revision,
                    over: channel,
                    storage: storage
                )
                audioReceived += 1
                bytesTransferred += received
                try await channel.sendJSON(SyncWireMessage.ack)

            case .syncDone:
                let now = Date()
                try? identityStore.markSynced(
                    deviceID: handshake.remoteDeviceID,
                    at: now,
                    deviceName: handshake.remoteDeviceName
                )
                try await channel.sendJSON(SyncWireMessage.syncDone(
                    recordsSent: recordsSent,
                    recordsReceived: recordsReceived,
                    audioSent: audioSent,
                    audioReceived: audioReceived,
                    bytesTransferred: bytesTransferred
                ))
                let summary = SyncSessionSummary(
                    peerDeviceID: handshake.remoteDeviceID,
                    peerDeviceName: handshake.remoteDeviceName,
                    recordsPushed: recordsSent,
                    recordsPulled: recordsReceived,
                    audioFilesPushed: audioSent,
                    audioFilesPulled: audioReceived,
                    dictionaryPushed: dictionarySent,
                    dictionaryPulled: dictionaryReceived,
                    bytesTransferred: bytesTransferred,
                    completedAt: now
                )
                onSyncCompleted?(summary)
                break loop

            case let .error(message):
                throw SyncTransferError.remoteError(message)

            default:
                throw SyncTransferError.protocolViolation("Unexpected message during server sync loop.")
            }
        }
    }
}
