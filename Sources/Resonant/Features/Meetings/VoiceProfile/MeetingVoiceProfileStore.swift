@preconcurrency import AVFoundation
import Foundation

struct MeetingVoiceProfileStore {
    static let minimumEnrollmentDuration: TimeInterval = 4
    static let recommendedEnrollmentDuration: TimeInterval = 12
    static let targetSampleRate: Double = 16_000

    let rootURL: URL
    let enrollmentFileName: String
    private let fileManager: FileManager

    init(
        rootURL: URL = MeetingVoiceProfileStore.defaultRootURL(),
        enrollmentFileName: String = "local-user-voice-profile.caf",
        fileManager: FileManager = .default
    ) {
        self.rootURL = rootURL
        self.enrollmentFileName = enrollmentFileName
        self.fileManager = fileManager
    }

    var enrollmentURL: URL {
        let preferred = preferredEnrollmentURL
        if fileManager.fileExists(atPath: preferred.path) {
            return preferred
        }
        let legacy = legacyEnrollmentURL
        if enrollmentFileName == "local-user-voice-profile.caf",
           fileManager.fileExists(atPath: legacy.path) {
            return legacy
        }
        return preferred
    }

    private var preferredEnrollmentURL: URL {
        rootURL.appendingPathComponent(enrollmentFileName, isDirectory: false)
    }

    private var legacyEnrollmentURL: URL {
        rootURL.appendingPathComponent(
            "local-user-voice-profile.m4a",
            isDirectory: false
        )
    }

    var hasEnrollment: Bool {
        fileManager.fileExists(atPath: enrollmentURL.path)
    }

    private struct CachedWeSpeakerEmbedding: Codable {
        let version: Int
        let enrollmentFileName: String
        let fileSize: UInt64
        let modifiedAt: TimeInterval
        let embedding: [Float]
    }

    private static let weSpeakerCacheVersion = 1
    private static let weSpeakerEmbeddingDimension = 256

    @discardableResult
    func saveEnrollment(from sourceURL: URL) throws -> URL {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let destination = preferredEnrollmentURL
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        if enrollmentFileName == "local-user-voice-profile.caf",
           fileManager.fileExists(atPath: legacyEnrollmentURL.path) {
            try fileManager.removeItem(at: legacyEnrollmentURL)
        }
        invalidateCachedWeSpeakerEmbeddings()
        try fileManager.copyItem(at: sourceURL, to: destination)
        return destination
    }

    @discardableResult
    func saveEnrollmentIfAbsent(from sourceURL: URL) throws -> URL? {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let destination = preferredEnrollmentURL
        guard !fileManager.fileExists(atPath: destination.path) else {
            return nil
        }

        do {
            try fileManager.copyItem(at: sourceURL, to: destination)
            invalidateCachedWeSpeakerEmbeddings()
            return destination
        } catch {
            if fileManager.fileExists(atPath: destination.path) {
                return nil
            }
            throw error
        }
    }

    func deleteEnrollment() throws {
        var candidates = Set([preferredEnrollmentURL])
        if enrollmentFileName == "local-user-voice-profile.caf" {
            candidates.insert(legacyEnrollmentURL)
        }
        for candidate in candidates where fileManager.fileExists(atPath: candidate.path) {
            try fileManager.removeItem(at: candidate)
        }
        invalidateCachedWeSpeakerEmbeddings()
    }

    func cachedWeSpeakerEmbedding() -> [Float]? {
        let url = enrollmentURL
        guard let fingerprint = enrollmentFileFingerprint(at: url) else {
            return nil
        }
        let sidecarURL = weSpeakerCacheURL(for: url)
        guard let data = try? Data(contentsOf: sidecarURL),
              let cached = try? JSONDecoder().decode(CachedWeSpeakerEmbedding.self, from: data),
              cached.version == Self.weSpeakerCacheVersion,
              cached.enrollmentFileName == url.lastPathComponent,
              cached.fileSize == fingerprint.fileSize,
              abs(cached.modifiedAt - fingerprint.modifiedAt) < 0.001,
              cached.embedding.count == Self.weSpeakerEmbeddingDimension else {
            return nil
        }
        return cached.embedding
    }

