import CryptoKit
import Foundation
import Security

public enum SyncCryptoError: LocalizedError, Sendable, Equatable {
    case invalidFrameLength(Int)
    case frameTooLarge(Int)
    case unexpectedEOF
    case unsupportedProtocolVersion(Int)
    case invalidPublicKey
    case invalidSignature
    case peerNotPaired
    case peerKeyMismatch
    case pairingSessionUnavailable
    case pairingTokenInvalid
    case handshakeRejected(String)
    case decryptionFailed
    case nonceExhausted

    public var errorDescription: String? {
        switch self {
        case .invalidFrameLength(let len):
            return "Invalid frame length: \(len)."
        case .frameTooLarge(let len):
            return "Frame exceeds maximum allowed size (\(len) bytes)."
        case .unexpectedEOF:
            return "Connection closed unexpectedly."
        case .unsupportedProtocolVersion(let version):
            return "Unsupported sync protocol version (\(version))."
        case .invalidPublicKey:
            return "Peer sent an invalid Curve25519 key."
        case .invalidSignature:
            return "Peer cryptographic signature verification failed."
        case .peerNotPaired:
            return "This device is not paired with the remote Mac."
        case .peerKeyMismatch:
            return "Remote peer identity key does not match the pinned key."
        case .pairingSessionUnavailable:
            return "No active pairing session on Mac. Click 'Pair iPhone' on your Mac first."
        case .pairingTokenInvalid:
            return "Pairing code is invalid or expired."
        case .handshakeRejected(let message):
            return message
        case .decryptionFailed:
            return "Encrypted message authentication failed (tampered or out-of-order frame)."
        case .nonceExhausted:
            return "Session encryption nonce counter exhausted."
        }
    }
}

/// Abstract bidirectional frame transport used by `SyncWireCrypto` so handshakes
/// and encrypted channels can be tested directly in-memory as well as over `NWConnection`.
public protocol SyncFrameTransport: Sendable {
    func readFrame() async throws -> Data
    func writeFrame(_ payload: Data) async throws
}

/// Length-prefixed framing helpers (4-byte big-endian unsigned integer header).
public enum SyncWireFraming {
    public static let headerSize = 4
    public static let maxFrameSize = 16 * 1024 * 1024 // 16 MiB

    public static func encodeLengthHeader(_ length: Int) throws -> Data {
        guard length >= 0 else { throw SyncCryptoError.invalidFrameLength(length) }
        guard length <= maxFrameSize else { throw SyncCryptoError.frameTooLarge(length) }
        var bigEndian = UInt32(length).bigEndian
        return Data(bytes: &bigEndian, count: headerSize)
    }

    public static func decodeLengthHeader(_ data: Data) throws -> Int {
        guard data.count == headerSize else {
            throw SyncCryptoError.invalidFrameLength(data.count)
        }
        let value = data.withUnsafeBytes { rawBuffer -> UInt32 in
            var bigEndian: UInt32 = 0
            memcpy(&bigEndian, rawBuffer.baseAddress!, headerSize)
            return UInt32(bigEndian: bigEndian)
        }
        let length = Int(value)
        guard length <= maxFrameSize else {
            throw SyncCryptoError.frameTooLarge(length)
        }
        return length
    }

    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return Data(bytes)
    }

    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}

/// Role in the authenticated handshake.
public enum SyncHandshakeRole: Sendable, Equatable {
    case client
    case server
}

/// Mode requested by the client during the handshake.
public enum SyncHandshakeMode: String, Codable, Sendable, Equatable {
    case pair
    case sync
}

/// Active pairing token held in memory by `LocalSyncServer` during a timed pairing window.
public struct ActivePairingSession: Sendable, Equatable {
    public let id: UUID
    public let token: String
    public let expiresAt: Date
    public let payload: SyncPairingPayload

    public init(id: UUID = UUID(), token: String, expiresAt: Date, payload: SyncPairingPayload) {
        self.id = id
        self.token = token
        self.expiresAt = expiresAt
        self.payload = payload
    }

    public func isActive(at now: Date = Date()) -> Bool {
        now < expiresAt
    }

    public func isValid(token candidate: String, at now: Date = Date()) -> Bool {
        guard now < expiresAt else { return false }
        return SyncWireFraming.constantTimeEqual(Data(token.utf8), Data(candidate.utf8))
    }
}

