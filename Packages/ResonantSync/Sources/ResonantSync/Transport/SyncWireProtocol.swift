import CryptoKit
import Foundation

/// Summary of a completed two-way sync session.
public struct SyncSessionSummary: Codable, Sendable, Equatable {
    public let peerDeviceID: String
    public let peerDeviceName: String
    public let recordsPushed: Int
    public let recordsPulled: Int
    public let audioFilesPushed: Int
    public let audioFilesPulled: Int
    public let dictionaryPushed: Int
    public let dictionaryPulled: Int
    public let bytesTransferred: Int64
    public let completedAt: Date

    public init(
        peerDeviceID: String,
        peerDeviceName: String,
        recordsPushed: Int,
        recordsPulled: Int,
        audioFilesPushed: Int,
        audioFilesPulled: Int,
        dictionaryPushed: Int = 0,
        dictionaryPulled: Int = 0,
        bytesTransferred: Int64,
        completedAt: Date = Date()
    ) {
        self.peerDeviceID = peerDeviceID
        self.peerDeviceName = peerDeviceName
        self.recordsPushed = recordsPushed
        self.recordsPulled = recordsPulled
        self.audioFilesPushed = audioFilesPushed
        self.audioFilesPulled = audioFilesPulled
        self.dictionaryPushed = dictionaryPushed
        self.dictionaryPulled = dictionaryPulled
        self.bytesTransferred = bytesTransferred
        self.completedAt = completedAt
    }
}

/// Live progress reported by `LocalSyncClient`.
public enum SyncProgressState: Sendable, Equatable {
    case idle
    case connecting
    case authenticating
    case diffing
    case transferring(completedItems: Int, totalItems: Int, detail: String)
    case completed(SyncSessionSummary)
    case failed(String)
}

public enum SyncTransferError: LocalizedError, Sendable {
    case protocolViolation(String)
    case remoteError(String)
    case audioChecksumMismatch(expected: String, actual: String)
    case audioByteCountMismatch(expected: Int64, actual: Int64)
    case connectionTimeout
    case connectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .protocolViolation(let detail):
            return "Sync protocol error: \(detail)"
        case .remoteError(let message):
            return message
        case .audioChecksumMismatch(let expected, let actual):
            return "Audio SHA-256 verification failed (expected \(expected.prefix(12)), got \(actual.prefix(12)))."
        case .audioByteCountMismatch(let expected, let actual):
            return "Audio size mismatch (expected \(expected) bytes, got \(actual))."
        case .connectionTimeout:
            return "Timed out connecting to peer."
        case .connectionFailed(let detail):
            return "Connection failed: \(detail)"
        }
    }
}

/// Encrypted post-handshake wire messages.
enum SyncWireMessage: Codable, Sendable {
    case pairConfirm(deviceID: String, deviceName: String, pairingProofBase64: String)
    case pairConfirmed(deviceID: String, deviceName: String, serviceName: String)
    case manifest(SyncManifest)
    case requestRecords(ids: [UUID])
    case records([SyncMeetingRecord])
    case pushRecords([SyncMeetingRecord])
    case streamedRecord(id: UUID, byteCount: Int)
    case streamedDictionaryEntry(id: UUID, byteCount: Int)
    case requestDictionaryEntries(ids: [UUID])
    case dictionaryEntries([SyncDictionaryEntry])
    case pushDictionaryEntries([SyncDictionaryEntry])
    case ack
    case requestAudio(meetingID: UUID)
    case audioStart(meetingID: UUID, fileName: String, byteCount: Int64, sha256: String)
    case audioChunk(meetingID: UUID, chunkIndex: Int, byteCount: Int)
    case audioEnd(meetingID: UUID, sha256: String)
    case audioUnavailable(meetingID: UUID)
    case syncDone(recordsSent: Int, recordsReceived: Int, audioSent: Int, audioReceived: Int, bytesTransferred: Int64)
    case error(message: String)
}

