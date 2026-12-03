import Foundation
import Network
import Testing
@testable import ResonantSync

@Suite("LocalSync Fast Connect & Endpoint Racing")
struct LocalSyncFastConnectTests {

    @Test("Pairing candidateEndpoints races direct host:port alongside Bonjour service")
    func pairingCandidateOrdering() throws {
        let payload = SyncPairingPayload(
            deviceID: "mac-1",
            deviceName: "Studio Mac",
            signingPublicKeyBase64: Data(repeating: 7, count: 32).base64EncodedString(),
            pairingToken: "tok123",
            expiresAt: Date().addingTimeInterval(300),
            serviceName: "Studio Mac (mac-1)",
            directHost: "192.168.1.42",
            directPort: 54321
        )

        let candidates = try LocalSyncClient.candidateEndpoints(for: payload)
        #expect(candidates.count == 2)
        if case .hostPort = candidates[0] {
            // Expected direct endpoint first
        } else {
            Issue.record("Expected direct hostPort as first candidate")
        }
        if case .service = candidates[1] {
            // Expected Bonjour backup second
        } else {
            Issue.record("Expected Bonjour service as second candidate")
        }

        // Explicit hostPort override remains exclusive/deterministic
        let explicit = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: 9999)
        let overrideCandidates = try LocalSyncClient.candidateEndpoints(for: payload, override: explicit)
        #expect(overrideCandidates == [explicit])
    }

    @Test("Sync candidateEndpoints races saved host:port with Bonjour service unless direct override is passed")
    func syncCandidateOrdering() throws {
        let peer = PairedPeerRecord(
            deviceID: "mac-2",
            deviceName: "MacBook Pro",
            signingPublicKeyBase64: Data(repeating: 9, count: 32).base64EncodedString(),
            pairedAt: Date(),
            lastSyncedAt: nil,
            serviceName: "MacBook Pro (mac-2)",
            lastKnownHost: "10.0.0.12",
            lastKnownPort: 60123
        )

        let autoCandidates = try LocalSyncClient.candidateEndpoints(for: peer)
        #expect(autoCandidates.count == 2)
        if case .hostPort = autoCandidates[0] {} else {
            Issue.record("Expected saved direct hostPort first")
        }
        if case .service = autoCandidates[1] {} else {
            Issue.record("Expected Bonjour service second")
        }

        let discoveredBonjour = NWEndpoint.service(
            name: "MacBook Pro (mac-2)",
            type: SyncPairingPayload.bonjourServiceType,
            domain: "local.",
            interface: nil
        )
        let bonjourAndDirect = try LocalSyncClient.candidateEndpoints(for: peer, override: discoveredBonjour)
        #expect(bonjourAndDirect.count == 2)

        // Passive auto-sync with discovered Bonjour skips saved direct hint so stale IPs are never probed.
        let bonjourOnly = try LocalSyncClient.candidateEndpoints(
            for: peer,
            override: discoveredBonjour,
            includeSavedDirectHint: false
        )
        #expect(bonjourOnly == [discoveredBonjour])

        let manualDirect = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: 44444)
        let manualOnly = try LocalSyncClient.candidateEndpoints(for: peer, override: manualDirect)
        #expect(manualOnly == [manualDirect])
    }

    @Test("Racing direct host:port against non-existent Bonjour service connects immediately without waiting for timeout")
    func fastConnectWinsOverUnreachableBonjour() async throws {
        let macIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = FastConnectMockStorage()
        let phoneStorage = FastConnectMockStorage()

        let server = LocalSyncServer(
            identityStore: macIdentity,
            storage: macStorage,
            defaultDeviceName: "Mac Host",
            port: 0,
            advertiseBonjour: false
        )
        let port = try await server.start()
        defer { server.stop() }

        let payload = try server.startPairingSession(ttl: 120, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentity, defaultDeviceName: "iPhone Client")

        // No explicit override: races 127.0.0.1:<port> AND non-advertised Bonjour service simultaneously.
        let startedAt = Date()
        let paired = try await client.pair(payload: payload, endpoint: nil, timeoutSeconds: 10)
        let pairElapsed = Date().timeIntervalSince(startedAt)

        #expect(pairElapsed < 4.0)
        #expect(paired.lastKnownHost == "127.0.0.1")
        #expect(paired.lastKnownPort == port)

        // Immediate post-pair sync (also endpoint: nil, racing saved 127.0.0.1:<port> + non-advertised Bonjour)
        let syncStartedAt = Date()
        let summary = try await client.sync(with: paired, endpoint: nil, storage: phoneStorage, timeoutSeconds: 10)
        let syncElapsed = Date().timeIntervalSince(syncStartedAt)

        #expect(syncElapsed < 4.0)
        #expect(summary.peerDeviceID == paired.deviceID)
    }

    @Test("connectFirstReady fails fast on ECONNREFUSED and lets the healthy endpoint win")
    func connectFirstReadyFallsBackPastRefusedPort() async throws {
        let macIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = FastConnectMockStorage()
        let server = LocalSyncServer(
            identityStore: macIdentity,
            storage: macStorage,
            defaultDeviceName: "Mac Host",
            port: 0,
            advertiseBonjour: false
        )
        let livePort = try await server.start()
        defer { server.stop() }

        // Allocate and immediately close a TCP socket synchronously so the port deterministically
        // returns ECONNREFUSED on loopback.
        let deadPort = try Self.allocateGuaranteedClosedLoopbackPort()

        let deadEndpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: deadPort)
        let liveEndpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: livePort)

        let started = Date()
        let connected = try await NWConnectionChannel.connectFirstReady(
            endpoints: [deadEndpoint, liveEndpoint],
            timeoutSeconds: 8
        )
        defer { connected.channel.close() }
        let elapsed = Date().timeIntervalSince(started)

        #expect(elapsed < 3.0)
        #expect(connected.channel.resolvedRemoteHostPort()?.port == livePort)
        #expect(connected.endpoint == liveEndpoint)
    }

    @Test("Stale TCP listener failing handshake does not block fallback to authenticated Mac")
    func staleListenerFallsBackToAuthenticatedMac() async throws {
        let macIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = FastConnectMockStorage()
        let phoneStorage = FastConnectMockStorage()

        // Start a real Mac server with Bonjour enabled on loopback/LAN
        let realServer = LocalSyncServer(
            identityStore: macIdentity,
            storage: macStorage,
            defaultDeviceName: "Real Mac",
            port: 0,
            advertiseBonjour: true
        )
        let realPort = try await realServer.start()
        defer { realServer.stop() }

        // Pair cleanly first
        let payload = try realServer.startPairingSession(ttl: 120, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentity, defaultDeviceName: "iPhone Client")
        let realEndpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: realPort)
        let paired = try await client.pair(payload: payload, endpoint: realEndpoint, timeoutSeconds: 8)

        // Start a DIFFERENT/unrelated server on another port (simulating another app or different Mac
        // occupying the phone's stale lastKnownHost:lastKnownPort).
        let imposterServer = LocalSyncServer(
            identityStore: SyncIdentityStore(storage: InMemorySyncSecretStorage()),
            storage: FastConnectMockStorage(),
            defaultDeviceName: "Unrelated Service",
            port: 0,
            advertiseBonjour: false
        )
        let stalePort = try await imposterServer.start()
        defer { imposterServer.stop() }

        // Overwrite the saved direct hint to point at the imposter port while keeping real Bonjour serviceName.
        try phoneIdentity.markSynced(
            deviceID: paired.deviceID,
            at: Date(),
            host: "127.0.0.1",
            port: stalePort
        )
        let stalePeer = try #require(phoneIdentity.pairedPeer(deviceID: paired.deviceID))
        #expect(stalePeer.lastKnownPort == stalePort)

        // Sync with no explicit override: stale 127.0.0.1:stalePort connects first over TCP,
        // fails Ed25519 key verification, is discarded, and Bonjour connects to the real Mac!
        let summary = try await client.sync(
            with: stalePeer,
            endpoint: nil,
            storage: phoneStorage,
            timeoutSeconds: 10
        )
        #expect(summary.peerDeviceID == paired.deviceID)

        // Stale direct hint is either repaired to the real Mac's port (if IPv4/routable IPv6)
        // or cleared to nil (if Bonjour resolved over link-local IPv6/AWDL) — never left pointing at stalePort!
        let repaired = try #require(phoneIdentity.pairedPeer(deviceID: paired.deviceID))
        #expect(repaired.lastKnownPort != stalePort)
        if let repairedPort = repaired.lastKnownPort {
            #expect(repairedPort == realPort)
        }
    }

    @Test("Silent TCP blackhole on stale address does not block or delay Bonjour authentication")
    func silentBlackholeListenerDoesNotStarveBonjour() async throws {
        let macIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentity = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = FastConnectMockStorage()
        let phoneStorage = FastConnectMockStorage()

        let realServer = LocalSyncServer(
            identityStore: macIdentity,
            storage: macStorage,
            defaultDeviceName: "Real Mac Silent Test",
            port: 0,
            advertiseBonjour: true
        )
        let realPort = try await realServer.start()
        defer { realServer.stop() }

        let payload = try realServer.startPairingSession(ttl: 120, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentity, defaultDeviceName: "iPhone Client")
        let realEndpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: realPort)
        let paired = try await client.pair(payload: payload, endpoint: realEndpoint, timeoutSeconds: 8)

        // Start a silent TCP listener that accepts sockets and NEVER writes a single byte.
        let blackhole = try NWListener(using: .tcp)
        let blackholeQueue = DispatchQueue(label: "test.silent.blackhole")
        let socketBag = LockedConnectionBag()
        blackhole.newConnectionHandler = { conn in
            socketBag.add(conn)
            conn.start(queue: blackholeQueue)
            // Deliberately never send or close — pure silent TCP blackhole!
        }
        let blackholePort: UInt16 = try await withCheckedThrowingContinuation { cont in
            blackhole.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    blackhole.stateUpdateHandler = nil
                    cont.resume(returning: blackhole.port?.rawValue ?? 0)
                case .failed(let err):
                    blackhole.stateUpdateHandler = nil
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            blackhole.start(queue: blackholeQueue)
        }
        defer {
            blackhole.cancel()
            socketBag.cancelAll()
        }

        // Point saved direct hint at the silent TCP blackhole while keeping Bonjour serviceName intact.
        try phoneIdentity.markSynced(
            deviceID: paired.deviceID,
            at: Date(),
            host: "127.0.0.1",
            port: blackholePort
        )
        let poisonedPeer = try #require(phoneIdentity.pairedPeer(deviceID: paired.deviceID))

        let started = Date()
        let summary = try await client.sync(
            with: poisonedPeer,
            endpoint: nil,
            storage: phoneStorage,
            timeoutSeconds: 10
        )
        let elapsed = Date().timeIntervalSince(started)

        #expect(summary.peerDeviceID == paired.deviceID)
        // Must complete promptly via Bonjour without waiting for the 10s/30s blackhole read timeout!
        #expect(elapsed < 4.0)

        let repaired = try #require(phoneIdentity.pairedPeer(deviceID: paired.deviceID))
        #expect(repaired.lastKnownPort != blackholePort)
    }

    private static func allocateGuaranteedClosedLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SyncTransferError.connectionFailed("Could not create test socket.")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw SyncTransferError.connectionFailed("Could not bind test socket.")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw SyncTransferError.connectionFailed("Could not read bound port.")
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }
}

private final class LockedConnectionBag: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    func add(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
    }

    func cancelAll() {
        let taken: [NWConnection] = lock.withLock {
            let current = connections
            connections.removeAll()
            return current
        }
        for connection in taken {
            connection.cancel()
        }
    }
}

private actor FastConnectMockStorage: LocalSyncStorageAdapter {
    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        SyncManifest(deviceID: deviceID, deviceName: deviceName, entries: [], dictionaryEntries: [])
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] { [] }
    func upsertSyncRecords(_ records: [SyncMeetingRecord]) async throws {}
    func audioFileURL(forMeetingID id: UUID) async throws -> URL? { nil }
    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(id.uuidString)-\(fileName)")
    }
    func finalizeReceivedAudio(forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String, byteCount: Int64) async throws {}
}
