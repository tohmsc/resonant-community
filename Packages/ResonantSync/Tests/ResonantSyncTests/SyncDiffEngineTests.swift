import Foundation
import Testing
@testable import ResonantSync

@Suite("SyncDiffEngine")
struct SyncDiffEngineTests {

    @Test("Disjoint records produce pull and push plans")
    func disjointRecordsProducePullAndPushPlans() {
        let macOnlyID = UUID()
        let phoneOnlyID = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let phoneManifest = SyncManifest(
            deviceID: "phone-1",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(
                    id: phoneOnlyID,
                    syncUpdatedAt: now,
                    sourceDeviceID: "phone-1",
                    audioFileName: "\(phoneOnlyID.uuidString).m4a",
                    audioByteCount: 4096,
                    audioSHA256: "aaaa",
                    needsTranscription: true
                ),
            ]
        )
        let macManifest = SyncManifest(
            deviceID: "mac-1",
            deviceName: "MacBook Pro",
            entries: [
                SyncManifestEntry(
                    id: macOnlyID,
                    syncUpdatedAt: now,
                    sourceDeviceID: "mac-1",
                    audioFileName: "\(macOnlyID.uuidString).m4a",
                    audioByteCount: 8192,
                    audioSHA256: "bbbb",
                    needsTranscription: false
                ),
            ]
        )

