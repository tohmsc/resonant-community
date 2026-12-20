import Accelerate
import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import os

/// Offline whole-track speaker diarizer backed by FluidAudio's Pyannote powerset
/// segmentation + WeSpeaker 256-D embeddings + PLDA + global VBx clustering.
///
/// Runs after a call ends (or over an imported recording) on a clean unmixed audio
/// track, removing Nemotron 3's 8-speaker limit and eliminating long-call drift while
/// returning 256-D WeSpeaker embeddings per cluster for local voiceprint matching.
final class MeetingOfflineDiarizer: @unchecked Sendable {

    struct Timeline: Sendable {
        let segments: [TimedSpeakerSegment]
        /// L2-normalized 256-D WeSpeaker speaker embeddings keyed by raw cluster ID (`"S1"`, `"S2"`, ...).
        let speakerEmbeddings: [String: [Float]]
        /// Seconds of leading silence written into the WAV stem before channel frame 0.
        /// Queries on the channel timeline shift by `+ leadingSilenceOffset`.
        let leadingSilenceOffset: TimeInterval

        var speakerCount: Int {
            Set(segments.map(\.speakerId)).count
        }

        /// Weighted fractional occupancy `[0, 1]` per raw speaker ID for a channel-timeline span.
        func speakerDistribution(from channelStart: Float, to channelEnd: Float) -> [String: Float] {
            let offset = Float(max(0, leadingSilenceOffset))
            let wavStart = channelStart + offset
            let wavEnd = max(wavStart, channelEnd + offset)
            let spanDuration = wavEnd - wavStart
            guard spanDuration > 0 else { return [:] }

            var distribution: [String: Float] = [:]
            for segment in segments {
                let overlapStart = max(segment.startTimeSeconds, wavStart)
                let overlapEnd = min(segment.endTimeSeconds, wavEnd)
                guard overlapEnd > overlapStart else { continue }
                let duration = overlapEnd - overlapStart
                let quality = segment.qualityScore.isFinite && segment.qualityScore > 0
                    ? max(0.25, min(1.0, segment.qualityScore))
                    : 1.0
                distribution[segment.speakerId, default: 0] += (duration * quality) / spanDuration
            }
            return distribution
        }

        func dominantSpeakerID(from channelStart: Float, to channelEnd: Float) -> String? {
            speakerDistribution(from: channelStart, to: channelEnd)
                .filter { $0.value > 0 }
                .max { lhs, rhs in
                    lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
                }?
                .key
        }

        /// Non-overlapping speech duration in seconds for `speakerID`, suitable for
        /// deciding whether a cluster has enough pure speech to enroll a voiceprint.
        func cleanSpeechDuration(for speakerID: String) -> TimeInterval {
            let target = segments
                .filter { $0.speakerId == speakerID && $0.endTimeSeconds > $0.startTimeSeconds }
                .sorted { $0.startTimeSeconds < $1.startTimeSeconds }
            guard !target.isEmpty else { return 0 }

            let others = segments
                .filter { $0.speakerId != speakerID && $0.endTimeSeconds > $0.startTimeSeconds }
                .map { ($0.startTimeSeconds, $0.endTimeSeconds) }
                .sorted { $0.0 < $1.0 }

            var cleanTotal: TimeInterval = 0
            for seg in target {
                var intervals: [(Float, Float)] = [(seg.startTimeSeconds, seg.endTimeSeconds)]
                for other in others {
                    if other.0 >= seg.endTimeSeconds { break }
                    if other.1 <= seg.startTimeSeconds { continue }
                    var nextIntervals: [(Float, Float)] = []
                    for current in intervals {
                        if other.1 <= current.0 || other.0 >= current.1 {
                            nextIntervals.append(current)
                        } else {
                            if other.0 > current.0 {
                                nextIntervals.append((current.0, other.0))
                            }
                            if other.1 < current.1 {
                                nextIntervals.append((other.1, current.1))
                            }
                        }
                    }
                    intervals = nextIntervals
                    if intervals.isEmpty { break }
                }
                for interval in intervals where interval.1 > interval.0 {
                    cleanTotal += TimeInterval(interval.1 - interval.0)
                }
            }
            return cleanTotal
        }
    }

    private static let revisionMarkerName = ".fluidaudio-revision"
    private static let embeddingDimension = 256
    private static let segmentationBatchSize = 8
    private static let targetSampleRate = 16_000
    private let log = Logger.resonant("MeetingOfflineDiarizer")

    // MARK: - OS Support & Model Files

