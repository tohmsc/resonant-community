import Foundation
import Network
import Testing
@testable import ResonantSync

@Suite("LocalSyncLoopback")
struct LocalSyncLoopbackTests {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sync-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("End-to-end QR pairing, unpaired rejection, two-way sync, edits, tombstones, and multi-chunk M4A transfer")
    func endToEndQRPairingTwoWaySyncEditsTombstonesAndChunkedAudio() async throws {
        let macDir = try makeTempDirectory()
        let phoneDir = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: macDir)
            try? FileManager.default.removeItem(at: phoneDir)
        }

        let macStorage = TestMeetingStorageAdapter(rootDirectory: macDir)
        let phoneStorage = TestMeetingStorageAdapter(rootDirectory: phoneDir)

        let macIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let rogueIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())

        let server = LocalSyncServer(
            identityStore: macIdentityStore,
            storage: macStorage,
            defaultDeviceName: "Test MacBook Pro",
            port: 0,
            advertiseBonjour: false
        )
        let port = try await server.start()
        defer { server.stop() }
        #expect(port > 0)

        let endpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: port)
        let phoneClient = LocalSyncClient(identityStore: phoneIdentityStore, defaultDeviceName: "Test iPhone")
        let rogueClient = LocalSyncClient(identityStore: rogueIdentityStore, defaultDeviceName: "Rogue Phone")

        // 1. Unpaired peer MUST be rejected before pairing
        let macIdentity = try server.localIdentity()
        let fakePeerRecord = PairedPeerRecord(
            deviceID: macIdentity.deviceID,
            deviceName: macIdentity.deviceName,
            signingPublicKeyBase64: macIdentity.signingPublicKeyBase64,
            serviceName: nil,
            lastKnownHost: "127.0.0.1",
            lastKnownPort: port
        )
        // Exercise server-side rejection even when the caller locally trusts the Mac.
        try rogueIdentityStore.savePairedPeer(fakePeerRecord)
        await #expect(throws: Error.self) {
            _ = try await rogueClient.sync(with: fakePeerRecord, endpoint: endpoint, storage: phoneStorage)
        }

        // 2. QR Pairing flow
        let pairingPayload = try server.startPairingSession(ttl: 120, directHost: "127.0.0.1")
        let scannedPayload = try SyncPairingPayload.parse(pairingPayload.toURIString())
        let pairedMac = try await phoneClient.pair(payload: scannedPayload, endpoint: endpoint)
        #expect(pairedMac.deviceID == macIdentity.deviceID)
        #expect(macIdentityStore.pairedPeers().count == 1)
        #expect(phoneIdentityStore.pairedPeers().count == 1)

        // One-time pairing token must be invalidated after successful pairing
        await #expect(throws: Error.self) {
            _ = try await rogueClient.pair(payload: scannedPayload, endpoint: endpoint)
        }

        // 3. Seed Mac meeting (transcript + summary) and iPhone meeting (700 KiB multi-chunk M4A needing transcription)
        let macMeetingID = UUID()
        let phoneMeetingID = UUID()
        let phoneDeviceID = try phoneIdentityStore.loadOrCreateIdentity(defaultDeviceName: "Test iPhone").deviceID
        let t0 = Date(timeIntervalSince1970: 1_730_000_000)

        let macRecord = SyncMeetingRecord(
            id: macMeetingID,
            title: "Design Review on Mac",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(1800),
            durationSeconds: 1800,
            wordCount: 420,
            detectedApp: "Zoom",
            recordingOrigin: "automatic",
            userNotes: "Initial Mac notes",
            summary: "Agreed on offline P2P sync architecture.",
            enhancedNotes: "## Decisions\n- Zero cloud, Curve25519 + ChaChaPoly.",
            transcriptMarkdown: "# Design Review on Mac\n\n[00:00] **You:** Let's keep everything local.",
            speakerAliases: ["participant:SPEAKER_0": "Alex"],
            needsTranscription: false,
            syncUpdatedAt: t0,
            sourceDeviceID: macIdentity.deviceID
        )
        await macStorage.put(record: macRecord)

        // Generate 700 KiB deterministic binary payload (~3 chunks of 256 KiB) to verify multi-chunk transfer & SHA-256
        var bigAudio = Data(count: 700 * 1024)
        for i in 0..<bigAudio.count {
            bigAudio[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        let bigAudioSHA = SyncMeetingRecord.sha256Hex(of: bigAudio)
        try await phoneStorage.putAudio(data: bigAudio, forMeetingID: phoneMeetingID, fileName: "\(phoneMeetingID.uuidString).m4a")

        let phoneRecord = SyncMeetingRecord(
            id: phoneMeetingID,
            title: "In-Person Coffee Chat",
            startedAt: t0.addingTimeInterval(3600),
            endedAt: t0.addingTimeInterval(4200),
            durationSeconds: 600,
            wordCount: 0,
            recordingOrigin: "room",
            userNotes: "Captured on iPhone in Room Mode",
            audioFileName: "\(phoneMeetingID.uuidString).m4a",
            audioByteCount: Int64(bigAudio.count),
            audioSHA256: bigAudioSHA,
            needsTranscription: true,
            syncUpdatedAt: t0.addingTimeInterval(4200),
            sourceDeviceID: phoneDeviceID
        )
        await phoneStorage.put(record: phoneRecord)

        // 4. First two-way sync
        let summary1 = try await phoneClient.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary1.recordsPulled == 1)
        #expect(summary1.recordsPushed == 1)
        #expect(summary1.audioFilesPushed == 1)
        #expect(summary1.audioFilesPulled == 0)
        #expect(summary1.bytesTransferred == Int64(bigAudio.count))

        // Verify Mac received the iPhone meeting AND exact byte-for-byte audio
        let macReceivedPhoneMeeting = await macStorage.record(id: phoneMeetingID)
        #expect(macReceivedPhoneMeeting?.title == "In-Person Coffee Chat")
        #expect(macReceivedPhoneMeeting?.needsTranscription == true)
        let macAudioURL = try #require(try await macStorage.audioFileURL(forMeetingID: phoneMeetingID))
        let macAudioData = try Data(contentsOf: macAudioURL)
        #expect(macAudioData == bigAudio)

        // Verify iPhone received the Mac meeting
        let phoneReceivedMacMeeting = await phoneStorage.record(id: macMeetingID)
        #expect(phoneReceivedMacMeeting?.title == "Design Review on Mac")
        #expect(phoneReceivedMacMeeting?.transcriptMarkdown == macRecord.transcriptMarkdown)

        // 5. Mac transcribes iPhone meeting + iPhone edits notes on Mac meeting (two-way convergence)
        let t1 = t0.addingTimeInterval(5000)
        var transcribedOnMac = try #require(macReceivedPhoneMeeting)
        transcribedOnMac.needsTranscription = false
        transcribedOnMac.wordCount = 315
        transcribedOnMac.transcriptMarkdown = "# In-Person Coffee Chat\n\n[00:01] **Speaker 1:** Great catching up!"
        transcribedOnMac.summary = "Follow up on prototype launch next Tuesday."
        transcribedOnMac.syncUpdatedAt = t1
        transcribedOnMac.sourceDeviceID = macIdentity.deviceID
        await macStorage.put(record: transcribedOnMac)

        var editedOnPhone = try #require(phoneReceivedMacMeeting)
        editedOnPhone.userNotes = "Initial Mac notes\n+ Added on iPhone on the train"
        editedOnPhone.syncUpdatedAt = t1.addingTimeInterval(10)
        editedOnPhone.sourceDeviceID = phoneDeviceID
        await phoneStorage.put(record: editedOnPhone)

        let summary2 = try await phoneClient.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary2.recordsPulled == 1)
        #expect(summary2.recordsPushed == 1)
        #expect(summary2.audioFilesPushed == 0)
        #expect(summary2.audioFilesPulled == 0)

        let phoneAfterTranscribe = await phoneStorage.record(id: phoneMeetingID)
        #expect(phoneAfterTranscribe?.needsTranscription == false)
        #expect(phoneAfterTranscribe?.summary == "Follow up on prototype launch next Tuesday.")
        #expect(phoneAfterTranscribe?.transcriptMarkdown == transcribedOnMac.transcriptMarkdown)

        let macAfterPhoneEdit = await macStorage.record(id: macMeetingID)
        #expect(macAfterPhoneEdit?.userNotes == "Initial Mac notes\n+ Added on iPhone on the train")

        // 6. Tombstone deletion propagation from iPhone -> Mac
        let t2 = t1.addingTimeInterval(100)
        var deletedOnPhone = try #require(phoneAfterTranscribe)
        deletedOnPhone.syncDeletedAt = t2
        deletedOnPhone.syncUpdatedAt = t2
        deletedOnPhone.sourceDeviceID = phoneDeviceID
        await phoneStorage.put(record: deletedOnPhone)

        let summary3 = try await phoneClient.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary3.recordsPushed == 1)
        #expect(summary3.recordsPulled == 0)

        let macDeletedRecord = await macStorage.record(id: phoneMeetingID)
        #expect(macDeletedRecord?.syncDeletedAt != nil)

        // 7. Subsequent sync with no changes should be a complete no-op
        let summary4 = try await phoneClient.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(summary4.recordsPushed == 0)
        #expect(summary4.recordsPulled == 0)
        #expect(summary4.audioFilesPushed == 0)
        #expect(summary4.audioFilesPulled == 0)

        // A retained peer record cannot authorize a session after the local pin is revoked.
        await #expect(throws: SyncCryptoError.peerNotPaired) {
            _ = try await phoneClient.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage) { state in
                if case .diffing = state {
                    try? phoneIdentityStore.removePairedPeer(deviceID: pairedMac.deviceID)
                }
            }
        }
        #expect(phoneIdentityStore.pairedPeer(deviceID: pairedMac.deviceID) == nil)
    }

    @Test("Byte-budgeted paging transfers multi-page meetings and dictionary entries cleanly")
    func byteBudgetedPagingLoopback() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sync-paging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let macIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = TestMeetingStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("mac", isDirectory: true))
        let phoneStorage = TestMeetingStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("phone", isDirectory: true))

        // Configure a deliberately tight 3 KiB response batch budget on both server & client
        // so 6 meetings (~2 KiB each) and 30 dictionary entries require multiple round-trip pages.
        let server = LocalSyncServer(
            identityStore: macIdentityStore,
            storage: macStorage,
            defaultDeviceName: "Mac Paging",
            port: 0,
            advertiseBonjour: false,
            maxResponseBatchBytes: 3072
        )
        let port = try await server.start()
        defer { server.stop() }

        let endpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: port)
        let payload = try server.startPairingSession(ttl: 60, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentityStore, defaultDeviceName: "iPhone Paging")
        let pairedMac = try await client.pair(payload: payload, endpoint: endpoint)

        let now = Date(timeIntervalSince1970: 1_740_000_000)
        for idx in 0..<6 {
            await macStorage.put(record: SyncMeetingRecord(
                id: UUID(),
                title: "Mac Meeting \(idx)",
                startedAt: now.addingTimeInterval(Double(idx * 60)),
                transcriptMarkdown: String(repeating: "Mac transcript line \(idx). ", count: 70),
                syncUpdatedAt: now,
                sourceDeviceID: "mac-paging"
            ))
            await phoneStorage.put(record: SyncMeetingRecord(
                id: UUID(),
                title: "Phone Meeting \(idx)",
                startedAt: now.addingTimeInterval(Double(idx * 60)),
                transcriptMarkdown: String(repeating: "Phone transcript line \(idx). ", count: 70),
                syncUpdatedAt: now,
                sourceDeviceID: "phone-paging"
            ))
        }
        for idx in 0..<30 {
            await macStorage.putDictionary(SyncDictionaryEntry(
                id: UUID(),
                spoken: "spoken-mac-\(idx)-\(String(repeating: "x", count: 40))",
                written: "WrittenMac\(idx)",
                updatedAt: now,
                sourceDeviceID: "mac-paging"
            ))
            await phoneStorage.putDictionary(SyncDictionaryEntry(
                id: UUID(),
                spoken: "spoken-phone-\(idx)-\(String(repeating: "y", count: 40))",
                written: "WrittenPhone\(idx)",
                updatedAt: now,
                sourceDeviceID: "phone-paging"
            ))
        }

        let summary = try await client.sync(
            with: pairedMac,
            endpoint: endpoint,
            storage: phoneStorage,
            maxBatchBytes: 3072
        )
        #expect(summary.recordsPulled == 6)
        #expect(summary.recordsPushed == 6)
        #expect(summary.dictionaryPulled == 30)
        #expect(summary.dictionaryPushed == 30)
        #expect(await macStorage.recordCount() == 12)
        #expect(await phoneStorage.recordCount() == 12)
        #expect(await macStorage.dictionaryCount() == 60)
        #expect(await phoneStorage.dictionaryCount() == 60)

        // Both directions exceed the 16 MiB encrypted frame limit. Include escaped
        // text and multibyte characters that span chunk boundaries in the encoded JSON.
        let largeText = String(repeating: "記録 \"line\"\n", count: 1_500_000)
        let fromMac = SyncMeetingRecord(id: UUID(), startedAt: now, transcriptMarkdown: largeText,
                                        syncUpdatedAt: now, sourceDeviceID: "mac-paging")
        let fromPhone = SyncMeetingRecord(id: UUID(), startedAt: now, userNotes: largeText,
                                          syncUpdatedAt: now, sourceDeviceID: "phone-paging")
        await macStorage.put(record: fromMac)
        await phoneStorage.put(record: fromPhone)
        let largeWord = SyncDictionaryEntry(id: UUID(), spoken: "example", written: largeText,
                                            updatedAt: now, sourceDeviceID: "mac-paging")
        let largePhoneWord = SyncDictionaryEntry(id: UUID(), spoken: "second example", written: largeText,
                                                 updatedAt: now, sourceDeviceID: "phone-paging")
        await macStorage.putDictionary(largeWord)
        await phoneStorage.putDictionary(largePhoneWord)
        let streamed = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        let macWords = try await macStorage.fetchSyncDictionaryEntries(ids: [largePhoneWord.id])
        let phoneWords = try await phoneStorage.fetchSyncDictionaryEntries(ids: [largeWord.id])
        #expect(macWords == [largePhoneWord])
        #expect(phoneWords == [largeWord])
        #expect(streamed.recordsPulled == 1)
        #expect(streamed.recordsPushed == 1)
        let downloaded = await phoneStorage.record(id: fromMac.id)
        let uploaded = await macStorage.record(id: fromPhone.id)
        #expect(downloaded == fromMac)
        #expect(uploaded == fromPhone)
        let converged = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(converged.recordsPulled == 0)
        #expect(converged.recordsPushed == 0)
    }

    @Test("LocalSyncServer.stopAndDrain awaits in-flight adapter writes before returning")
    func serverStopAndDrainAwaitsInFlightAdapterWrite() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sync-drain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let macIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let slowMacStorage = SlowUpsertStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("mac", isDirectory: true))
        let phoneStorage = TestMeetingStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("phone", isDirectory: true))

        let server = LocalSyncServer(
            identityStore: macIdentityStore,
            storage: slowMacStorage,
            defaultDeviceName: "Mac Drain",
            port: 0,
            advertiseBonjour: false
        )
        let port = try await server.start()
        let endpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: port)
        let payload = try server.startPairingSession(ttl: 60, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentityStore, defaultDeviceName: "iPhone Drain")
        let pairedMac = try await client.pair(payload: payload, endpoint: endpoint)

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        await phoneStorage.put(record: SyncMeetingRecord(
            id: UUID(),
            title: "In-flight meeting",
            startedAt: now,
            syncUpdatedAt: now,
            sourceDeviceID: "phone-drain"
        ))

        let clientTask = Task {
            try? await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        }

        // Wait until the server enters `upsertSyncRecords` (simulating an active DB write)
        await slowMacStorage.waitUntilUpsertEntered()
        #expect(await slowMacStorage.didCompleteUpsert == false)

        // stopAndDrain() MUST wait until the in-flight upsert completes before returning
        await server.stopAndDrain()
        #expect(await slowMacStorage.didCompleteUpsert == true)
        #expect(server.isRunning == false)

        clientTask.cancel()
        _ = await clientTask.value
    }

    @Test("Equal-version mismatched audio digests converge in one sync and stop transferring")
    func equalVersionAudioRepairConvergesInOneSync() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sync-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let macIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let phoneIdentityStore = SyncIdentityStore(storage: InMemorySyncSecretStorage())
        let macStorage = TestMeetingStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("mac", isDirectory: true))
        let phoneStorage = TestMeetingStorageAdapter(rootDirectory: tempRoot.appendingPathComponent("phone", isDirectory: true))

        let server = LocalSyncServer(
            identityStore: macIdentityStore,
            storage: macStorage,
            defaultDeviceName: "Mac Repair",
            port: 0,
            advertiseBonjour: false
        )
        let port = try await server.start()
        defer { server.stop() }

        let endpoint = try LocalSyncClient.directEndpoint(host: "127.0.0.1", port: port)
        let payload = try server.startPairingSession(ttl: 60, directHost: "127.0.0.1")
        let client = LocalSyncClient(identityStore: phoneIdentityStore, defaultDeviceName: "iPhone Repair")
        let pairedMac = try await client.pair(payload: payload, endpoint: endpoint)

        let macDeviceID = try macIdentityStore.loadOrCreateIdentity(defaultDeviceName: "Mac Repair").deviceID
        let meetingID = UUID()
        let revisionDate = Date(timeIntervalSince1970: 1_755_000_000)

        let macAudioBytes = Data("canonical-mac-audio-bytes-v1".utf8)
        let macSHA = SyncMeetingRecord.sha256Hex(of: macAudioBytes)
        let phoneAudioBytes = Data("corrupted-phone-audio-bytes".utf8)
        let phoneSHA = SyncMeetingRecord.sha256Hex(of: phoneAudioBytes)
        #expect(macSHA != phoneSHA)

        // Both peers have the EXACT same (syncUpdatedAt, sourceDeviceID == macDeviceID),
        // but mismatched non-empty audio digests.
        await macStorage.put(record: SyncMeetingRecord(
            id: meetingID,
            title: "Repair Test Meeting",
            startedAt: revisionDate,
            audioFileName: "\(meetingID.uuidString).m4a",
            // Older manifests can omit the size. The stream still declares and verifies it.
            audioByteCount: nil,
            audioSHA256: macSHA,
            syncUpdatedAt: revisionDate,
            sourceDeviceID: macDeviceID
        ))
        try await macStorage.putAudio(data: macAudioBytes, forMeetingID: meetingID, fileName: "\(meetingID.uuidString).m4a")

        await phoneStorage.put(record: SyncMeetingRecord(
            id: meetingID,
            title: "Repair Test Meeting",
            startedAt: revisionDate,
            audioFileName: "\(meetingID.uuidString).m4a",
            audioByteCount: Int64(phoneAudioBytes.count),
            audioSHA256: phoneSHA,
            syncUpdatedAt: revisionDate,
            sourceDeviceID: macDeviceID
        ))
        try await phoneStorage.putAudio(data: phoneAudioBytes, forMeetingID: meetingID, fileName: "\(meetingID.uuidString).m4a")

        // First sync: phone pulls Mac's authoritative audio via SyncAudioTransferRevision and converges.
        let repairSummary = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(repairSummary.audioFilesPulled == 1)
        #expect(repairSummary.audioFilesPushed == 0)

        let repairedPhoneRecord = try #require(await phoneStorage.record(id: meetingID))
        #expect(repairedPhoneRecord.audioSHA256 == macSHA)
        let repairedPhoneAudioURL = try #require(try await phoneStorage.audioFileURL(forMeetingID: meetingID))
        #expect(try Data(contentsOf: repairedPhoneAudioURL) == macAudioBytes)

        // Second sync: converged — zero transfers, no repair loop.
        let followUpSummary = try await client.sync(with: pairedMac, endpoint: endpoint, storage: phoneStorage)
        #expect(followUpSummary.recordsPulled == 0)
        #expect(followUpSummary.recordsPushed == 0)
        #expect(followUpSummary.audioFilesPulled == 0)
        #expect(followUpSummary.audioFilesPushed == 0)
    }
}

