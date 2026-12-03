import Foundation
import Network

/// Client used by iPhone (`ResonantMobile`) and tests to pair with a Mac and run
/// authenticated two-way meeting & audio sync over Wi-Fi / AWDL / loopback TCP.
public final class LocalSyncClient: @unchecked Sendable {
    public let identityStore: SyncIdentityStore
    private let defaultDeviceName: String

    public init(
        identityStore: SyncIdentityStore,
        defaultDeviceName: String
    ) {
        self.identityStore = identityStore
        self.defaultDeviceName = defaultDeviceName
    }

    /// Builds a direct `host:port` `NWEndpoint` (useful for iOS Simulator and manual fallback).
    public static func directEndpoint(host: String, port: UInt16) throws -> NWEndpoint {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransferError.connectionFailed("Invalid port \(port).")
        }
        return NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }

    /// Resolves the ordered candidate endpoints for a pairing payload.
    /// - Explicit direct `host:port` override: uses only that endpoint (deterministic for manual/loopback).
    /// - Otherwise: races direct LAN `host:port` (from QR) alongside Bonjour `_resonant-sync._tcp`
    ///   so pairing connects immediately over LAN without waiting on mDNS/AWDL, and falls back seamlessly.
    public static func candidateEndpoints(for payload: SyncPairingPayload, override: NWEndpoint? = nil) throws -> [NWEndpoint] {
        if let override, case .hostPort = override {
            return [override]
        }
        var endpoints: [NWEndpoint] = []
        if let host = payload.directHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty,
           let port = payload.directPort, port > 0,
           let direct = try? directEndpoint(host: host, port: port) {
            endpoints.append(direct)
        }
        if let override {
            if !endpoints.contains(override) {
                endpoints.append(override)
            }
        } else if !payload.serviceName.isEmpty {
            let bonjour = NWEndpoint.service(
                name: payload.serviceName,
                type: SyncPairingPayload.bonjourServiceType,
                domain: "local.",
                interface: nil
            )
            if !endpoints.contains(bonjour) {
                endpoints.append(bonjour)
            }
        }
        if endpoints.isEmpty {
            throw SyncTransferError.connectionFailed("Pairing code has no reachable host or Bonjour service.")
        }
        return endpoints
    }

    /// Resolves the ordered candidate endpoints for syncing with a paired Mac.
    /// - Explicit direct `host:port` override: uses only that endpoint.
    /// - Otherwise: optionally races saved `lastKnownHost:lastKnownPort` alongside discovered/remembered
    ///   Bonjour. Pass `includeSavedDirectHint: false` for passive background auto-sync when Bonjour
    ///   already confirmed the Mac is nearby so stale IPs on other Wi-Fi networks are never probed.
    public static func candidateEndpoints(
        for peer: PairedPeerRecord,
        override: NWEndpoint? = nil,
        includeSavedDirectHint: Bool = true
    ) throws -> [NWEndpoint] {
        if let override, case .hostPort = override {
            return [override]
        }
        var endpoints: [NWEndpoint] = []
        if includeSavedDirectHint,
           let host = peer.lastKnownHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty,
           let port = peer.lastKnownPort, port > 0,
           let direct = try? directEndpoint(host: host, port: port) {
            endpoints.append(direct)
        }
        if let override {
            if !endpoints.contains(override) {
                endpoints.append(override)
            }
        } else if let serviceName = peer.serviceName, !serviceName.isEmpty {
            let bonjour = NWEndpoint.service(
                name: serviceName,
                type: SyncPairingPayload.bonjourServiceType,
                domain: "local.",
                interface: nil
            )
            if !endpoints.contains(bonjour) {
                endpoints.append(bonjour)
            }
        }
        if endpoints.isEmpty {
            throw SyncTransferError.connectionFailed("No Bonjour service or host address known for \(peer.deviceName).")
        }
        return endpoints
    }

    /// Resolves the primary endpoint for a pairing payload (explicit override -> direct host:port -> Bonjour service).
    public static func endpoint(for payload: SyncPairingPayload, override: NWEndpoint? = nil) throws -> NWEndpoint {
        if let override { return override }
        if let host = payload.directHost, let port = payload.directPort, port > 0 {
            return try directEndpoint(host: host, port: port)
        }
        return NWEndpoint.service(
            name: payload.serviceName,
            type: SyncPairingPayload.bonjourServiceType,
            domain: "local.",
            interface: nil
        )
    }

    private enum CandidateAttemptOutcome {
        case authenticated(NWConnectionChannel, AuthenticatedHandshakeResult, NWEndpoint)
        case localPairingRevoked(Error)
        case failed(NWEndpoint, Error)
    }

    /// Races TCP connect + full Ed25519 authentication across all candidate endpoints in parallel.
    /// A silent or unrelated TCP listener at a stale `host:port` can never starve Bonjour fallback:
    /// whichever candidate completes cryptographic authentication first wins and immediately cancels
    /// every other attempt.
    private func connectAndAuthenticate(
        candidates: [NWEndpoint],
        localIdentity: LocalDeviceIdentity,
        mode: SyncHandshakeMode,
        expectedServerDeviceID: String,
        expectedServerSigningPublicKeyBase64: String,
        timeoutSeconds: TimeInterval,
        beforeHandshake: (@Sendable () throws -> Void)? = nil,
        onProgress: (@Sendable (SyncProgressState) -> Void)?
    ) async throws -> (channel: NWConnectionChannel, handshake: AuthenticatedHandshakeResult, invalidatedDirectHint: Bool) {
        guard !candidates.isEmpty else {
            throw SyncTransferError.connectionFailed("No sync endpoints available.")
        }
        try Task.checkCancellation()
        try beforeHandshake?()
        onProgress?(.connecting)

        let ioTimeout = max(1, timeoutSeconds)
        if candidates.count == 1, let only = candidates.first {
            let connection = NWConnection(to: only, using: .makeResonantSyncParameters())
            let channel = NWConnectionChannel(connection: connection, ioTimeoutSeconds: ioTimeout)
            do {
                try await channel.startAndWaitUntilReady(timeoutSeconds: ioTimeout)
                try beforeHandshake?()
                onProgress?(.authenticating)
                let handshake = try await SyncWireCrypto.performClientHandshake(
                    transport: channel,
                    localIdentity: localIdentity,
                    mode: mode,
                    expectedServerDeviceID: expectedServerDeviceID,
                    expectedServerSigningPublicKeyBase64: expectedServerSigningPublicKeyBase64
                )
                return (channel, handshake, false)
            } catch {
                channel.close()
                throw error
            }
        }

        return try await withThrowingTaskGroup(of: CandidateAttemptOutcome.self) { group in
            for endpoint in candidates {
                group.addTask {
                    let connection = NWConnection(to: endpoint, using: .makeResonantSyncParameters())
                    let channel = NWConnectionChannel(connection: connection, ioTimeoutSeconds: ioTimeout)
                    do {
                        try await channel.startAndWaitUntilReady(timeoutSeconds: ioTimeout)
                    } catch {
                        channel.close()
                        return .failed(endpoint, error)
                    }

                    do {
                        try beforeHandshake?()
                    } catch is CancellationError {
                        channel.close()
                        return .failed(endpoint, CancellationError())
                    } catch {
                        channel.close()
                        return .localPairingRevoked(error)
                    }

                    do {
                        onProgress?(.authenticating)
                        let handshake = try await SyncWireCrypto.performClientHandshake(
                            transport: channel,
                            localIdentity: localIdentity,
                            mode: mode,
                            expectedServerDeviceID: expectedServerDeviceID,
                            expectedServerSigningPublicKeyBase64: expectedServerSigningPublicKeyBase64
                        )
                        return .authenticated(channel, handshake, endpoint)
                    } catch {
                        channel.close()
                        return .failed(endpoint, error)
                    }
                }
            }

            var winner: (NWConnectionChannel, AuthenticatedHandshakeResult, NWEndpoint)?
            var firstError: Error?
            var localRevocationError: Error?
            var failedDirectHint = false

            while let outcome = try await group.next() {
                switch outcome {
                case let .authenticated(channel, handshake, endpoint):
                    if winner == nil {
                        winner = (channel, handshake, endpoint)
                        group.cancelAll()
                    } else {
                        channel.close()
                    }
                case let .localPairingRevoked(error):
                    if localRevocationError == nil {
                        localRevocationError = error
                    }
                    group.cancelAll()
                case let .failed(endpoint, error):
                    if case .hostPort = endpoint {
                        failedDirectHint = true
                    }
                    if firstError == nil {
                        firstError = error
                    }
                }
            }

            if let localRevocationError {
                winner?.0.close()
                throw localRevocationError
            }
            if let winner {
                // If a direct `.hostPort` candidate was present in the race and a non-hostPort
                // candidate (Bonjour) won instead, treat the direct hint as invalidated so a
                // silent/stale direct listener gets replaced or cleared on markSynced.
                let wonViaNonDirect: Bool
                if case .hostPort = winner.2 {
                    wonViaNonDirect = false
                } else {
                    wonViaNonDirect = candidates.contains {
                        if case .hostPort = $0 { return true }
                        return false
                    }
                }
                return (winner.0, winner.1, failedDirectHint || wonViaNonDirect)
            }
            throw firstError ?? SyncTransferError.connectionTimeout
        }
    }

    /// Pairs this device with a Mac using a scanned or pasted `SyncPairingPayload`.
    /// Verifies the server's Curve25519 identity key against the QR code and pins it in `identityStore`.
    public func pair(
        payload: SyncPairingPayload,
        endpoint explicitEndpoint: NWEndpoint? = nil,
        timeoutSeconds: TimeInterval = 15,
        onProgress: (@Sendable (SyncProgressState) -> Void)? = nil
    ) async throws -> PairedPeerRecord {
        guard !payload.isExpired() else {
            throw SyncPairingError.expired
        }

        let candidates = try Self.candidateEndpoints(for: payload, override: explicitEndpoint)
        let localIdentity = try identityStore.loadOrCreateIdentity(defaultDeviceName: defaultDeviceName)

        let rawChannel: NWConnectionChannel
        let handshake: AuthenticatedHandshakeResult
        let invalidatedDirectHint: Bool
        do {
            (rawChannel, handshake, invalidatedDirectHint) = try await connectAndAuthenticate(
                candidates: candidates,
                localIdentity: localIdentity,
                mode: .pair,
                expectedServerDeviceID: payload.deviceID,
                expectedServerSigningPublicKeyBase64: payload.signingPublicKeyBase64,
                timeoutSeconds: timeoutSeconds,
                onProgress: onProgress
            )
        } catch {
            onProgress?(.failed(error.localizedDescription))
            throw error
        }
        defer { rawChannel.close() }

        do {
            // Server's QR-pinned Ed25519 key is now authenticated and channel is ChaChaPoly-encrypted.
            // Send transcript-bound HMAC proof of the QR pairing token inside the encrypted channel.
            let proof = SyncWireCrypto.computePairingProof(
                token: payload.pairingToken,
                transcriptHash: handshake.transcriptHash,
                clientDeviceID: localIdentity.deviceID
            )
            try await handshake.channel.sendJSON(SyncWireMessage.pairConfirm(
                deviceID: localIdentity.deviceID,
                deviceName: localIdentity.deviceName,
                pairingProofBase64: proof.base64EncodedString()
            ))

            let reply = try await handshake.channel.receiveJSON(SyncWireMessage.self)
            switch reply {
            case let .pairConfirmed(serverID, serverName, serviceName):
                guard serverID == payload.deviceID else {
                    throw SyncTransferError.protocolViolation("Unexpected pairing confirmation from Mac.")
                }
                let resolved = rawChannel.resolvedRemoteHostPort()
                let peer = PairedPeerRecord(
                    deviceID: serverID,
                    deviceName: serverName.isEmpty ? payload.deviceName : serverName,
                    signingPublicKeyBase64: payload.signingPublicKeyBase64,
                    pairedAt: Date(),
                    lastSyncedAt: nil,
                    serviceName: serviceName.isEmpty ? payload.serviceName : serviceName,
                    lastKnownHost: resolved?.host ?? (invalidatedDirectHint ? nil : payload.directHost),
                    lastKnownPort: resolved?.port ?? (invalidatedDirectHint ? nil : payload.directPort)
                )
                try identityStore.savePairedPeer(peer)
                return peer
            case let .error(message):
                throw SyncCryptoError.handshakeRejected(message)
            default:
                throw SyncTransferError.protocolViolation("Unexpected pairing confirmation from Mac.")
            }
        } catch {
            onProgress?(.failed(error.localizedDescription))
            throw error
        }
    }

    /// Runs a full authenticated two-way sync session with a previously paired Mac.
    public func sync(
        with peer: PairedPeerRecord,
        endpoint explicitEndpoint: NWEndpoint? = nil,
        includeSavedDirectHint: Bool = true,
        storage: any LocalSyncStorageAdapter,
        timeoutSeconds: TimeInterval = 20,
        maxBatchBytes: Int = SyncWireBatching.defaultTargetBatchBytes,
        onProgress: (@Sendable (SyncProgressState) -> Void)? = nil
    ) async throws -> SyncSessionSummary {
        let candidates = try Self.candidateEndpoints(
            for: peer,
            override: explicitEndpoint,
            includeSavedDirectHint: includeSavedDirectHint
        )
        let localIdentity = try identityStore.loadOrCreateIdentity(defaultDeviceName: defaultDeviceName)

        let verifyCurrentPairing: @Sendable () throws -> Void = { [identityStore, peer] in
            try Task.checkCancellation()
            guard let pinned = identityStore.pairedPeer(deviceID: peer.deviceID) else {
                throw SyncCryptoError.peerNotPaired
            }
            guard pinned.signingPublicKeyBase64 == peer.signingPublicKeyBase64 else {
                throw SyncCryptoError.peerKeyMismatch
            }
        }

        let rawChannel: NWConnectionChannel
        let handshake: AuthenticatedHandshakeResult
        let invalidatedDirectHint: Bool
        do {
            (rawChannel, handshake, invalidatedDirectHint) = try await connectAndAuthenticate(
                candidates: candidates,
                localIdentity: localIdentity,
                mode: .sync,
                expectedServerDeviceID: peer.deviceID,
                expectedServerSigningPublicKeyBase64: peer.signingPublicKeyBase64,
                timeoutSeconds: timeoutSeconds,
                beforeHandshake: verifyCurrentPairing,
                onProgress: onProgress
            )
        } catch {
            onProgress?(.failed(error.localizedDescription))
            throw error
        }
        defer { rawChannel.close() }

        do {
            try verifyCurrentPairing()
            let channel = handshake.channel
            onProgress?(.diffing)

            // Step 1: Exchange manifests (including custom dictionary entries)
            let rawLocalManifest = try await storage.fetchSyncManifest(
                deviceID: localIdentity.deviceID,
                deviceName: localIdentity.deviceName
            )
            let localDictionaryManifest: [SyncDictionaryManifestEntry]
            if let existing = rawLocalManifest.dictionaryEntries {
                localDictionaryManifest = existing
            } else {
                localDictionaryManifest = try await storage.fetchSyncDictionaryManifestEntries(
                    deviceID: localIdentity.deviceID
                )
            }
            let localManifest = SyncManifest(
                protocolVersion: rawLocalManifest.protocolVersion,
                deviceID: rawLocalManifest.deviceID,
                deviceName: rawLocalManifest.deviceName,
                generatedAt: rawLocalManifest.generatedAt,
                entries: rawLocalManifest.entries,
                dictionaryEntries: localDictionaryManifest
            )
            try verifyCurrentPairing()
            try await channel.sendJSON(SyncWireMessage.manifest(localManifest))

            let serverManifestMsg = try await channel.receiveJSON(SyncWireMessage.self)
            guard case let .manifest(remoteManifest) = serverManifestMsg else {
                throw SyncTransferError.protocolViolation("Expected server manifest.")
            }

            let plan = SyncDiffEngine.computePlan(local: localManifest, remote: remoteManifest)
            // Only sync dictionary entries if the remote server advertised dictionary capability (`dictionaryEntries != nil`).
            let remoteSupportsDictionary = remoteManifest.dictionaryEntries != nil
            let dictPlan = remoteSupportsDictionary
                ? SyncDictionaryDiffEngine.computePlan(
                    local: localDictionaryManifest,
                    remote: remoteManifest.dictionaryEntries ?? []
                )
                : SyncDictionaryDiffPlan(idsToPull: [], idsToPush: [])
            let totalItems = plan.totalTransferUnits + dictPlan.totalTransferUnits
            var completedItems = 0
            var recordsPulled = 0
            var recordsPushed = 0
            var audioPulled = 0
            var audioPushed = 0
            var dictionaryPulled = 0
            var dictionaryPushed = 0
            var bytesTransferred: Int64 = 0

            // Step 2: Pull missing / newer records from server using byte-budgeted paging.
            // Server packs responses within its byte budget and may return a prefix of requested IDs;
            // client advances past returned IDs (or skips missing IDs if server returns empty) without looping.
            let maxIDsPerRequest = 16
            if !plan.recordIDsToPull.isEmpty {
                var remainingPullIDs = plan.recordIDsToPull
                while !remainingPullIDs.isEmpty {
                    let batchIDs = Array(remainingPullIDs.prefix(maxIDsPerRequest))
                    onProgress?(.transferring(
                        completedItems: completedItems,
                        totalItems: totalItems,
                        detail: "Downloading \(recordsPulled)/\(plan.recordIDsToPull.count) meeting(s)…"
                    ))
                    try await channel.sendJSON(SyncWireMessage.requestRecords(ids: batchIDs))
                    let reply = try await channel.receiveJSON(SyncWireMessage.self)
                    let pulledRecords: [SyncMeetingRecord]
                    switch reply {
                    case let .records(records):
                        pulledRecords = records
                    case let .streamedRecord(id, byteCount) where batchIDs.contains(id):
                        pulledRecords = [try await SyncRecordStream.receive(id: id, byteCount: byteCount, over: channel)]
                    case let .error(message):
                        throw SyncTransferError.remoteError(message)
                    default:
                        throw SyncTransferError.protocolViolation("Expected records response.")
                    }
                    if pulledRecords.isEmpty {
                        // Server no longer holds any of these IDs; drop this request window to avoid infinite loops.
                        let dropSet = Set(batchIDs)
                        remainingPullIDs.removeAll { dropSet.contains($0) }
                        completedItems += batchIDs.count
                    } else {
                        try await storage.upsertSyncRecords(pulledRecords)
                        let returnedIDs = Set(pulledRecords.map(\.id))
                        let batchSet = Set(batchIDs)
                        let acceptedReturned = returnedIDs.intersection(batchSet)
                        if acceptedReturned.isEmpty {
                            // Defensive guard against misbehaving server returning unrelated IDs.
                            remainingPullIDs.removeAll { batchSet.contains($0) }
                            completedItems += batchIDs.count
                        } else if pulledRecords.count < batchIDs.count {
                            // Byte-budgeted partial response: keep unreturned IDs for next page.
                            remainingPullIDs.removeAll { acceptedReturned.contains($0) }
                            completedItems += acceptedReturned.count
                        } else {
                            remainingPullIDs.removeAll { batchSet.contains($0) }
                            completedItems += batchIDs.count
                        }
                        recordsPulled += pulledRecords.count
                    }
                }
            }

            // Step 3: Push missing / newer records to server in byte-budgeted frames (comfortably under 16 MiB cap).
            if !plan.recordIDsToPush.isEmpty {
                for batchStart in stride(from: 0, to: plan.recordIDsToPush.count, by: maxIDsPerRequest) {
                    let batchEnd = min(batchStart + maxIDsPerRequest, plan.recordIDsToPush.count)
                    let batchIDs = Array(plan.recordIDsToPush[batchStart..<batchEnd])
                    let localRecords = try await storage.fetchSyncRecords(ids: batchIDs)
                    let wireChunks = SyncWireBatching.chunkRecords(localRecords, maxBatchBytes: maxBatchBytes)
                    for chunk in wireChunks {
                        onProgress?(.transferring(
                            completedItems: completedItems,
                            totalItems: totalItems,
                            detail: "Sending \(recordsPushed + chunk.count)/\(plan.recordIDsToPush.count) meeting(s)…"
                        ))
                        try await SyncRecordStream.send(chunk, pushing: true, over: channel)
                        let ack = try await channel.receiveJSON(SyncWireMessage.self)
                        guard case .ack = ack else {
                            throw SyncTransferError.protocolViolation("Expected ack after pushing records.")
                        }
                        recordsPushed += chunk.count
                        completedItems += chunk.count
                    }
                }
            }

            // Step 4: Pull missing / changed audio files from server
            for meetingID in plan.audioIDsToPull {
                onProgress?(.transferring(
                    completedItems: completedItems,
                    totalItems: totalItems,
                    detail: "Downloading audio…"
                ))
                try await channel.sendJSON(SyncWireMessage.requestAudio(meetingID: meetingID))
                let header = try await channel.receiveJSON(SyncWireMessage.self)
                switch header {
                case let .audioStart(streamID, fileName, byteCount, sha256):
                    guard streamID == meetingID else {
                        throw SyncTransferError.protocolViolation("Mismatched audio stream ID.")
                    }
                    guard let sender = remoteManifest.entries.first(where: { $0.id == meetingID }) else {
                        throw SyncTransferError.protocolViolation("Missing audio manifest entry.")
                    }
                    let revision = SyncAudioTransferRevision(sender: sender, receiver: localManifest.entries.first { $0.id == meetingID })
                    let received = try await SyncAudioStreamIO.receiveAudioStream(
                        meetingID: meetingID,
                        fileName: fileName,
                        expectedByteCount: byteCount,
                        expectedSHA256: sha256,
                        revision: revision,
                        over: channel,
                        storage: storage
                    )
                    audioPulled += 1
                    bytesTransferred += received
                case .audioUnavailable:
                    break
                case let .error(msg):
                    throw SyncTransferError.remoteError(msg)
                default:
                    throw SyncTransferError.protocolViolation("Unexpected response to audio request.")
                }
                completedItems += 1
            }

            // Step 5: Push missing / changed audio files to server
            for meetingID in plan.audioIDsToPush {
                onProgress?(.transferring(
                    completedItems: completedItems,
                    totalItems: totalItems,
                    detail: "Uploading audio…"
                ))
                if let fileURL = try await storage.audioFileURL(forMeetingID: meetingID),
                   FileManager.default.fileExists(atPath: fileURL.path) {
                    let sent = try await SyncAudioStreamIO.sendAudioFile(
                        meetingID: meetingID,
                        fileURL: fileURL,
                        over: channel
                    )
                    let ack = try await channel.receiveJSON(SyncWireMessage.self)
                    guard case .ack = ack else {
                        throw SyncTransferError.protocolViolation("Expected ack after uploading audio.")
                    }
                    audioPushed += 1
                    bytesTransferred += sent
                }
                completedItems += 1
            }

            // Step 5b: Pull missing / newer custom dictionary entries from server in byte-budgeted pages
            let maxDictIDsPerRequest = 200
            if !dictPlan.idsToPull.isEmpty {
                var remainingDictPullIDs = dictPlan.idsToPull
                while !remainingDictPullIDs.isEmpty {
                    let batchIDs = Array(remainingDictPullIDs.prefix(maxDictIDsPerRequest))
                    onProgress?(.transferring(
                        completedItems: completedItems,
                        totalItems: totalItems,
                        detail: "Syncing \(dictionaryPulled)/\(dictPlan.idsToPull.count) dictionary word(s)…"
                    ))
                    try await channel.sendJSON(SyncWireMessage.requestDictionaryEntries(ids: batchIDs))
                    let reply = try await channel.receiveJSON(SyncWireMessage.self)
                    let pulledEntries: [SyncDictionaryEntry]
                    switch reply {
                    case let .dictionaryEntries(entries): pulledEntries = entries
                    case let .streamedDictionaryEntry(id, byteCount) where batchIDs.contains(id):
                        pulledEntries = [try await SyncRecordStream.receive(SyncDictionaryEntry.self, id: id, byteCount: byteCount, over: channel)]
                    case let .error(message): throw SyncTransferError.remoteError(message)
                    default:
                        throw SyncTransferError.protocolViolation("Expected dictionaryEntries response.")
                    }
                    if pulledEntries.isEmpty {
                        let dropSet = Set(batchIDs)
                        remainingDictPullIDs.removeAll { dropSet.contains($0) }
                        completedItems += batchIDs.count
                    } else {
                        try await storage.upsertSyncDictionaryEntries(pulledEntries)
                        let returnedIDs = Set(pulledEntries.map(\.id))
                        let batchSet = Set(batchIDs)
                        let acceptedReturned = returnedIDs.intersection(batchSet)
                        if acceptedReturned.isEmpty {
                            remainingDictPullIDs.removeAll { batchSet.contains($0) }
                            completedItems += batchIDs.count
                        } else if pulledEntries.count < batchIDs.count {
                            remainingDictPullIDs.removeAll { acceptedReturned.contains($0) }
                            completedItems += acceptedReturned.count
                        } else {
                            remainingDictPullIDs.removeAll { batchSet.contains($0) }
                            completedItems += batchIDs.count
                        }
                        dictionaryPulled += pulledEntries.count
                    }
                }
            }

            // Step 5c: Push missing / newer custom dictionary entries to server in byte-budgeted frames
            if !dictPlan.idsToPush.isEmpty {
                for batchStart in stride(from: 0, to: dictPlan.idsToPush.count, by: maxDictIDsPerRequest) {
                    let batchEnd = min(batchStart + maxDictIDsPerRequest, dictPlan.idsToPush.count)
                    let batchIDs = Array(dictPlan.idsToPush[batchStart..<batchEnd])
                    let localEntries = try await storage.fetchSyncDictionaryEntries(ids: batchIDs)
                    let wireChunks = SyncWireBatching.chunkDictionaryEntries(localEntries, maxBatchBytes: maxBatchBytes)
                    for chunk in wireChunks {
                        onProgress?(.transferring(
                            completedItems: completedItems,
                            totalItems: totalItems,
                            detail: "Sending \(dictionaryPushed + chunk.count)/\(dictPlan.idsToPush.count) dictionary word(s)…"
                        ))
                        try await SyncRecordStream.send(chunk, pushing: true, over: channel)
                        let ack = try await channel.receiveJSON(SyncWireMessage.self)
                        guard case .ack = ack else {
                            throw SyncTransferError.protocolViolation("Expected ack after pushing dictionary entries.")
                        }
                        dictionaryPushed += chunk.count
                        completedItems += chunk.count
                    }
                }
            }

            // Step 6: Finish session
            try await channel.sendJSON(SyncWireMessage.syncDone(
                recordsSent: recordsPushed,
                recordsReceived: recordsPulled,
                audioSent: audioPushed,
                audioReceived: audioPulled,
                bytesTransferred: bytesTransferred
            ))
            let serverDone = try await channel.receiveJSON(SyncWireMessage.self)
            guard case .syncDone = serverDone else {
                throw SyncTransferError.protocolViolation("Expected syncDone confirmation from server.")
            }

            let now = Date()
            let resolved = rawChannel.resolvedRemoteHostPort()
            try? identityStore.markSynced(
                deviceID: peer.deviceID,
                at: now,
                deviceName: handshake.remoteDeviceName,
                host: resolved?.host,
                port: resolved?.port,
                clearDirectHint: invalidatedDirectHint && resolved == nil
            )

            let summary = SyncSessionSummary(
                peerDeviceID: peer.deviceID,
                peerDeviceName: handshake.remoteDeviceName,
                recordsPushed: recordsPushed,
                recordsPulled: recordsPulled,
                audioFilesPushed: audioPushed,
                audioFilesPulled: audioPulled,
                dictionaryPushed: dictionaryPushed,
                dictionaryPulled: dictionaryPulled,
                bytesTransferred: bytesTransferred,
                completedAt: now
            )
            onProgress?(.completed(summary))
            return summary
        } catch {
            onProgress?(.failed(error.localizedDescription))
            throw error
        }
    }
}