/// Groups records into pages. Large individual meetings are sent by `SyncRecordStream`.
public enum SyncWireBatching {
    public static let defaultTargetBatchBytes = 4 * 1024 * 1024 // 4 MiB per batch frame
    public static let defaultMaxSinglePayloadBytes = 12 * 1024 * 1024 // Upper bound on an inline page budget
    private static let envelopeOverheadBytes = 256

    /// Oversized records occupy a page of their own and are streamed losslessly.
    public static func packRecordsPrefix(
        _ records: [SyncMeetingRecord],
        maxBatchBytes: Int = defaultTargetBatchBytes,
        maxSingleBytes: Int = defaultMaxSinglePayloadBytes
    ) -> [SyncMeetingRecord] {
        guard !records.isEmpty else { return [] }
        let safeCeiling = max(1024, maxSingleBytes)
        let budget = max(1024, min(maxBatchBytes, safeCeiling))
        var result: [SyncMeetingRecord] = []
        var usedBytes = envelopeOverheadBytes

        for record in records {
            let size = encodedSize(record) + 4
            if !result.isEmpty && usedBytes + size > budget {
                break
            }
            result.append(record)
            usedBytes += size
            if usedBytes >= budget {
                break
            }
        }
        return result
    }

    /// Splits `records` into byte-budgeted batches for multi-frame transmission.
    public static func chunkRecords(
        _ records: [SyncMeetingRecord],
        maxBatchBytes: Int = defaultTargetBatchBytes,
        maxSingleBytes: Int = defaultMaxSinglePayloadBytes
    ) -> [[SyncMeetingRecord]] {
        var chunks: [[SyncMeetingRecord]] = []
        var offset = 0
        while offset < records.count {
            let remaining = Array(records[offset...])
            let batch = packRecordsPrefix(
                remaining,
                maxBatchBytes: maxBatchBytes,
                maxSingleBytes: maxSingleBytes
            )
            guard !batch.isEmpty else { break }
            chunks.append(batch)
            offset += batch.count
        }
        return chunks
    }

    /// Packs the longest prefix of dictionary entries staying within `maxBatchBytes`.
    public static func packDictionaryPrefix(
        _ entries: [SyncDictionaryEntry],
        maxBatchBytes: Int = defaultTargetBatchBytes
    ) -> [SyncDictionaryEntry] {
        guard !entries.isEmpty else { return [] }
        let budget = max(1024, min(maxBatchBytes, defaultMaxSinglePayloadBytes))
        var result: [SyncDictionaryEntry] = []
        var usedBytes = envelopeOverheadBytes

        for entry in entries {
            let size = encodedSize(entry) + 4
            if !result.isEmpty && usedBytes + size > budget {
                break
            }
            result.append(entry)
            usedBytes += size
            if usedBytes >= budget {
                break
            }
        }
        return result
    }

    /// Splits dictionary entries into byte-budgeted batches for multi-frame transmission.
    public static func chunkDictionaryEntries(
        _ entries: [SyncDictionaryEntry],
        maxBatchBytes: Int = defaultTargetBatchBytes
    ) -> [[SyncDictionaryEntry]] {
        var chunks: [[SyncDictionaryEntry]] = []
        var offset = 0
        while offset < entries.count {
            let remaining = Array(entries[offset...])
            let batch = packDictionaryPrefix(remaining, maxBatchBytes: maxBatchBytes)
            guard !batch.isEmpty else { break }
            chunks.append(batch)
            offset += batch.count
        }
        return chunks
    }

    private static func encodedSize<T: Encodable>(_ value: T) -> Int {
        (try? SyncJSONCodec.encode(value).count) ?? 4096
    }
}

/// Large records travel as consecutive authenticated binary frames. The receiver exposes
/// a record to storage only after the declared bytes decode to the announced meeting ID.
enum SyncRecordStream {
    private static let chunkSize = 256 * 1024
    private static let maxRecordBytes = 128 * 1024 * 1024

    static func send(_ records: [SyncMeetingRecord], pushing: Bool, over channel: SyncEncryptedChannel) async throws {
        if records.count == 1, let record = records.first,
           try await sendLarge(record, header: SyncWireMessage.streamedRecord, over: channel) { return }
        try await channel.sendJSON(pushing ? SyncWireMessage.pushRecords(records) : .records(records))
    }

