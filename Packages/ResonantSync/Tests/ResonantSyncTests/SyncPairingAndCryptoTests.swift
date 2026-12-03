import CryptoKit
import Foundation
import Testing
@testable import ResonantSync

@Suite("SyncPairingAndCrypto")
struct SyncPairingAndCryptoTests {

    @Test("Pairing payload round-trips through URI and JSON")
    func pairingPayloadURIRoundTripAndJSONFallback() throws {
        let key = Curve25519.Signing.PrivateKey()
        let expiresAt = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = SyncPairingPayload(
            deviceID: "mac-device-1234",
            deviceName: "Taylor's MacBook Pro",
            signingPublicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString(),
            pairingToken: "secret-token-abc123",
            expiresAt: expiresAt,
            serviceName: "Taylor's MacBook Pro (mac-devi)",
            directHost: "127.0.0.1",
            directPort: 45123
        )

        let uri = payload.toURIString()
        #expect(uri.hasPrefix("resonant-sync://pair?"))
        let parsedFromURI = try SyncPairingPayload.parse(uri)
        #expect(parsedFromURI == payload)

        let json = try payload.toJSONString()
        let parsedFromJSON = try SyncPairingPayload.parse(json)
        #expect(parsedFromJSON == payload)
    }

    @Test("Pairing payload rejects malformed keys and unknown schemes")
    func pairingPayloadRejectsMalformedKeyAndBadScheme() {
        #expect(throws: Error.self) {
            _ = try SyncPairingPayload.parse("https://example.com/pair")
        }
        #expect(throws: Error.self) {
            _ = try SyncPairingPayload.parse(
                "resonant-sync://pair?v=1&id=a&name=Mac&pk=not-a-valid-key&tok=t&exp=9999999999&svc=Mac"
            )
        }
    }

    @Test("Identity store persists Curve25519 identity and pinned peers")
    func identityStorePersistsIdentityAndPinnedPeers() throws {
        let backing = InMemorySyncSecretStorage()
        let store1 = SyncIdentityStore(storage: backing)
        let id1 = try store1.loadOrCreateIdentity(defaultDeviceName: "My Mac")

        let store2 = SyncIdentityStore(storage: backing)
        let id2 = try store2.loadOrCreateIdentity(defaultDeviceName: "Ignored Name")
        #expect(id1.deviceID == id2.deviceID)
        #expect(id1.signingPublicKeyBase64 == id2.signingPublicKeyBase64)

        let peerKey = Curve25519.Signing.PrivateKey()
        let peer = PairedPeerRecord(
            deviceID: "iphone-1",
            deviceName: "iPhone 16 Pro",
            signingPublicKeyBase64: peerKey.publicKey.rawRepresentation.base64EncodedString()
        )
        try store1.savePairedPeer(peer)
        #expect(store2.pairedPeers().count == 1)
        #expect(store2.pairedPeer(deviceID: "iphone-1")?.deviceName == "iPhone 16 Pro")

        try store2.removePairedPeer(deviceID: "iphone-1")
        #expect(store1.pairedPeers().isEmpty)
    }

    @Test("Encrypted handshake succeeds and tampered frames fail AEAD authentication")
    func encryptedHandshakeAndTamperRejection() async throws {
        let serverStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let clientStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let serverIdentity = try serverStore.loadOrCreateIdentity(defaultDeviceName: "Mac")
        let clientIdentity = try clientStore.loadOrCreateIdentity(defaultDeviceName: "iPhone")

        try serverStore.savePairedPeer(PairedPeerRecord(
            deviceID: clientIdentity.deviceID,
            deviceName: clientIdentity.deviceName,
            signingPublicKeyBase64: clientIdentity.signingPublicKeyBase64
        ))

        let (clientPipe, serverPipe) = InMemoryPipe.makePair()

        async let serverHandshakeTask = SyncWireCrypto.performServerHandshake(
            transport: serverPipe,
            localIdentity: serverIdentity,
            identityStore: serverStore,
            hasActivePairingSession: { false }
        )
        async let clientHandshakeTask = SyncWireCrypto.performClientHandshake(
            transport: clientPipe,
            localIdentity: clientIdentity,
            mode: .sync,
            expectedServerDeviceID: serverIdentity.deviceID,
            expectedServerSigningPublicKeyBase64: serverIdentity.signingPublicKeyBase64
        )

        let (serverResult, clientResult) = try await (serverHandshakeTask, clientHandshakeTask)
        #expect(serverResult.remoteDeviceID == clientIdentity.deviceID)
        #expect(clientResult.remoteDeviceID == serverIdentity.deviceID)

        let secretPayload = Data("Zero-cloud private meeting notes".utf8)
        try await clientResult.channel.send(secretPayload)
        let receivedByServer = try await serverResult.channel.receive()
        #expect(receivedByServer == secretPayload)

        let replyPayload = Data("Mac transcript ready".utf8)
        try await serverResult.channel.send(replyPayload)
        let receivedByClient = try await clientResult.channel.receive()
        #expect(receivedByClient == replyPayload)

        // Flip a ciphertext bit in transit -> ChaChaPoly AEAD must fail
        let (cTamper, sTamper) = InMemoryPipe.makePair()
        let sharedKey = SymmetricKey(size: .bits256)
        let hash = Data("session-transcript-hash".utf8)
        let sender = SyncEncryptedChannel(
            transport: cTamper,
            role: .client,
            c2sKey: sharedKey,
            s2cKey: sharedKey,
            transcriptHash: hash
        )
        let receiver = SyncEncryptedChannel(
            transport: TamperingFrameTransport(wrapping: sTamper),
            role: .server,
            c2sKey: sharedKey,
            s2cKey: sharedKey,
            transcriptHash: hash
        )
        try await sender.send(Data("authentic message".utf8))
        await #expect(throws: SyncCryptoError.decryptionFailed) {
            _ = try await receiver.receive()
        }
    }

    @Test("A streamed meeting must match its declared size and ID before use")
    func streamedRecordValidation() async throws {
        let (client, server) = InMemoryPipe.makePair()
        let key = SymmetricKey(size: .bits256)
        let hash = Data("record-stream-test".utf8)
        let sender = SyncEncryptedChannel(transport: client, role: .client, c2sKey: key, s2cKey: key, transcriptHash: hash)
        let receiver = SyncEncryptedChannel(transport: server, role: .server, c2sKey: key, s2cKey: key, transcriptHash: hash)
        let record = SyncMeetingRecord(id: UUID(), startedAt: Date(), syncUpdatedAt: Date(), sourceDeviceID: "mac")
        let bytes = try SyncJSONCodec.encode(record)

        await #expect(throws: SyncTransferError.self) {
            try await SyncRecordStream.receive(id: record.id, byteCount: Int.max, over: receiver)
        }
        try await sender.send(bytes)
        await #expect(throws: SyncTransferError.self) {
            try await SyncRecordStream.receive(id: record.id, byteCount: bytes.count + 1, over: receiver)
        }
        try await sender.send(bytes)
        await #expect(throws: SyncTransferError.self) {
            try await SyncRecordStream.receive(id: UUID(), byteCount: bytes.count, over: receiver)
        }
    }

    @Test("Server rejects unpaired peer, never exposes pairing token in plaintext, and rejects invalid pairing proofs")
    func serverRejectsUnpairedPeerAndInvalidPairingProof() async throws {
        let serverStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let clientStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let serverIdentity = try serverStore.loadOrCreateIdentity(defaultDeviceName: "Mac")
        let clientIdentity = try clientStore.loadOrCreateIdentity(defaultDeviceName: "Rogue iPhone")

        // 1. Unpaired peer tries .sync -> rejected
        let (c1, s1) = InMemoryPipe.makePair()
        async let s1Task: Void = {
            await #expect(throws: SyncCryptoError.peerNotPaired) {
                _ = try await SyncWireCrypto.performServerHandshake(
                    transport: s1,
                    localIdentity: serverIdentity,
                    identityStore: serverStore,
                    hasActivePairingSession: { false }
                )
            }
        }()
        do {
            _ = try await SyncWireCrypto.performClientHandshake(
                transport: c1,
                localIdentity: clientIdentity,
                mode: .sync,
                expectedServerDeviceID: serverIdentity.deviceID,
                expectedServerSigningPublicKeyBase64: serverIdentity.signingPublicKeyBase64
            )
            Issue.record("Client should receive handshake rejection")
        } catch let error as SyncCryptoError {
            if case .handshakeRejected = error {
                // expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        await s1Task

        // 2. Pairing mode without active server session -> rejected before channel established
        let (c2, s2) = InMemoryPipe.makePair()
        async let s2Task: Void = {
            await #expect(throws: SyncCryptoError.pairingSessionUnavailable) {
                _ = try await SyncWireCrypto.performServerHandshake(
                    transport: s2,
                    localIdentity: serverIdentity,
                    identityStore: serverStore,
                    hasActivePairingSession: { false }
                )
            }
        }()
        do {
            _ = try await SyncWireCrypto.performClientHandshake(
                transport: c2,
                localIdentity: clientIdentity,
                mode: .pair,
                expectedServerDeviceID: serverIdentity.deviceID,
                expectedServerSigningPublicKeyBase64: serverIdentity.signingPublicKeyBase64
            )
            Issue.record("Client should have been rejected when no pairing session is active")
        } catch let error as SyncCryptoError {
            if case .handshakeRejected = error {
                // expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        await s2Task

        // 3. Pairing token NEVER appears in plaintext ClientHello, and proof is transcript-bound
        let secretToken = "super-secret-qr-token-xyz"
        let (c3, s3) = InMemoryPipe.makePair()
        let spyTransport = CapturingFrameTransport(wrapping: c3)
        async let s3Task = SyncWireCrypto.performServerHandshake(
            transport: s3,
            localIdentity: serverIdentity,
            identityStore: serverStore,
            hasActivePairingSession: { true }
        )
        let clientHS = try await SyncWireCrypto.performClientHandshake(
            transport: spyTransport,
            localIdentity: clientIdentity,
            mode: .pair,
            expectedServerDeviceID: serverIdentity.deviceID,
            expectedServerSigningPublicKeyBase64: serverIdentity.signingPublicKeyBase64
        )
        let serverHS = try await s3Task
        let firstPlaintextFrame = await spyTransport.firstWrittenFrame()
        let firstPlaintextText = String(data: firstPlaintextFrame ?? Data(), encoding: .utf8) ?? ""
        #expect(!firstPlaintextText.contains(secretToken))
        #expect(clientHS.transcriptHash == serverHS.transcriptHash)

        let validProof = SyncWireCrypto.computePairingProof(
            token: secretToken,
            transcriptHash: clientHS.transcriptHash,
            clientDeviceID: clientIdentity.deviceID
        )
        #expect(SyncWireCrypto.verifyPairingProof(
            validProof,
            token: secretToken,
            transcriptHash: serverHS.transcriptHash,
            clientDeviceID: clientIdentity.deviceID
        ))
        #expect(!SyncWireCrypto.verifyPairingProof(
            validProof,
            token: "wrong-token",
            transcriptHash: serverHS.transcriptHash,
            clientDeviceID: clientIdentity.deviceID
        ))
        #expect(!SyncWireCrypto.verifyPairingProof(
            validProof,
            token: secretToken,
            transcriptHash: Data("different-transcript".utf8),
            clientDeviceID: clientIdentity.deviceID
        ))
    }
}

