import Foundation
import Network
import Testing
@testable import ResonantSync

@Suite("SyncDictionary")
struct SyncDictionaryTests {

    @Test("SyncDictionaryApplier performs case-insensitive whole-word replacement without corrupting substrings")
    func dictionaryApplierWholeWordCaseInsensitive() {
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let entries: [SyncDictionaryEntry] = [
            SyncDictionaryEntry(id: UUID(), spoken: "api", written: "API", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "resonant sync", written: "ResonantSync", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "resonant", written: "Resonant", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "k8s", written: "Kubernetes", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "suppressed", written: "SHOULD_NOT_APPLY", isSuppressed: true, updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "deleted", written: "GONE", updatedAt: now, deletedAt: now, sourceDeviceID: "mac"),
        ]

        let input = "We built resonant sync for rapid api calls on k8s, while resonant stays suppressed and deleted in capital letters."
        let output = SyncDictionaryApplier.apply(to: input, entries: entries)
        #expect(output == "We built ResonantSync for rapid API calls on Kubernetes, while Resonant stays suppressed and deleted in capital letters.")
    }

    @Test("SyncDictionaryApplier handles punctuation boundaries and avoids recursive replacement")
    func dictionaryApplierPunctuationAndSinglePass() {
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let entries: [SyncDictionaryEntry] = [
            SyncDictionaryEntry(id: UUID(), spoken: "foo", written: "foo bar", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "bar", written: "BAZ", updatedAt: now, sourceDeviceID: "mac"),
            SyncDictionaryEntry(id: UUID(), spoken: "whisper flow", written: "Wispr Flow", updatedAt: now, sourceDeviceID: "mac"),
        ]

        let input = "Hello (WHISPER FLOW)! Check foo, and bar."
        let output = SyncDictionaryApplier.apply(to: input, entries: entries)
        #expect(output == "Hello (Wispr Flow)! Check foo bar, and BAZ.")
    }

    @Test("End-to-end loopback Mac to iPhone custom dictionary sync and application")
    func loopbackDictionarySyncMacToPhoneAndConvergence() async throws {
        let macStorage = DictionaryTestStorageAdapter()
        let phoneStorage = DictionaryTestStorageAdapter()
        let macIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())

        let server = LocalSyncServer(
            identityStore: macIdentityStore,
            storage: macStorage,
            defaultDeviceName: "MacBook Pro",
            port: 0,
            advertiseBonjour: false
        )
        let port = try await server.start()
        defer { server.stop() }

        let endpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: port)
        let client = LocalSyncClient(identityStore: phoneIdentityStore, defaultDeviceName: "iPhone")

        // Pair
        let payload = try server.startPairingSession(ttl: 120, directHost: "127.0.0.1")
        let pairedMac = try await client.pair(payload: payload, endpoint: endpoint)

        let macID = try server.localIdentity().deviceID
        let t0 = Date(timeIntervalSince1970: 1_730_010_000)
        let entry1ID = UUID()
        let entry2ID = UUID()
        await macStorage.putDictionary(SyncDictionaryEntry(
            id: entry1ID,
            spoken: "parakeet",
            written: "Parakeet TDT",
            updatedAt: t0,
            sourceDeviceID: macID
        ))
        await macStorage.putDictionary(SyncDictionaryEntry(
            id: entry2ID,
            spoken: "convex",
            written: "Convex",
            updatedAt: t0,
            sourceDeviceID: macID
        ))

        // Sync 1: Mac pushes 2 dictionary words to iPhone
        let summary1 = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary1.dictionaryPulled == 2)
        #expect(summary1.dictionaryPushed == 0)

        let phoneEntries = await phoneStorage.allDictionaryEntries()
        #expect(phoneEntries.count == 2)
        let applied = SyncDictionaryApplier.apply(to: "Running parakeet with zero convex cloud.", entries: phoneEntries)
        #expect(applied == "Running Parakeet TDT with zero Convex cloud.")

        // Sync 2: Mac updates entry1 and tombstones entry2 -> iPhone converges cleanly
        let t1 = t0.addingTimeInterval(60)
        await macStorage.putDictionary(SyncDictionaryEntry(
            id: entry1ID,
            spoken: "parakeet",
            written: "Parakeet v3",
            updatedAt: t1,
            sourceDeviceID: macID
        ))
        await macStorage.putDictionary(SyncDictionaryEntry(
            id: entry2ID,
            spoken: "convex",
            written: "Convex",
            updatedAt: t1,
            deletedAt: t1,
            sourceDeviceID: macID
        ))

        let summary2 = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary2.dictionaryPulled == 2)
        #expect(summary2.dictionaryPushed == 0)

        let updatedPhoneEntries = await phoneStorage.allDictionaryEntries()
        let applied2 = SyncDictionaryApplier.apply(to: "parakeet and convex", entries: updatedPhoneEntries)
        #expect(applied2 == "Parakeet v3 and convex")

        // Sync 3: No-op when converged
        let summary3 = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary3.dictionaryPulled == 0)
        #expect(summary3.dictionaryPushed == 0)
    }
}

private actor DictionaryTestStorageAdapter: LocalSyncStorageAdapter {
    private var dictionaryByID: [UUID: SyncDictionaryEntry] = [:]

    func putDictionary(_ entry: SyncDictionaryEntry) {
        dictionaryByID[entry.id] = entry
    }

    func allDictionaryEntries() -> [SyncDictionaryEntry] {
        Array(dictionaryByID.values)
    }

    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        SyncManifest(deviceID: deviceID, deviceName: deviceName, entries: [])
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] { [] }
    func upsertSyncRecords(_ records: [SyncMeetingRecord]) async throws {}
    func audioFileURL(forMeetingID id: UUID) async throws -> URL? { nil }
    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    func finalizeReceivedAudio(forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String, byteCount: Int64) async throws {}

    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry] {
        dictionaryByID.values.map(\.manifestEntry)
    }

    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry] {
        ids.compactMap { dictionaryByID[$0] }
    }

    func upsertSyncDictionaryEntries(_ entries: [SyncDictionaryEntry]) async throws {
        for entry in entries {
            dictionaryByID[entry.id] = entry
        }
    }
}