    static func send(_ entries: [SyncDictionaryEntry], pushing: Bool, over channel: SyncEncryptedChannel) async throws {
        if entries.count == 1, let entry = entries.first,
           try await sendLarge(entry, header: SyncWireMessage.streamedDictionaryEntry, over: channel) { return }
        try await channel.sendJSON(pushing ? SyncWireMessage.pushDictionaryEntries(entries) : .dictionaryEntries(entries))
    }

    private static func sendLarge<T: Encodable & Identifiable>(
        _ record: T, header: (UUID, Int) -> SyncWireMessage, over channel: SyncEncryptedChannel
    ) async throws -> Bool where T.ID == UUID {
        let bytes = try SyncJSONCodec.encode(record)
        guard bytes.count <= maxRecordBytes else {
            let message = "Record \(record.id) exceeds the 128 MiB encoded record limit."
            try await channel.sendJSON(SyncWireMessage.error(message: message))
            throw SyncTransferError.protocolViolation(message)
        }
        guard bytes.count > SyncWireBatching.defaultTargetBatchBytes else { return false }
        try await channel.sendJSON(header(record.id, bytes.count))
        for start in stride(from: 0, to: bytes.count, by: chunkSize) {
            let end = min(start + chunkSize, bytes.count)
            try await channel.send(bytes.subdata(in: start..<end))
        }
        return true
    }

    static func receive(id: UUID, byteCount: Int, over channel: SyncEncryptedChannel) async throws -> SyncMeetingRecord {
        try await receive(SyncMeetingRecord.self, id: id, byteCount: byteCount, over: channel)
    }

    static func receive<T: Decodable & Identifiable>(_ type: T.Type, id: UUID, byteCount: Int, over channel: SyncEncryptedChannel) async throws -> T where T.ID == UUID {
        guard byteCount > 0, byteCount <= maxRecordBytes else {
            throw SyncTransferError.protocolViolation("Invalid encoded meeting size.")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var remaining = byteCount
        while remaining > 0 {
            let bytes = try await channel.receive()
            guard bytes.count == min(remaining, chunkSize) else {
                throw SyncTransferError.protocolViolation("Incomplete meeting record chunk.")
            }
            try handle.write(contentsOf: bytes)
            remaining -= bytes.count
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let record = try SyncJSONCodec.decode(T.self, from: bytes)
        guard record.id == id else {
            throw SyncTransferError.protocolViolation("Mismatched streamed meeting ID.")
        }
        return record
    }
}

/// Shared chunked audio streaming helpers used identically by `LocalSyncServer` and `LocalSyncClient`.
enum SyncAudioStreamIO {
    static let chunkSize = 256 * 1024 // 256 KiB per encrypted frame
    static let maxChunkSize = 1024 * 1024 // 1 MiB hard cap per received audio chunk
    static let maxAudioByteCount: Int64 = 2 * 1024 * 1024 * 1024 // 2 GiB cap per audio file

    static func sendAudioFile(
        meetingID: UUID,
        fileURL: URL,
        over channel: SyncEncryptedChannel
    ) async throws -> Int64 {
        let (sha256, byteCount) = try SyncMeetingRecord.sha256Hex(fileAt: fileURL)
        guard byteCount >= 0, byteCount <= maxAudioByteCount else {
            throw SyncTransferError.protocolViolation("Audio file exceeds transfer size limit.")
        }
        let fileName = fileURL.lastPathComponent.isEmpty ? "\(meetingID.uuidString).m4a" : fileURL.lastPathComponent

        try await channel.sendJSON(SyncWireMessage.audioStart(
            meetingID: meetingID,
            fileName: fileName,
            byteCount: byteCount,
            sha256: sha256
        ))

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var chunkIndex = 0
        var totalSent: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                break
            }
            try await channel.sendJSON(SyncWireMessage.audioChunk(
                meetingID: meetingID,
                chunkIndex: chunkIndex,
                byteCount: chunk.count
            ))
            try await channel.send(chunk)
            totalSent += Int64(chunk.count)
            chunkIndex += 1
        }

        try await channel.sendJSON(SyncWireMessage.audioEnd(meetingID: meetingID, sha256: sha256))
        return totalSent
    }