    /// FluidAudio offline diarizer triggers a known Apple libBNNS `EXC_BAD_ACCESS`
    /// crash on macOS 14 (`OfflineDiarizerManager.isBnnsCrashProneOS`). Fixed in macOS 15.
    static var isSupportedOS: Bool {
        if #available(macOS 15, *) {
            return true
        }
        return false
    }

    static func modelsDirectory() -> URL {
        OfflineDiarizerModels.defaultModelsDirectory()
    }

    static func prepareModelsDirectoryForDownload(_ override: URL? = nil) -> URL {
        let directory = override ?? modelsDirectory()
        ModelCacheBackupExclusion.excludeDirectory(directory)
        return directory
    }

    static func isDownloaded(directory: URL? = nil) -> Bool {
        guard isSupportedOS else { return false }
        return hasValidModelFiles(in: directory)
    }

    static func hasValidModelFiles(in directory: URL? = nil) -> Bool {
        let fm = FileManager.default
        let baseDir = directory ?? modelsDirectory()
        let repoDir = baseDir.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)

        let revisionMarker = repoDir.appendingPathComponent(revisionMarkerName)
        guard let revisionData = try? Data(contentsOf: revisionMarker),
              let cachedRevision = String(data: revisionData, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              cachedRevision == Repo.diarizer.revision else {
            return false
        }

        for required in ModelNames.OfflineDiarizer.requiredModels {
            let itemURL = repoDir.appendingPathComponent(required)
            if required.hasSuffix(".mlmodelc") {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir),
                      isDir.boolValue,
                      fileIsNonEmpty(itemURL.appendingPathComponent("coremldata.bin")),
                      !containsPartialDownload(at: itemURL) else {
                    return false
                }
            } else if required == ModelNames.OfflineDiarizer.pldaParameters {
                guard (try? loadPLDAPsi(from: baseDir)) != nil else {
                    return false
                }
            } else {
                guard fileIsNonEmpty(itemURL) else {
                    return false
                }
            }
        }
        return true
    }

    static func downloadModels(
        directory: URL? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard isSupportedOS else {
            throw MeetingOfflineDiarizerError.unsupportedOS
        }
        let targetDir = prepareModelsDirectoryForDownload(directory)
        let config = MLModelConfiguration()
        config.computeUnits = .all
        _ = try await OfflineDiarizerModels.load(
            from: targetDir,
            configuration: config,
            progressHandler: { progress in
                onProgress?(progress.fractionCompleted)
            }
        )
        guard isDownloaded(directory: targetDir) else {
            throw TranscriberError.downloadFailed("Enhanced speaker model files are incomplete.")
        }
    }

    // MARK: - Configuration

    /// Builds a calendar-informed config. Never sets a hard `numSpeakers` so
    /// uninvited guests or multiple speakers behind one mic still separate; sets
    /// a generous `maxSpeakers` ceiling to prevent VBx over-splitting when the
    /// invite size is known.
    static func makeConfig(remoteAttendeeCount: Int?) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        // Peak ~100 MB instead of ~400 MB at batchSize=32 with identical output.
        config.segmentation.batchSize = segmentationBatchSize
        if let remoteAttendeeCount, remoteAttendeeCount >= 1 {
            config.clustering.maxSpeakers = max(remoteAttendeeCount + 2, 4)
        }
        return config
    }

    // MARK: - Diarization & Embedding

    /// Runs Pyannote segmentation + WeSpeaker embedding + PLDA + global VBx
    /// clustering over a complete 16 kHz mono WAV file.
    /// Loads cached `.mlmodelc` bundles directly and streams in-memory / mmap'd
    /// samples without ever touching `ModelHub` or creating `$TMPDIR/*.raw` files.
    func diarize(
        audioURL: URL,
        leadingSilenceOffset: TimeInterval = 0,
        remoteAttendeeCount: Int? = nil,
        directory: URL? = nil
    ) async throws -> Timeline {
        guard Self.isSupportedOS else {
            throw MeetingOfflineDiarizerError.unsupportedOS
        }
        let targetDir = directory ?? Self.modelsDirectory()
        guard Self.isDownloaded(directory: targetDir) else {
            throw MeetingOfflineDiarizerError.modelNotDownloaded
        }

        let startedAt = Date()
        let config = Self.makeConfig(remoteAttendeeCount: remoteAttendeeCount)

        let result: DiarizationResult = try await Task.detached(priority: .userInitiated) {
            let models = try Self.loadCachedModels(from: targetDir)
            let loadStart = Date()
            let sampleSource = try Self.makeAudioSampleSource(url: audioURL)
            let loadDuration = Date().timeIntervalSince(loadStart)
            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: models)
            return try await manager.process(
                audioSource: sampleSource,
                audioLoadingSeconds: loadDuration
            )
        }.value

        let embeddings = Self.normalizedSpeakerEmbeddings(from: result)
        let timeline = Timeline(
            segments: result.segments,
            speakerEmbeddings: embeddings,
            leadingSilenceOffset: max(0, leadingSilenceOffset)
        )
        log.info(
            "Offline VBx diarization finished elapsed_s=\(Date().timeIntervalSince(startedAt), privacy: .public) speakers=\(timeline.speakerCount, privacy: .public) segments=\(timeline.segments.count, privacy: .public)"
        )
        return timeline
    }

    /// Extracts an L2-normalized 256-D WeSpeaker embedding from raw 16 kHz mono
    /// samples (for example, the user's local Voice ID sample). Never downloads.
    func embedAudio(samples: [Float], directory: URL? = nil) async throws -> [Float]? {
        guard Self.isSupportedOS else {
            throw MeetingOfflineDiarizerError.unsupportedOS
        }
        guard !samples.isEmpty else { return nil }
        let targetDir = directory ?? Self.modelsDirectory()
        guard Self.isDownloaded(directory: targetDir) else {
            throw MeetingOfflineDiarizerError.modelNotDownloaded
        }

        let duration = Double(samples.count) / Double(Self.targetSampleRate)
        guard duration >= 0.5 else { return nil }

        let raw = try await Task.detached(priority: .userInitiated) {
            let models = try Self.loadCachedModels(from: targetDir)
            let manager = OfflineDiarizerManager(config: Self.makeConfig(remoteAttendeeCount: nil))
            manager.initialize(models: models)
            return try await manager.embedSpans(
                audioSource: ArrayAudioSampleSource(samples: samples),
                spans: [0..<duration]
            ).first
        }.value

        guard let raw, let normalized = Self.l2Normalize(raw) else { return nil }
        return normalized
    }

    // MARK: - Zero-Temp Sample Loading & Cache-Only Model Loading

    struct MappedFloat32WavSampleSource: AudioSampleSource, Sendable {
        private let mappedData: Data
        private let dataOffset: Int
        let sampleCount: Int

        init?(url: URL, expectedSampleRate: Int = 16_000) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let layout = Self.parseFloat32WavLayout(data, expectedSampleRate: expectedSampleRate),
                  layout.sampleCount > 0 else {
                return nil
            }
            self.mappedData = data
            self.dataOffset = layout.dataOffset
            self.sampleCount = layout.sampleCount
        }

        func copySamples(
            into destination: UnsafeMutablePointer<Float>,
            offset: Int,
            count: Int
        ) throws {
            guard count > 0, sampleCount > 0 else { return }
            let clampedOffset = max(0, offset)
            guard clampedOffset < sampleCount else { return }
            let available = min(sampleCount - clampedOffset, count)
            mappedData.withUnsafeBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else { return }
                let byteStart = dataOffset + clampedOffset * MemoryLayout<UInt32>.size
                guard byteStart + available * MemoryLayout<UInt32>.size <= rawBuffer.count else { return }
                let sourceBase = basePtr.advanced(by: byteStart)
                #if _endian(little)
                memcpy(destination, sourceBase, available * MemoryLayout<Float>.size)
                #else
                for index in 0..<available {
                    let rawBits = sourceBase.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<UInt32>.size,
                        as: UInt32.self
                    )
                    destination[index] = Float(bitPattern: UInt32(littleEndian: rawBits))
                }
                #endif
            }
        }

        private static func parseFloat32WavLayout(
            _ data: Data,
            expectedSampleRate: Int
        ) -> (dataOffset: Int, sampleCount: Int)? {
            data.withUnsafeBytes { raw -> (Int, Int)? in
                guard raw.count >= 12,
                      fourCC(raw, 0) == "RIFF",
                      fourCC(raw, 8) == "WAVE" else {
                    return nil
                }
                var formatOK = false
                var cursor = 12
                while cursor + 8 <= raw.count {
                    let chunk = fourCC(raw, cursor)
                    let chunkSize = Int(raw.loadUnaligned(fromByteOffset: cursor + 4, as: UInt32.self).littleEndian)
                    let body = cursor + 8
                    if chunk == "fmt " {
                        guard body + 16 <= raw.count else { return nil }
                        let formatTag = raw.loadUnaligned(fromByteOffset: body, as: UInt16.self).littleEndian
                        let channels = raw.loadUnaligned(fromByteOffset: body + 2, as: UInt16.self).littleEndian
                        let sampleRate = raw.loadUnaligned(fromByteOffset: body + 4, as: UInt32.self).littleEndian
                        let bitsPerSample = raw.loadUnaligned(fromByteOffset: body + 14, as: UInt16.self).littleEndian
                        // 3 = IEEE Float; 0xFFFE = WAVE_FORMAT_EXTENSIBLE with IEEE Float subformat tag 3.
                        var isFloat = formatTag == 3
                        if formatTag == 0xFFFE, chunkSize >= 40, body + 26 <= raw.count {
                            isFloat = raw.loadUnaligned(fromByteOffset: body + 24, as: UInt16.self).littleEndian == 3
                        }
                        formatOK = isFloat
                            && channels == 1
                            && Int(sampleRate) == expectedSampleRate
                            && bitsPerSample == 32
                    } else if chunk == "data" {
                        guard formatOK, body <= raw.count else { return nil }
                        let available = min(chunkSize, raw.count - body)
                        return (body, available / MemoryLayout<Float>.size)
                    }
                    cursor = body + chunkSize + (chunkSize & 1)
                }
                return nil
            }
        }

        private static func fourCC(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> String {
            guard offset + 4 <= raw.count else { return "" }
            return String(decoding: raw[offset..<(offset + 4)], as: UTF8.self)
        }
    }

    static func makeAudioSampleSource(url: URL) throws -> any AudioSampleSource {
        if let mappedFloat = MappedFloat32WavSampleSource(url: url, expectedSampleRate: targetSampleRate) {
            return mappedFloat
        }
        let samples = try decodeAudioSamplesTo16kMono(url: url)
        return ArrayAudioSampleSource(samples: samples)
    }

    private static func decodeAudioSamplesTo16kMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetSampleRate),
            channels: 1,
            interleaved: false
        )!

        let sourceFormat = file.processingFormat
        guard sourceFormat.sampleRate > 0 else {
            throw MeetingOfflineDiarizerError.invalidAudio
        }

        let estimatedFrames = max(1, Int(Double(file.length) * (targetFormat.sampleRate / sourceFormat.sampleRate)) + 1024)
        var samples: [Float] = []
        samples.reserveCapacity(estimatedFrames)

        // Fast path when already 16kHz mono non-interleaved float32.
        if sourceFormat.sampleRate == targetFormat.sampleRate,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32 {
            let chunkFrames: AVAudioFrameCount = 16_384
            guard let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
                throw MeetingOfflineDiarizerError.invalidAudio
            }
            while file.framePosition < file.length {
                buffer.frameLength = 0
                try file.read(into: buffer)
                guard buffer.frameLength > 0, let channelData = buffer.floatChannelData?[0] else { break }
                let ptr = UnsafeBufferPointer(start: channelData, count: Int(buffer.frameLength))
                samples.append(contentsOf: ptr)
            }
            return samples
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw MeetingOfflineDiarizerError.invalidAudio
        }
        let readCapacity: AVAudioFrameCount = 8_192
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(readCapacity) * ratio) + 64
        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: readCapacity),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            throw MeetingOfflineDiarizerError.invalidAudio
        }

        nonisolated(unsafe) var reachedEOF = false
        nonisolated(unsafe) var readError: Error?

        while true {
            var error: NSError?
            outputBuffer.frameLength = 0

            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if reachedEOF || file.framePosition >= file.length {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                readBuffer.frameLength = 0
                do {
                    try file.read(into: readBuffer)
                    guard readBuffer.frameLength > 0 else {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return readBuffer
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let readError {
                throw readError
            }
            if let error {
                throw error
            }
            if outputBuffer.frameLength > 0, let channelData = outputBuffer.floatChannelData?[0] {
                let ptr = UnsafeBufferPointer(start: channelData, count: Int(outputBuffer.frameLength))
                samples.append(contentsOf: ptr)
            } else if status == .error {
                throw MeetingOfflineDiarizerError.invalidAudio
            }
            if status == .endOfStream || (reachedEOF && outputBuffer.frameLength == 0) {
                break
            }
        }
        return samples
    }

    private static func loadCachedModels(from baseDir: URL) throws -> OfflineDiarizerModels {
        let start = Date()
        let repoDir = baseDir.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)

        let inferenceConfig = MLModelConfiguration()
        inferenceConfig.computeUnits = .all

        let fbankConfig = MLModelConfiguration()
        fbankConfig.computeUnits = .cpuOnly

        let segmentationURL = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.segmentationPath)
        let embeddingURL = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.embeddingPath)
        let pldaURL = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.pldaRhoPath)
        let fbankURL = repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.fbankPath)

        let segmentation = try MLModel(contentsOf: segmentationURL, configuration: inferenceConfig)
        let embedding = try MLModel(contentsOf: embeddingURL, configuration: inferenceConfig)
        let plda = try MLModel(contentsOf: pldaURL, configuration: inferenceConfig)
        let fbank = try MLModel(contentsOf: fbankURL, configuration: fbankConfig)
        let pldaPsi = try loadPLDAPsi(from: baseDir)

        return OfflineDiarizerModels(
            segmentationModel: segmentation,
            fbankModel: fbank,
            embeddingModel: embedding,
            pldaRhoModel: plda,
            pldaPsi: pldaPsi,
            compilationDuration: Date().timeIntervalSince(start)
        )
    }

    private static func loadPLDAPsi(from baseDir: URL) throws -> [Double] {
        let repoDir = baseDir.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
        let candidates = [
            repoDir.appendingPathComponent(ModelNames.OfflineDiarizer.pldaParameters, isDirectory: false),
            baseDir.appendingPathComponent(ModelNames.OfflineDiarizer.pldaParameters, isDirectory: false),
        ]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw MeetingOfflineDiarizerError.modelNotDownloaded
        }
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tensors = root["tensors"] as? [String: Any],
              let psi = tensors["psi"] as? [String: Any],
              let base64 = psi["data_base64"] as? String,
              let decoded = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else {
            throw MeetingOfflineDiarizerError.modelNotDownloaded
        }
        let floatCount = decoded.count / MemoryLayout<Float>.size
        guard floatCount > 0 else {
            throw MeetingOfflineDiarizerError.modelNotDownloaded
        }
        return decoded.withUnsafeBytes { rawBuffer in
            var result: [Double] = []
            result.reserveCapacity(floatCount)
            for index in 0..<floatCount {
                let bits = rawBuffer.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<UInt32>.size,
                    as: UInt32.self
                )
                result.append(Double(Float(bitPattern: UInt32(littleEndian: bits))))
            }
            return result
        }
    }

    /// Removes orphaned `fluidaudio-streaming-*.raw` scratch files in the temporary directory.
    static func sweepStaleFluidAudioTempFiles(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: temporaryDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("fluidaudio-streaming-") && item.pathExtension == "raw" {
                try? fm.removeItem(at: item)
            }
        }
    }

    // MARK: - Helpers

    static func normalizedSpeakerEmbeddings(from result: DiarizationResult) -> [String: [Float]] {
        var embeddings: [String: [Float]] = [:]

        if let db = result.speakerDatabase {
            for (speakerID, vector) in db {
                if let normalized = l2Normalize(vector) {
                    embeddings[speakerID] = normalized
                }
            }
        }

        // Fill any active segment speaker missing from `speakerDatabase` by averaging
        // duration-weighted segment embeddings.
        let activeIDs = Set(result.segments.map(\.speakerId))
        for speakerID in activeIDs where embeddings[speakerID] == nil {
            let matching = result.segments.filter {
                $0.speakerId == speakerID && $0.embedding.count == embeddingDimension
            }
            guard !matching.isEmpty else { continue }
            var accum = [Float](repeating: 0, count: embeddingDimension)
            var totalWeight: Float = 0
            for seg in matching {
                let weight = max(0.05, seg.durationSeconds)
                for i in 0..<embeddingDimension {
                    let v = seg.embedding[i]
                    if v.isFinite {
                        accum[i] += v * weight
                    }
                }
                totalWeight += weight
            }
            if totalWeight > 0, let normalized = l2Normalize(accum) {
                embeddings[speakerID] = normalized
            }
        }

        return embeddings
    }

    static func l2Normalize(_ vector: [Float]) -> [Float]? {
        guard vector.count == embeddingDimension,
              vector.allSatisfy(\.isFinite) else {
            return nil
        }
        var sumSquares: Float = 0
        vDSP_dotpr(vector, 1, vector, 1, &sumSquares, vDSP_Length(vector.count))
        guard sumSquares.isFinite, sumSquares > 1e-12 else { return nil }
        var scale = 1.0 / sqrtf(sumSquares)
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
    }

    private static func fileIsNonEmpty(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }

    private static func containsPartialDownload(at url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else {
            return false
        }
        for case let item as URL in enumerator where item.pathExtension == "partial" {
            return true
        }
        return false
    }
}

enum MeetingOfflineDiarizerError: LocalizedError {
    case modelNotDownloaded
    case unsupportedOS
    case invalidAudio

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "Enhanced speaker recognition model is not downloaded."
        case .unsupportedOS:
            return "Enhanced speaker recognition requires macOS 15 or later."
        case .invalidAudio:
            return "Recording audio could not be decoded for speaker separation."
        }
    }
}