        let plan = SyncDiffEngine.computePlan(local: phoneManifest, remote: macManifest)
        #expect(plan.recordIDsToPush == [phoneOnlyID])
        #expect(plan.audioIDsToPush == [phoneOnlyID])
        #expect(plan.recordIDsToPull == [macOnlyID])
        #expect(plan.audioIDsToPull == [macOnlyID])
    }

    @Test("Last-write-wins conflict resolution and deterministic deviceID tie-break")
    func lastWriteWinsAndTieBreakBySourceDeviceID() {
        let newerLocalID = UUID()
        let newerRemoteID = UUID()
        let tieID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        let local = SyncManifest(
            deviceID: "device-b",
            deviceName: "Local",
            entries: [
                SyncManifestEntry(id: newerLocalID, syncUpdatedAt: t2, sourceDeviceID: "device-b", audioSHA256: "same"),
                SyncManifestEntry(id: newerRemoteID, syncUpdatedAt: t1, sourceDeviceID: "device-b", audioSHA256: "old"),
                SyncManifestEntry(id: tieID, syncUpdatedAt: t2, sourceDeviceID: "device-b"),
            ]
        )
        let remote = SyncManifest(
            deviceID: "device-a",
            deviceName: "Remote",
            entries: [
                SyncManifestEntry(id: newerLocalID, syncUpdatedAt: t1, sourceDeviceID: "device-a", audioSHA256: "same"),
                SyncManifestEntry(id: newerRemoteID, syncUpdatedAt: t2, sourceDeviceID: "device-a", audioSHA256: "new"),
                SyncManifestEntry(id: tieID, syncUpdatedAt: t2, sourceDeviceID: "device-a"),
            ]
        )

        let plan = SyncDiffEngine.computePlan(local: local, remote: remote)
        #expect(Set(plan.recordIDsToPush) == Set([newerLocalID, tieID]))
        #expect(plan.recordIDsToPull == [newerRemoteID])
        #expect(plan.audioIDsToPush.isEmpty)
        #expect(plan.audioIDsToPull == [newerRemoteID])
    }

    @Test("Tombstone propagates deletion and suppresses audio transfer")
    func tombstonePropagatesDeletionAndSuppressesAudioTransfer() {
        let deletedID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_500)

        let phone = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(
                    id: deletedID,
                    syncUpdatedAt: t2,
                    syncDeletedAt: t2,
                    sourceDeviceID: "phone",
                    audioSHA256: "abc123"
                ),
            ]
        )
        let mac = SyncManifest(
            deviceID: "mac",
            deviceName: "Mac",
            entries: [
                SyncManifestEntry(
                    id: deletedID,
                    syncUpdatedAt: t1,
                    syncDeletedAt: nil,
                    sourceDeviceID: "mac",
                    audioSHA256: "abc123"
                ),
            ]
        )

        let plan = SyncDiffEngine.computePlan(local: phone, remote: mac)
        #expect(plan.recordIDsToPush == [deletedID])
        #expect(plan.audioIDsToPush.isEmpty)
        #expect(plan.audioIDsToPull.isEmpty)
    }

    @Test("Equal timestamps reconcile missing audio without re-sending record")
    func equalTimestampReconcilesMissingAudioWithoutRecordTransfer() {
        let meetingID = UUID()
        let t = Date(timeIntervalSince1970: 1_700_001_000)

        let local = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(id: meetingID, syncUpdatedAt: t, sourceDeviceID: "mac", audioSHA256: nil),
            ]
        )
        let remote = SyncManifest(
            deviceID: "mac",
            deviceName: "Mac",
            entries: [
                SyncManifestEntry(id: meetingID, syncUpdatedAt: t, sourceDeviceID: "mac", audioSHA256: "deadbeef"),
            ]
        )

        let plan = SyncDiffEngine.computePlan(local: local, remote: remote)
        #expect(plan.recordIDsToPull.isEmpty)
        #expect(plan.recordIDsToPush.isEmpty)
        #expect(plan.audioIDsToPull == [meetingID])
    }

    @Test("Duplicate IDs in malformed manifests are deduplicated safely without crashing")
    func duplicateIDsInManifestDoNotCrash() {
        let dupID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_500)

        let local = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(id: dupID, syncUpdatedAt: t1, sourceDeviceID: "phone"),
            ]
        )
        let remote = SyncManifest(
            deviceID: "mac",
            deviceName: "Mac",
            entries: [
                SyncManifestEntry(id: dupID, syncUpdatedAt: t1, sourceDeviceID: "mac"),
                SyncManifestEntry(id: dupID, syncUpdatedAt: t2, sourceDeviceID: "mac"),
            ]
        )

        let plan = SyncDiffEngine.computePlan(local: local, remote: remote)
        #expect(plan.recordIDsToPull == [dupID])
    }

    @Test("Intentional audio omission policy prevents re-uploading discarded Mac audio")
    func intentionalAudioOmissionSuppressesAudioReupload() {
        let meetingID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        // Equal metadata version: phone still has its local audio, Mac intentionally omitted audio by policy
        let phoneSame = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(
                    id: meetingID,
                    syncUpdatedAt: t1,
                    sourceDeviceID: "mac",
                    audioFileName: "\(meetingID.uuidString).m4a",
                    audioByteCount: 12_345,
                    audioSHA256: "phone-sha",
                    needsTranscription: false
                ),
            ]
        )
        let macOmitted = SyncManifest(
            deviceID: "mac",
            deviceName: "Mac",
            entries: [
                SyncManifestEntry(
                    id: meetingID,
                    syncUpdatedAt: t1,
                    sourceDeviceID: "mac",
                    audioFileName: nil,
                    audioByteCount: nil,
                    audioSHA256: nil,
                    needsTranscription: false,
                    audioOmittedByPolicy: true
                ),
            ]
        )
        let samePlan = SyncDiffEngine.computePlan(local: phoneSame, remote: macOmitted)
        #expect(samePlan.recordIDsToPush.isEmpty)
        #expect(samePlan.audioIDsToPush.isEmpty)
        #expect(samePlan.audioIDsToPull.isEmpty)

        // Even when phone later edits notes (local wins), Mac's audioOmittedByPolicy prevents re-upload
        let phoneEdited = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(
                    id: meetingID,
                    syncUpdatedAt: t2,
                    sourceDeviceID: "phone",
                    audioFileName: "\(meetingID.uuidString).m4a",
                    audioByteCount: 12_345,
                    audioSHA256: "phone-sha",
                    needsTranscription: false
                ),
            ]
        )
        let editPlan = SyncDiffEngine.computePlan(local: phoneEdited, remote: macOmitted)
        #expect(editPlan.recordIDsToPush == [meetingID])
        #expect(editPlan.audioIDsToPush.isEmpty)
    }

    @Test("Equal-version mismatched non-empty audio hashes resolve deterministically")
    func equalVersionMismatchedAudioHashesResolveDeterministically() {
        let meetingID = UUID()
        let t = Date(timeIntervalSince1970: 1_700_002_000)

        let phone = SyncManifest(
            deviceID: "phone",
            deviceName: "iPhone",
            entries: [
                SyncManifestEntry(
                    id: meetingID,
                    syncUpdatedAt: t,
                    sourceDeviceID: "mac",
                    audioSHA256: "aaaa1111"
                ),
            ]
        )
        let mac = SyncManifest(
            deviceID: "mac",
            deviceName: "Mac",
            entries: [
                SyncManifestEntry(
                    id: meetingID,
                    syncUpdatedAt: t,
                    sourceDeviceID: "mac",
                    audioSHA256: "bbbb2222"
                ),
            ]
        )

        // Mac is the authoring sourceDeviceID for this revision -> phone pulls Mac's audio
        let plan = SyncDiffEngine.computePlan(local: phone, remote: mac)
        #expect(plan.recordIDsToPull.isEmpty)
        #expect(plan.recordIDsToPush.isEmpty)
        #expect(plan.audioIDsToPull == [meetingID])
        #expect(plan.audioIDsToPush.isEmpty)

        // Revision validation authorizes the equal-version repair and rejects stale/unrelated digests.
        let revision = SyncAudioTransferRevision(sender: mac.entries[0], receiver: phone.entries[0])
        #expect(revision.matches(live: phone.entries[0], expectedSHA256: "aaaa1111", receivedSHA256: "bbbb2222") == true)
        #expect(revision.matches(live: phone.entries[0], expectedSHA256: "cccc3333", receivedSHA256: "bbbb2222") == false)
        #expect(revision.matches(live: phone.entries[0], expectedSHA256: "aaaa1111", receivedSHA256: "dddd4444") == false)
    }

    @Test("SyncWireBatching preserves oversized records on their own page")
    func wireBatchingPreservesOversizedRecords() throws {
        let now = Date(timeIntervalSince1970: 1_700_003_000)
        let medium = (0..<5).map { idx in
            SyncMeetingRecord(
                id: UUID(),
                title: "Meeting \(idx)",
                startedAt: now,
                transcriptMarkdown: String(repeating: "word ", count: 500),
                syncUpdatedAt: now,
                sourceDeviceID: "mac"
            )
        }
        // Small 4 KiB budget should split 5 ~2.7 KiB records into multiple batches
        let chunks = SyncWireBatching.chunkRecords(medium, maxBatchBytes: 4096, maxSingleBytes: 16_384)
        #expect(chunks.count >= 3)
        #expect(chunks.flatMap { $0 }.count == medium.count)

        // A single record over the page budget must retain every field for streaming.
        let giant = SyncMeetingRecord(
            id: UUID(),
            title: "Giant Transcript",
            startedAt: now,
            transcriptMarkdown: String(repeating: "A", count: 25_000),
            syncUpdatedAt: now,
            sourceDeviceID: "mac"
        )
        let pages = SyncWireBatching.chunkRecords([giant] + medium, maxBatchBytes: 8192)
        #expect(pages.first == [giant])
        #expect(pages.flatMap { $0 } == [giant] + medium)
    }
}