    /// Receives an audio stream after `.audioStart` has already been read.
    /// Enforces byte bounds BEFORE writing chunks to disk, verifies SHA-256 and byte count,
    /// and invokes `storage.finalizeReceivedAudio(...)`.
    static func receiveAudioStream(
        meetingID: UUID,
        fileName: String,
        expectedByteCount: Int64,
        expectedSHA256: String,
        revision: SyncAudioTransferRevision,
        over channel: SyncEncryptedChannel,
        storage: any LocalSyncStorageAdapter
    ) async throws -> Int64 {
        guard expectedByteCount >= 0, expectedByteCount <= maxAudioByteCount else {
            throw SyncTransferError.protocolViolation("Invalid declared audio byte count (\(expectedByteCount)).")
        }

        guard revision.sender.audioSHA256?.lowercased() == expectedSHA256.lowercased(),
              revision.sender.audioByteCount == nil || revision.sender.audioByteCount == expectedByteCount else {
            throw SyncTransferError.protocolViolation("Audio changed since manifest exchange.")
        }

        let tempURL = try await storage.prepareAudioWriteURL(forMeetingID: meetingID, fileName: fileName)
        let parentDir = tempURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)

        var didFinalize = false
        defer {
            if !didFinalize {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let handle = try FileHandle(forWritingTo: tempURL)
        var hasher = SHA256()
        var totalReceived: Int64 = 0
        var expectedIndex = 0

        do {
            while true {
                try Task.checkCancellation()
                let message = try await channel.receiveJSON(SyncWireMessage.self)
                switch message {
                case let .audioChunk(chunkMeetingID, chunkIndex, declaredLength):
                    guard chunkMeetingID == meetingID, chunkIndex == expectedIndex else {
                        throw SyncTransferError.protocolViolation("Out-of-order audio chunk for \(meetingID).")
                    }
                    guard declaredLength > 0, declaredLength <= maxChunkSize else {
                        throw SyncTransferError.protocolViolation("Invalid audio chunk size (\(declaredLength)).")
                    }
                    guard totalReceived + Int64(declaredLength) <= expectedByteCount else {
                        throw SyncTransferError.audioByteCountMismatch(
                            expected: expectedByteCount,
                            actual: totalReceived + Int64(declaredLength)
                        )
                    }
                    let chunkData = try await channel.receive()
                    guard chunkData.count == declaredLength else {
                        throw SyncTransferError.protocolViolation("Audio chunk length mismatch.")
                    }
                    try handle.write(contentsOf: chunkData)
                    hasher.update(data: chunkData)
                    totalReceived += Int64(chunkData.count)
                    expectedIndex += 1

                case let .audioEnd(endMeetingID, endSHA):
                    guard endMeetingID == meetingID else {
                        throw SyncTransferError.protocolViolation("Mismatched audioEnd meeting ID.")
                    }
                    try handle.close()
                    let actualSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                    guard totalReceived == expectedByteCount else {
                        throw SyncTransferError.audioByteCountMismatch(expected: expectedByteCount, actual: totalReceived)
                    }
                    guard actualSHA.lowercased() == expectedSHA256.lowercased(),
                          actualSHA.lowercased() == endSHA.lowercased() else {
                        throw SyncTransferError.audioChecksumMismatch(expected: expectedSHA256, actual: actualSHA)
                    }
                    try await storage.finalizeReceivedAudio(
                        forMeetingID: meetingID,
                        tempURL: tempURL,
                        fileName: fileName,
                        expectedSHA256: actualSHA,
                        byteCount: totalReceived,
                        revision: revision
                    )
                    didFinalize = true
                    return totalReceived

                case let .error(msg):
                    try? handle.close()
                    throw SyncTransferError.remoteError(msg)

                default:
                    try? handle.close()
                    throw SyncTransferError.protocolViolation("Unexpected message during audio stream.")
                }
            }
        } catch {
            try? handle.close()
            throw error
        }
    }
}
