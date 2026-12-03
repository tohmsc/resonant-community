import CryptoKit
import Foundation
import Security

public enum SyncIdentityError: LocalizedError, Sendable {
    case keychainFailure(OSStatus)
    case corruptIdentityData

    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let status):
            return "Keychain operation failed with status \(status)."
        case .corruptIdentityData:
            return "Stored Resonant Sync identity data is invalid."
        }
    }
}

/// Abstract secret storage so Keychain is used in production and an in-memory store in tests.
public protocol SyncSecretStorage: Sendable {
    func read(key: String) throws -> Data?
    func write(_ data: Data, forKey key: String) throws
    func delete(key: String) throws
}

/// Thread-safe in-memory storage for deterministic unit and loopback tests.
public final class InMemorySyncSecretStorage: SyncSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    public init() {}

    public func read(key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    public func write(_ data: Data, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values[key] = data
    }

    public func delete(key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: key)
    }
}

/// Keychain-backed secret storage (works identically on macOS 14+ and iOS 17+).
public final class KeychainSyncSecretStorage: SyncSecretStorage, @unchecked Sendable {
    public let service: String

    public init(service: String = "com.resonance.resonant.localsync") {
        self.service = service
    }

    public func read(key: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SyncIdentityError.keychainFailure(status)
        }
        return result as? Data
    }

    public func write(_ data: Data, forKey key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw SyncIdentityError.keychainFailure(updateStatus)
        }

        var addQuery = query
        for (k, v) in attributes {
            addQuery[k] = v
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SyncIdentityError.keychainFailure(addStatus)
        }
    }

    public func delete(key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SyncIdentityError.keychainFailure(status)
        }
    }
}

/// This device's persistent Curve25519 Ed25519 signing identity.
public struct LocalDeviceIdentity: Sendable {
    public let deviceID: String
    public let deviceName: String
    public let signingPrivateKey: Curve25519.Signing.PrivateKey

    public var signingPublicKey: Curve25519.Signing.PublicKey {
        signingPrivateKey.publicKey
    }

    public var signingPublicKeyBase64: String {
        signingPublicKey.rawRepresentation.base64EncodedString()
    }

    public init(deviceID: String, deviceName: String, signingPrivateKey: Curve25519.Signing.PrivateKey) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.signingPrivateKey = signingPrivateKey
    }
}

/// Manages this device's persistent Curve25519 signing identity and pinned paired peers.
public final class SyncIdentityStore: @unchecked Sendable {
    private struct StoredIdentity: Codable {
        let deviceID: String
        var deviceName: String
        let signingPrivateKeyBase64: String
    }

    private static let identityStorageKey = "local-device-identity-v1"
    private static let peersStorageKey = "paired-peers-v1"

    private let storage: any SyncSecretStorage
    private let lock = NSLock()

    public init(storage: any SyncSecretStorage = KeychainSyncSecretStorage()) {
        self.storage = storage
    }

    public func loadOrCreateIdentity(defaultDeviceName: String) throws -> LocalDeviceIdentity {
        lock.lock()
        defer { lock.unlock() }

        let cleanedName = defaultDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = cleanedName.isEmpty ? "Resonant Device" : cleanedName

        if let data = try storage.read(key: Self.identityStorageKey) {
            let stored = try SyncJSONCodec.decode(StoredIdentity.self, from: data)
            guard let rawKey = Data(base64Encoded: stored.signingPrivateKeyBase64),
                  let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawKey) else {
                throw SyncIdentityError.corruptIdentityData
            }
            return LocalDeviceIdentity(
                deviceID: stored.deviceID,
                deviceName: stored.deviceName.isEmpty ? fallbackName : stored.deviceName,
                signingPrivateKey: privateKey
            )
        }

        let privateKey = Curve25519.Signing.PrivateKey()
        let deviceID = UUID().uuidString.lowercased()
        let stored = StoredIdentity(
            deviceID: deviceID,
            deviceName: fallbackName,
            signingPrivateKeyBase64: privateKey.rawRepresentation.base64EncodedString()
        )
        let encoded = try SyncJSONCodec.encode(stored)
        try storage.write(encoded, forKey: Self.identityStorageKey)
        return LocalDeviceIdentity(
            deviceID: deviceID,
            deviceName: fallbackName,
            signingPrivateKey: privateKey
        )
    }

    public func updateDeviceName(_ newName: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = try storage.read(key: Self.identityStorageKey) else {
            return
        }
        var stored = try SyncJSONCodec.decode(StoredIdentity.self, from: data)
        stored.deviceName = trimmed
        try storage.write(try SyncJSONCodec.encode(stored), forKey: Self.identityStorageKey)
    }

    public func pairedPeers() -> [PairedPeerRecord] {
        lock.lock()
        defer { lock.unlock() }
        return readPeersLocked()
    }

    public func pairedPeer(deviceID: String) -> PairedPeerRecord? {
        lock.lock()
        defer { lock.unlock() }
        return readPeersLocked().first { $0.deviceID == deviceID }
    }

    public func savePairedPeer(_ peer: PairedPeerRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        var peers = readPeersLocked()
        if let index = peers.firstIndex(where: { $0.deviceID == peer.deviceID }) {
            peers[index] = peer
        } else {
            peers.append(peer)
        }
        peers.sort { $0.pairedAt < $1.pairedAt }
        try writePeersLocked(peers)
    }

    public func markSynced(
        deviceID: String,
        at date: Date = Date(),
        deviceName: String? = nil,
        host: String? = nil,
        port: UInt16? = nil,
        clearDirectHint: Bool = false
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        var peers = readPeersLocked()
        guard let index = peers.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        peers[index].lastSyncedAt = date
        if let deviceName, !deviceName.isEmpty {
            peers[index].deviceName = deviceName
        }
        if clearDirectHint {
            peers[index].lastKnownHost = nil
            peers[index].lastKnownPort = nil
        }
        if let host, !host.isEmpty {
            peers[index].lastKnownHost = host
        }
        if let port, port > 0 {
            peers[index].lastKnownPort = port
        }
        try writePeersLocked(peers)
    }

    public func removePairedPeer(deviceID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var peers = readPeersLocked()
        peers.removeAll { $0.deviceID == deviceID }
        try writePeersLocked(peers)
    }

    public func removeAllPairedPeers() throws {
        lock.lock()
        defer { lock.unlock() }
        try writePeersLocked([])
    }

    private func readPeersLocked() -> [PairedPeerRecord] {
        guard let data = try? storage.read(key: Self.peersStorageKey), !data.isEmpty else {
            return []
        }
        return (try? SyncJSONCodec.decode([PairedPeerRecord].self, from: data)) ?? []
    }

    private func writePeersLocked(_ peers: [PairedPeerRecord]) throws {
        let data = try SyncJSONCodec.encode(peers)
        try storage.write(data, forKey: Self.peersStorageKey)
    }
}