// MARK: - Test Storage Adapters

private actor SlowUpsertStorageAdapter: LocalSyncStorageAdapter {
    private let rootDirectory: URL
    private var records: [UUID: SyncMeetingRecord] = [:]
    private var upsertEnteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private(set) var didCompleteUpsert = false

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    func waitUntilUpsertEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            upsertEnteredWaiters.append(continuation)
        }
    }

    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        SyncManifest(deviceID: deviceID, deviceName: deviceName, entries: records.values.map(\.manifestEntry))
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] {
        ids.compactMap { records[$0] }
    }

    func upsertSyncRecords(_ incoming: [SyncMeetingRecord]) async throws {
        entered = true
        let waiters = upsertEnteredWaiters
        upsertEnteredWaiters.removeAll()
        for w in waiters { w.resume() }

        // Simulate a non-cancellable storage commit (e.g., SwiftData save) taking ~200ms.
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline {
            await Task.yield()
        }
        for record in incoming {
            records[record.id] = record
        }
        didCompleteUpsert = true
    }

    func audioFileURL(forMeetingID id: UUID) async throws -> URL? { nil }
    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        rootDirectory.appendingPathComponent("\(id.uuidString).tmp")
    }
    func finalizeReceivedAudio(forMeetingID id: UUID, tempURL: URL, fileName: String, expectedSHA256: String, byteCount: Int64) async throws {}
}