    func saveCachedWeSpeakerEmbedding(_ embedding: [Float]) {
        guard embedding.count == Self.weSpeakerEmbeddingDimension else { return }
        let url = enrollmentURL
        guard let fingerprint = enrollmentFileFingerprint(at: url) else { return }
        let payload = CachedWeSpeakerEmbedding(
            version: Self.weSpeakerCacheVersion,
            enrollmentFileName: url.lastPathComponent,
            fileSize: fingerprint.fileSize,
            modifiedAt: fingerprint.modifiedAt,
            embedding: embedding
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let sidecarURL = weSpeakerCacheURL(for: url)
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? data.write(to: sidecarURL, options: .atomic)
    }

    private func weSpeakerCacheURL(for enrollmentURL: URL) -> URL {
        rootURL.appendingPathComponent(
            "\(enrollmentURL.lastPathComponent).wespeaker-embedding.json",
            isDirectory: false
        )
    }

    private func enrollmentFileFingerprint(at url: URL) -> (fileSize: UInt64, modifiedAt: TimeInterval)? {
        guard fileManager.fileExists(atPath: url.path),
              let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.uint64Value else {
            return nil
        }
        let modifiedAt = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (fileSize, modifiedAt)
    }

    private func invalidateCachedWeSpeakerEmbeddings() {
        try? fileManager.removeItem(at: weSpeakerCacheURL(for: preferredEnrollmentURL))
        if enrollmentFileName == "local-user-voice-profile.caf" {
            try? fileManager.removeItem(at: weSpeakerCacheURL(for: legacyEnrollmentURL))
        }
    }

    func loadEnrollmentSamples(maxDuration: TimeInterval = 30) throws -> [Float] {
        guard hasEnrollment else {
            throw MeetingVoiceProfileStoreError.missingEnrollment
        }
        return try Self.decodeSamples(
            from: enrollmentURL,
            targetSampleRate: Self.targetSampleRate,
            maxDuration: maxDuration
        )
    }

    static func decodeSamples(
        from url: URL,
        targetSampleRate: Double = targetSampleRate,
        maxDuration: TimeInterval? = nil
    ) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )!

        guard let converter = AVAudioConverter(from: file.processingFormat, to: targetFormat) else {
            throw MeetingVoiceProfileStoreError.conversionUnavailable
        }

        let sourceFrameCapacity: AVAudioFrameCount = 8192
        let ratio = targetFormat.sampleRate / file.processingFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(sourceFrameCapacity) * ratio) + 64
        let maximumSampleCount = maxDuration.map { Int($0 * targetSampleRate) } ?? Int.max
        var samples: [Float] = []
        samples.reserveCapacity(min(maximumSampleCount, Int(targetSampleRate * 12)))

        while file.framePosition < file.length, samples.count < maximumSampleCount {
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: outputCapacity
            ) else {
                throw MeetingVoiceProfileStoreError.conversionUnavailable
            }

            var error: NSError?
            nonisolated(unsafe) var didProvideInput = false

            converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if didProvideInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                guard let readBuffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: sourceFrameCapacity
                ) else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: readBuffer)
                    guard readBuffer.frameLength > 0 else {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    didProvideInput = true
                    outStatus.pointee = .haveData
                    return readBuffer
                } catch {
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            if let error {
                throw MeetingVoiceProfileStoreError.conversionFailed(error.localizedDescription)
            }

            guard outputBuffer.frameLength > 0,
                  let channelData = outputBuffer.floatChannelData else {
                break
            }

            let frameCount = min(Int(outputBuffer.frameLength), maximumSampleCount - samples.count)
            samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frameCount))
        }

        guard !samples.isEmpty else {
            throw MeetingVoiceProfileStoreError.emptyAudio
        }
        return samples
    }

    private static func defaultRootURL() -> URL {
        AppSupportPaths.resonantRoot()
            .appendingPathComponent("VoiceProfile", isDirectory: true)
    }
}

enum MeetingVoiceProfileStoreError: LocalizedError {
    case missingEnrollment
    case conversionUnavailable
    case conversionFailed(String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .missingEnrollment:
            return "No local voice profile has been recorded."
        case .conversionUnavailable:
            return "Voice profile audio could not be converted."
        case .conversionFailed(let reason):
            return "Voice profile audio conversion failed: \(reason)"
        case .emptyAudio:
            return "Voice profile audio did not contain usable samples."
        }
    }
}