// MARK: - In-Memory Test Pipe Helpers

private actor AsyncFrameQueue {
    private var buffer: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []

    func push(_ data: Data) {
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: data)
        } else {
            buffer.append(data)
        }
    }

    func pop() async throws -> Data {
        if !buffer.isEmpty {
            return buffer.removeFirst()
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private final class InMemoryPipe: SyncFrameTransport, @unchecked Sendable {
    private let incoming: AsyncFrameQueue
    private let outgoing: AsyncFrameQueue

    init(incoming: AsyncFrameQueue, outgoing: AsyncFrameQueue) {
        self.incoming = incoming
        self.outgoing = outgoing
    }

    static func makePair() -> (InMemoryPipe, InMemoryPipe) {
        let q1 = AsyncFrameQueue()
        let q2 = AsyncFrameQueue()
        return (InMemoryPipe(incoming: q1, outgoing: q2), InMemoryPipe(incoming: q2, outgoing: q1))
    }

    func readFrame() async throws -> Data {
        try await incoming.pop()
    }

    func writeFrame(_ payload: Data) async throws {
        await outgoing.push(payload)
    }
}

private final class TamperingFrameTransport: SyncFrameTransport, @unchecked Sendable {
    private let inner: any SyncFrameTransport

    init(wrapping inner: any SyncFrameTransport) {
        self.inner = inner
    }

    func readFrame() async throws -> Data {
        var data = try await inner.readFrame()
        if !data.isEmpty {
            data[data.count - 1] ^= 0xFF
        }
        return data
    }

    func writeFrame(_ payload: Data) async throws {
        try await inner.writeFrame(payload)
    }
}

private actor CapturingFrameTransport: SyncFrameTransport {
    private let inner: any SyncFrameTransport
    private var written: [Data] = []

    init(wrapping inner: any SyncFrameTransport) {
        self.inner = inner
    }

    func firstWrittenFrame() -> Data? {
        written.first
    }

    func readFrame() async throws -> Data {
        try await inner.readFrame()
    }

    func writeFrame(_ payload: Data) async throws {
        written.append(payload)
        try await inner.writeFrame(payload)
    }
}