private actor TestMeetingStorageAdapter: LocalSyncStorageAdapter {
    private let rootDirectory: URL
    private var records: [UUID: SyncMeetingRecord] = [:]
    private var dictionaryEntries: [UUID: SyncDictionaryEntry] = [:]
    private var audioURLs: [UUID: URL] = [:]

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    func put(record: SyncMeetingRecord) {
        records[record.id] = record
    }

    func record(id: UUID) -> SyncMeetingRecord? {
        records[id]
    }

    func recordCount() -> Int {
        records.count
    }

    func putDictionary(_ entry: SyncDictionaryEntry) {
        dictionaryEntries[entry.id] = entry
    }

    func dictionaryCount() -> Int {
        dictionaryEntries.count
    }

    func putAudio(data: Data, forMeetingID id: UUID, fileName: String) throws {
        let dir = rootDirectory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(fileName)
        try data.write(to: dest, options: .atomic)
        audioURLs[id] = dest
    }

    func fetchSyncManifest(deviceID: String, deviceName: String) async throws -> SyncManifest {
        SyncManifest(
            deviceID: deviceID,
            deviceName: deviceName,
            entries: records.values.map(\.manifestEntry)
        )
    }

    func fetchSyncRecords(ids: [UUID]) async throws -> [SyncMeetingRecord] {
        ids.compactMap { records[$0] }
    }

    func upsertSyncRecords(_ incoming: [SyncMeetingRecord]) async throws {
        for record in incoming {
            records[record.id] = record
        }
    }

    func audioFileURL(forMeetingID id: UUID) async throws -> URL? {
        audioURLs[id]
    }

    func prepareAudioWriteURL(forMeetingID id: UUID, fileName: String) async throws -> URL {
        let staging = rootDirectory.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).tmp")
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID,
        tempURL: URL,
        fileName: String,
        expectedSHA256: String,
        byteCount: Int64
    ) async throws {
        try await installAudio(id: id, tempURL: tempURL, fileName: fileName, expectedSHA256: expectedSHA256, byteCount: byteCount, revision: nil)
    }

    func finalizeReceivedAudio(
        forMeetingID id: UUID,
        tempURL: URL,
        fileName: String,
        expectedSHA256: String,
        byteCount: Int64,
        revision: SyncAudioTransferRevision
    ) async throws {
        try await installAudio(id: id, tempURL: tempURL, fileName: fileName, expectedSHA256: expectedSHA256, byteCount: byteCount, revision: revision)
    }

    private func installAudio(
        id: UUID,
        tempURL: URL,
        fileName: String,
        expectedSHA256: String,
        byteCount: Int64,
        revision: SyncAudioTransferRevision?
    ) throws {
        if let revision, let existing = records[id] {
            guard revision.matches(
                live: existing.manifestEntry,
                expectedSHA256: existing.audioSHA256,
                receivedSHA256: expectedSHA256
            ) else {
                throw SyncTransferError.protocolViolation("Audio revision mismatch during install.")
            }
        }
        let dir = rootDirectory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        let dest = dir.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: tempURL, to: dest)
        audioURLs[id] = dest
        if var existing = records[id] {
            existing.audioFileName = safeName
            existing.audioByteCount = byteCount
            existing.audioSHA256 = expectedSHA256
            records[id] = existing
        }
    }

    func fetchSyncDictionaryManifestEntries(deviceID: String) async throws -> [SyncDictionaryManifestEntry] {
        dictionaryEntries.values.map(\.manifestEntry)
    }

    func fetchSyncDictionaryEntries(ids: [UUID]) async throws -> [SyncDictionaryEntry] {
        ids.compactMap { dictionaryEntries[$0] }
    }

    func upsertSyncDictionaryEntries(_ incoming: [SyncDictionaryEntry]) async throws {
        for entry in incoming {
            dictionaryEntries[entry.id] = entry
        }
    }
}