/// Result of a mutually-authenticated Curve25519 ECDH + Ed25519 handshake.
public struct AuthenticatedHandshakeResult: Sendable {
    public let mode: SyncHandshakeMode
    public let remoteDeviceID: String
    public let remoteDeviceName: String
    public let remoteSigningPublicKeyBase64: String
    public let transcriptHash: Data
    public let channel: SyncEncryptedChannel
}

/// ChaCha20-Poly1305 AEAD bidirectional channel with directional HKDF keys,
/// session-bound transcript AAD, and strictly monotonic 64-bit nonces.
public actor SyncEncryptedChannel {
    private let transport: any SyncFrameTransport
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let sendDirectionByte: UInt8
    private let receiveDirectionByte: UInt8
    private let transcriptHash: Data
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0

    public init(
        transport: any SyncFrameTransport,
        role: SyncHandshakeRole,
        c2sKey: SymmetricKey,
        s2cKey: SymmetricKey,
        transcriptHash: Data
    ) {
        self.transport = transport
        self.transcriptHash = transcriptHash
        switch role {
        case .client:
            self.sendKey = c2sKey
            self.receiveKey = s2cKey
            self.sendDirectionByte = 0x01
            self.receiveDirectionByte = 0x02
        case .server:
            self.sendKey = s2cKey
            self.receiveKey = c2sKey
            self.sendDirectionByte = 0x02
            self.receiveDirectionByte = 0x01
        }
    }

    public func send(_ plaintext: Data) async throws {
        guard sendCounter < UInt64.max else { throw SyncCryptoError.nonceExhausted }
        let counter = sendCounter
        sendCounter += 1
        let nonce = try Self.makeNonce(directionByte: sendDirectionByte, counter: counter)
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: sendKey,
            nonce: nonce,
            authenticating: transcriptHash
        )
        try await transport.writeFrame(sealed.combined)
    }

    public func receive() async throws -> Data {
        guard receiveCounter < UInt64.max else { throw SyncCryptoError.nonceExhausted }
        let combined = try await transport.readFrame()
        let counter = receiveCounter
        receiveCounter += 1
        let expectedNonce = try Self.makeNonce(directionByte: receiveDirectionByte, counter: counter)

        let box: ChaChaPoly.SealedBox
        do {
            box = try ChaChaPoly.SealedBox(combined: combined)
        } catch {
            throw SyncCryptoError.decryptionFailed
        }

        // Verify the nonce embedded in the sealed box matches our strictly monotonic counter.
        guard SyncWireFraming.constantTimeEqual(Data(box.nonce), Data(expectedNonce)) else {
            throw SyncCryptoError.decryptionFailed
        }

        do {
            return try ChaChaPoly.open(box, using: receiveKey, authenticating: transcriptHash)
        } catch {
            throw SyncCryptoError.decryptionFailed
        }
    }

    public func sendJSON<T: Encodable>(_ value: T) async throws {
        let data = try SyncJSONCodec.encode(value)
        try await send(data)
    }

    public func receiveJSON<T: Decodable>(_ type: T.Type) async throws -> T {
        let data = try await receive()
        return try SyncJSONCodec.decode(type, from: data)
    }

    private static func makeNonce(directionByte: UInt8, counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(capacity: 12)
        bytes.append(directionByte)
        bytes.append(contentsOf: [0, 0, 0])
        var bigEndian = counter.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

/// Implements the mutually-authenticated handshake (Curve25519 ECDH + Ed25519 transcript signatures
/// + HKDF-SHA256 directional key derivation) for both pairing and pinned-peer sync sessions.
public enum SyncWireCrypto {
    public static let protocolVersion = SyncManifest.currentProtocolVersion

    private static let clientSignDomain = Data("resonant-sync-v1-client-hello".utf8)
    private static let serverSignDomain = Data("resonant-sync-v1-server-hello".utf8)
    private static let pairProofDomain = Data("resonant-sync-v1-pair-auth".utf8)
    private static let c2sInfo = Data("resonant-sync-v1-c2s".utf8)
    private static let s2cInfo = Data("resonant-sync-v1-s2c".utf8)

    struct ClientHello: Codable {
        let protocolVersion: Int
        let mode: SyncHandshakeMode
        let deviceID: String
        let deviceName: String
        let signingPublicKeyBase64: String
        let ephemeralPublicKeyBase64: String
        let nonceBase64: String
        let signatureBase64: String
    }

    struct ServerHello: Codable {
        let protocolVersion: Int
        let accepted: Bool
        let errorMessage: String?
        let deviceID: String
        let deviceName: String
        let signingPublicKeyBase64: String
        let ephemeralPublicKeyBase64: String
        let nonceBase64: String
        let signatureBase64: String
    }

    /// Computes a transcript-bound HMAC-SHA256 proof of possession of the QR pairing token.
    /// Sent ONLY inside the server-authenticated, ChaChaPoly-encrypted channel so the QR secret
    /// never crosses plaintext TCP and cannot be replayed across sessions.
    public static func computePairingProof(
        token: String,
        transcriptHash: Data,
        clientDeviceID: String
    ) -> Data {
        let keyMaterial = SHA256.hash(data: Data(token.utf8))
        let key = SymmetricKey(data: keyMaterial)
        var mac = HMAC<SHA256>(key: key)
        mac.update(data: pairProofDomain)
        mac.update(data: transcriptHash)
        mac.update(data: Data(clientDeviceID.utf8))
        return Data(mac.finalize())
    }

    public static func verifyPairingProof(
        _ proof: Data,
        token: String,
        transcriptHash: Data,
        clientDeviceID: String
    ) -> Bool {
        let expected = computePairingProof(
            token: token,
            transcriptHash: transcriptHash,
            clientDeviceID: clientDeviceID
        )
        return SyncWireFraming.constantTimeEqual(proof, expected)
    }

    // MARK: - Client Handshake

    public static func performClientHandshake(
        transport: any SyncFrameTransport,
        localIdentity: LocalDeviceIdentity,
        mode: SyncHandshakeMode,
        expectedServerDeviceID: String,
        expectedServerSigningPublicKeyBase64: String
    ) async throws -> AuthenticatedHandshakeResult {
        guard let expectedServerKeyData = Data(base64Encoded: expectedServerSigningPublicKeyBase64),
              let expectedServerSigningKey = try? Curve25519.Signing.PublicKey(rawRepresentation: expectedServerKeyData) else {
            throw SyncCryptoError.invalidPublicKey
        }

        let clientEphemeral = Curve25519.KeyAgreement.PrivateKey()
        let clientNonce = SyncWireFraming.randomBytes(count: 32)
        let clientEphemeralBase64 = clientEphemeral.publicKey.rawRepresentation.base64EncodedString()
        let clientNonceBase64 = clientNonce.base64EncodedString()

        let clientSignInput = clientSignatureTranscript(
            protocolVersion: protocolVersion,
            mode: mode,
            deviceID: localIdentity.deviceID,
            signingPublicKeyBase64: localIdentity.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: clientEphemeralBase64,
            nonceBase64: clientNonceBase64
        )
        let clientSignature = try localIdentity.signingPrivateKey.signature(for: clientSignInput)

        let clientHello = ClientHello(
            protocolVersion: protocolVersion,
            mode: mode,
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName,
            signingPublicKeyBase64: localIdentity.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: clientEphemeralBase64,
            nonceBase64: clientNonceBase64,
            signatureBase64: clientSignature.base64EncodedString()
        )
        let clientHelloBytes = try SyncJSONCodec.encode(clientHello)
        try await transport.writeFrame(clientHelloBytes)

        let serverHelloBytes = try await transport.readFrame()
        let serverHello = try SyncJSONCodec.decode(ServerHello.self, from: serverHelloBytes)

        guard serverHello.protocolVersion == protocolVersion else {
            throw SyncCryptoError.unsupportedProtocolVersion(serverHello.protocolVersion)
        }
        guard serverHello.accepted else {
            throw SyncCryptoError.handshakeRejected(serverHello.errorMessage ?? "Connection rejected by Mac.")
        }
        guard serverHello.deviceID == expectedServerDeviceID else {
            throw SyncCryptoError.peerKeyMismatch
        }
        guard serverHello.signingPublicKeyBase64 == expectedServerSigningPublicKeyBase64 else {
            throw SyncCryptoError.peerKeyMismatch
        }
        guard let serverSigData = Data(base64Encoded: serverHello.signatureBase64),
              let serverEphData = Data(base64Encoded: serverHello.ephemeralPublicKeyBase64),
              let serverEphemeralPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverEphData) else {
            throw SyncCryptoError.invalidPublicKey
        }

        let serverSignInput = serverSignatureTranscript(
            clientHelloBytes: clientHelloBytes,
            protocolVersion: serverHello.protocolVersion,
            deviceID: serverHello.deviceID,
            signingPublicKeyBase64: serverHello.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: serverHello.ephemeralPublicKeyBase64,
            nonceBase64: serverHello.nonceBase64
        )
        guard expectedServerSigningKey.isValidSignature(serverSigData, for: serverSignInput) else {
            throw SyncCryptoError.invalidSignature
        }

        let (c2sKey, s2cKey, transcriptHash) = try deriveSessionKeys(
            localEphemeral: clientEphemeral,
            remoteEphemeral: serverEphemeralPub,
            clientHelloBytes: clientHelloBytes,
            serverHelloBytes: serverHelloBytes
        )

        let channel = SyncEncryptedChannel(
            transport: transport,
            role: .client,
            c2sKey: c2sKey,
            s2cKey: s2cKey,
            transcriptHash: transcriptHash
        )

        return AuthenticatedHandshakeResult(
            mode: mode,
            remoteDeviceID: serverHello.deviceID,
            remoteDeviceName: serverHello.deviceName,
            remoteSigningPublicKeyBase64: serverHello.signingPublicKeyBase64,
            transcriptHash: transcriptHash,
            channel: channel
        )
    }

    // MARK: - Server Handshake

    public static func performServerHandshake(
        transport: any SyncFrameTransport,
        localIdentity: LocalDeviceIdentity,
        identityStore: SyncIdentityStore,
        hasActivePairingSession: @Sendable () -> Bool
    ) async throws -> AuthenticatedHandshakeResult {
        let clientHelloBytes = try await transport.readFrame()
        let clientHello = try SyncJSONCodec.decode(ClientHello.self, from: clientHelloBytes)

        guard clientHello.protocolVersion == protocolVersion else {
            try? await sendRejection(
                transport: transport,
                localIdentity: localIdentity,
                message: "Unsupported sync protocol version \(clientHello.protocolVersion)."
            )
            throw SyncCryptoError.unsupportedProtocolVersion(clientHello.protocolVersion)
        }

        guard let clientSigningRaw = Data(base64Encoded: clientHello.signingPublicKeyBase64),
              let clientSigningPub = try? Curve25519.Signing.PublicKey(rawRepresentation: clientSigningRaw),
              let clientEphRaw = Data(base64Encoded: clientHello.ephemeralPublicKeyBase64),
              let clientEphemeralPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientEphRaw),
              let clientSigData = Data(base64Encoded: clientHello.signatureBase64) else {
            try? await sendRejection(
                transport: transport,
                localIdentity: localIdentity,
                message: "Malformed cryptographic handshake."
            )
            throw SyncCryptoError.invalidPublicKey
        }

        let clientSignInput = clientSignatureTranscript(
            protocolVersion: clientHello.protocolVersion,
            mode: clientHello.mode,
            deviceID: clientHello.deviceID,
            signingPublicKeyBase64: clientHello.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: clientHello.ephemeralPublicKeyBase64,
            nonceBase64: clientHello.nonceBase64
        )
        guard clientSigningPub.isValidSignature(clientSigData, for: clientSignInput) else {
            try? await sendRejection(
                transport: transport,
                localIdentity: localIdentity,
                message: "Invalid peer signature."
            )
            throw SyncCryptoError.invalidSignature
        }

        // Authorization check (evaluated AFTER ClientHello arrives, using current state/time)
        switch clientHello.mode {
        case .pair:
            guard hasActivePairingSession() else {
                try? await sendRejection(
                    transport: transport,
                    localIdentity: localIdentity,
                    message: SyncCryptoError.pairingSessionUnavailable.localizedDescription
                )
                throw SyncCryptoError.pairingSessionUnavailable
            }

        case .sync:
            guard let paired = identityStore.pairedPeer(deviceID: clientHello.deviceID) else {
                try? await sendRejection(
                    transport: transport,
                    localIdentity: localIdentity,
                    message: SyncCryptoError.peerNotPaired.localizedDescription
                )
                throw SyncCryptoError.peerNotPaired
            }
            guard paired.signingPublicKeyBase64 == clientHello.signingPublicKeyBase64 else {
                try? await sendRejection(
                    transport: transport,
                    localIdentity: localIdentity,
                    message: SyncCryptoError.peerKeyMismatch.localizedDescription
                )
                throw SyncCryptoError.peerKeyMismatch
            }
        }

        // Build and send signed ServerHello
        let serverEphemeral = Curve25519.KeyAgreement.PrivateKey()
        let serverNonce = SyncWireFraming.randomBytes(count: 32)
        let serverEphemeralBase64 = serverEphemeral.publicKey.rawRepresentation.base64EncodedString()
        let serverNonceBase64 = serverNonce.base64EncodedString()

        let serverSignInput = serverSignatureTranscript(
            clientHelloBytes: clientHelloBytes,
            protocolVersion: protocolVersion,
            deviceID: localIdentity.deviceID,
            signingPublicKeyBase64: localIdentity.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: serverEphemeralBase64,
            nonceBase64: serverNonceBase64
        )
        let serverSignature = try localIdentity.signingPrivateKey.signature(for: serverSignInput)

        let serverHello = ServerHello(
            protocolVersion: protocolVersion,
            accepted: true,
            errorMessage: nil,
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName,
            signingPublicKeyBase64: localIdentity.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: serverEphemeralBase64,
            nonceBase64: serverNonceBase64,
            signatureBase64: serverSignature.base64EncodedString()
        )
        let serverHelloBytes = try SyncJSONCodec.encode(serverHello)
        try await transport.writeFrame(serverHelloBytes)

        let (c2sKey, s2cKey, transcriptHash) = try deriveSessionKeys(
            localEphemeral: serverEphemeral,
            remoteEphemeral: clientEphemeralPub,
            clientHelloBytes: clientHelloBytes,
            serverHelloBytes: serverHelloBytes
        )

        let channel = SyncEncryptedChannel(
            transport: transport,
            role: .server,
            c2sKey: c2sKey,
            s2cKey: s2cKey,
            transcriptHash: transcriptHash
        )

        return AuthenticatedHandshakeResult(
            mode: clientHello.mode,
            remoteDeviceID: clientHello.deviceID,
            remoteDeviceName: clientHello.deviceName,
            remoteSigningPublicKeyBase64: clientHello.signingPublicKeyBase64,
            transcriptHash: transcriptHash,
            channel: channel
        )
    }

    // MARK: - Helpers

    private static func sendRejection(
        transport: any SyncFrameTransport,
        localIdentity: LocalDeviceIdentity,
        message: String
    ) async throws {
        let reject = ServerHello(
            protocolVersion: protocolVersion,
            accepted: false,
            errorMessage: message,
            deviceID: localIdentity.deviceID,
            deviceName: localIdentity.deviceName,
            signingPublicKeyBase64: localIdentity.signingPublicKeyBase64,
            ephemeralPublicKeyBase64: "",
            nonceBase64: "",
            signatureBase64: ""
        )
        let bytes = try SyncJSONCodec.encode(reject)
        try await transport.writeFrame(bytes)
    }

    private static func clientSignatureTranscript(
        protocolVersion: Int,
        mode: SyncHandshakeMode,
        deviceID: String,
        signingPublicKeyBase64: String,
        ephemeralPublicKeyBase64: String,
        nonceBase64: String
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: clientSignDomain)
        hasher.update(data: Data("\(protocolVersion)|\(mode.rawValue)|\(deviceID)|\(signingPublicKeyBase64)|\(ephemeralPublicKeyBase64)|\(nonceBase64)".utf8))
        return Data(hasher.finalize())
    }

    private static func serverSignatureTranscript(
        clientHelloBytes: Data,
        protocolVersion: Int,
        deviceID: String,
        signingPublicKeyBase64: String,
        ephemeralPublicKeyBase64: String,
        nonceBase64: String
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: serverSignDomain)
        hasher.update(data: clientHelloBytes)
        hasher.update(data: Data("\(protocolVersion)|\(deviceID)|\(signingPublicKeyBase64)|\(ephemeralPublicKeyBase64)|\(nonceBase64)".utf8))
        return Data(hasher.finalize())
    }

    private static func deriveSessionKeys(
        localEphemeral: Curve25519.KeyAgreement.PrivateKey,
        remoteEphemeral: Curve25519.KeyAgreement.PublicKey,
        clientHelloBytes: Data,
        serverHelloBytes: Data
    ) throws -> (c2sKey: SymmetricKey, s2cKey: SymmetricKey, transcriptHash: Data) {
        let sharedSecret = try localEphemeral.sharedSecretFromKeyAgreement(with: remoteEphemeral)
        var transcriptHasher = SHA256()
        transcriptHasher.update(data: clientHelloBytes)
        transcriptHasher.update(data: serverHelloBytes)
        let transcriptHash = Data(transcriptHasher.finalize())

        let c2sKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptHash,
            sharedInfo: c2sInfo,
            outputByteCount: 32
        )
        let s2cKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: transcriptHash,
            sharedInfo: s2cInfo,
            outputByteCount: 32
        )
        return (c2sKey, s2cKey, transcriptHash)
    }
}
