@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os

/// Speaker diarizer backed by NVIDIA Nemotron 3 Diarization (through FluidAudio):
/// up to 8 speakers at 10 ms resolution, slots numbered in order of arrival.
///
/// Used three ways:
/// - live on the system-audio channel of online calls, fed by the transcriber;
/// - on the Room Mode microphone, alongside Sortformer;
/// - over a whole imported file before it is transcribed.
///
/// When a meeting ends, the finished timeline replaces the live labels
/// (`MeetingSpeakerRelabeler`). It has no Voice ID enrollment, so live Room
/// Mode keeps using Sortformer (`MeetingSpeakerDiarizer`) for the "You" label.
final class MeetingNemotronDiarizer: MeetingSpeakerAttributing, @unchecked Sendable {

    /// A contiguous run of speech attributed to one arrival-ordered speaker slot.
    struct SpeakerSpan: Equatable, Sendable {
        let speakerIndex: Int
        let start: Float
        let end: Float
    }

    /// `fast32`: 2.9 s latency, so live labels keep up with captions, and
    /// nearly the best accuracy in FluidAudio's AMI benchmark (9.53% DER vs
    /// 9.36% for the 10.6 s `fast128`). One preset serves every use, so the
    /// user downloads one model.
    static let config = Nemotron3Config.fast32

    private static let onsetThreshold: Float = 0.55
    private static let offsetThreshold: Float = 0.35
    private static let minimumSpanSeconds: Float = 0.2
    private static let repeatedIssueLogInterval = 10

    private let lock = NSLock()
    private var diarizer: Nemotron3Diarizer?
    private var segmenter = Segmenter(
        numSpeakers: config.numSpeakers,
        frameSeconds: config.outputFrameSeconds,
        onsetThreshold: onsetThreshold,
        offsetThreshold: offsetThreshold,
        minimumSeconds: minimumSpanSeconds
    )
    private var processErrorCount = 0
    private let log = Logger.resonant("MeetingNemotronDiarizer")

    // MARK: - Model files

    static func isDownloaded() -> Bool {
        let fm = FileManager.default
        let repoDirectory = repoDirectory()
        let bundle = repoDirectory
            .appendingPathComponent(config.hubSubdirectory, isDirectory: true)
            .appendingPathComponent(config.modelFileName, isDirectory: true)
        let marker = repoDirectory.appendingPathComponent(ModelNames.Nemotron3.weightsVersionFile)
        // FluidAudio discards a cache whose marker doesn't match the current
        // weights and downloads again, so a stale cache is not "downloaded".
        let cachedVersion = (try? String(contentsOf: marker, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cachedVersion == ModelNames.Nemotron3.weightsVersion
            && fm.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path)
            && fm.fileExists(
                atPath: repoDirectory.appendingPathComponent(ModelNames.Nemotron3.silenceEmbeddingFile).path
            )
    }

    /// Downloads the preset through FluidAudio's loader. The loader writes the
    /// weights-version marker that `isDownloaded()` checks. A plain file
    /// download would leave no marker, and the next load would discard it.
    static func downloadModels(onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        _ = try await Nemotron3Models.loadFromHuggingFace(
            config: config,
            cacheDirectory: prepareModelsDirectoryForDownload(),
            progressHandler: { progress in onProgress?(progress.fractionCompleted) }
        )
        guard isDownloaded() else {
            throw TranscriberError.downloadFailed("Speaker model files are incomplete.")
        }
    }

    // MARK: - Lifecycle

    /// Loads an already-downloaded model. Never downloads: meetings and imports
    /// must not start a 190 MB fetch without the user asking for it.
    func prepare() async throws {
        guard Self.isDownloaded() else {
            throw MeetingNemotronDiarizerError.modelNotDownloaded
        }
        let models = try await Nemotron3Models.loadFromHuggingFace(
            config: Self.config,
            cacheDirectory: Self.modelsDirectory()
        )
        lock.withLock {
            diarizer = Nemotron3Diarizer(config: Self.config, models: models)
            segmenter.reset()
        }
        log.info("Nemotron 3 diarization ready preset=\(Self.config.modelFileName, privacy: .public)")
    }

    /// Diarizes a complete recording.
    ///
    /// - Parameter buffers: 16 kHz mono Float32 buffers covering the whole file.
    /// - Returns: The number of speakers found.
    @discardableResult
    func diarize(_ buffers: AsyncStream<AVAudioPCMBuffer>) async throws -> Int {
        guard lock.withLock({ diarizer != nil }) else {
            throw MeetingNemotronDiarizerError.notPrepared
        }
        let startedAt = Date()
        for await buffer in buffers {
            try Task.checkCancellation()
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { continue }
            try process(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
        }
        try finish()

        return finalizeDiarizeLog(startedAt: startedAt)
    }

    @discardableResult
    func diarize(_ buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>) async throws -> Int {
        guard lock.withLock({ diarizer != nil }) else {
            throw MeetingNemotronDiarizerError.notPrepared
        }
        let startedAt = Date()
        for try await buffer in buffers {
            try Task.checkCancellation()
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { continue }
            try process(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
        }
        try finish()

        return finalizeDiarizeLog(startedAt: startedAt)
    }

    private func finalizeDiarizeLog(startedAt: Date) -> Int {
        let (speakerCount, spanCount, audioSeconds) = lock.withLock {
            (segmenter.speakerCount, segmenter.spans.count, segmenter.elapsedSeconds)
        }
        log.info(
            "Nemotron 3 diarization finished audio_s=\(audioSeconds, privacy: .public) elapsed_s=\(Date().timeIntervalSince(startedAt), privacy: .public) speakers=\(speakerCount, privacy: .public) segments=\(spanCount, privacy: .public)"
        )
        return speakerCount
    }

    /// Flushes the audio still buffered for the trailing partial chunk and
    /// closes open spans. Further `feedAudio` calls are ignored.
    func finish() throws {
        try lock.withLock {
            guard let diarizer else { return }
            segmenter.append(try diarizer.finishStream())
            segmenter.closeOpenSpans()
            self.diarizer = nil
        }
    }

    func cleanup() {
        lock.withLock {
            diarizer = nil
            segmenter.reset()
        }
    }

    var speakerCount: Int {
        lock.withLock { segmenter.speakerCount }
    }

    // MARK: - MeetingSpeakerAttributing

    /// Live path: runs every chunk the new samples complete. A chunk is
    /// ~2.6 s of audio and costs ~15 ms on the ANE.
    func feedAudio(_ samples: [Float]) {
        do {
            try process(samples)
        } catch {
            let count = lock.withLock {
                processErrorCount += 1
                return processErrorCount
            }
            if count == 1 || count.isMultiple(of: Self.repeatedIssueLogInterval) {
                log.error("Nemotron 3 diarization failed count=\(count, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    func dominantMeetingSpeaker(
        from startTime: Float,
        to endTime: Float,
        fallback: MeetingSpeaker
    ) -> MeetingSpeaker {
        guard let index = dominantSpeakerIndex(from: startTime, to: endTime) else {
            return fallback
        }
        return .participant(id: "SPEAKER_\(index)")
    }

    func speakerProbabilities(from startTime: Float, to endTime: Float) -> [MeetingSpeaker: Float] {
        let masses = lock.withLock {
            segmenter.probabilityMassBySpeaker(from: startTime, to: endTime)
        }
        var mapped: [MeetingSpeaker: Float] = [:]
        mapped.reserveCapacity(masses.count)
        for (speakerIndex, mass) in masses where mass > 0 {
            mapped[.participant(id: "SPEAKER_\(speakerIndex)")] = mass
        }
        return mapped
    }

    private static let minimumContinuousDominantProbability: Float = 0.25

    /// The slot that spoke most between `startTime` and `endTime`, counting
    /// continuous frame probability mass above noise floor (or closed+open spans as fallback).
    func dominantSpeakerIndex(from startTime: Float, to endTime: Float) -> Int? {
        let (masses, spans) = lock.withLock {
            (
                segmenter.probabilityMassBySpeaker(from: startTime, to: endTime),
                segmenter.spansIncludingOpen
            )
        }
        if let best = masses.max(by: { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
        }), best.value >= Self.minimumContinuousDominantProbability {
            return best.key
        }
        return Self.dominantSpeaker(in: spans, from: startTime, to: endTime)
    }

    func allSpeakerSpans() -> [SpeakerSpan] {
        lock.withLock { segmenter.spansIncludingOpen }
    }

    /// The speaker whose spans overlap `[startTime, endTime]` the most.
    static func dominantSpeaker(in spans: [SpeakerSpan], from startTime: Float, to endTime: Float) -> Int? {
        var overlapBySpeaker: [Int: Float] = [:]
        for span in spans where span.end > startTime && span.start < endTime {
            let overlap = min(span.end, endTime) - max(span.start, startTime)
            overlapBySpeaker[span.speakerIndex, default: 0] += overlap
        }
        // Ties go to the lower (earlier-arriving) slot so results are deterministic.
        return overlapBySpeaker.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
        }?.key
    }

    // MARK: - Private

    private func process(_ samples: [Float]) throws {
        try lock.withLock {
            guard let diarizer else { return }
            diarizer.appendAudio(samples)
            segmenter.append(try diarizer.processBufferedAudio())
        }
    }

    private static func modelsDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// Speaker downloads don't take `ModelDownloadLock`, so the shared cache is
    /// excluded from backups here. Otherwise a speaker model that is the first
    /// download would sit in a backed-up directory until the next launch.
    static func prepareModelsDirectoryForDownload(_ override: URL? = nil) -> URL {
        let directory = override ?? modelsDirectory()
        ModelCacheBackupExclusion.excludeDirectory(directory)
        return directory
    }

    private static func repoDirectory() -> URL {
        modelsDirectory().appendingPathComponent(Repo.nemotron3Diarization.folderName, isDirectory: true)
    }
}

extension MeetingNemotronDiarizer {
    /// Turns streamed per-frame speaker probabilities into spans as chunks
    /// arrive using hysteresis (`onsetThreshold` to open, `offsetThreshold` to
    /// close) while preserving quantized frame probabilities for word-level queries.
    struct Segmenter {
        let numSpeakers: Int
        let frameSeconds: Float
        let onsetThreshold: Float
        let offsetThreshold: Float
        let minimumSeconds: Float

        private(set) var spans: [SpeakerSpan] = []
        private var openStartFrame: [Int?]
        private var frameCount = 0
        /// Frame-major quantized probabilities (`[frame * numSpeakers + speaker]`), 0...255.
        private var quantizedProbabilities: [UInt8] = []

        init(numSpeakers: Int, frameSeconds: Float, threshold: Float, minimumSeconds: Float) {
            self.init(
                numSpeakers: numSpeakers,
                frameSeconds: frameSeconds,
                onsetThreshold: threshold,
                offsetThreshold: threshold,
                minimumSeconds: minimumSeconds
            )
        }

        init(
            numSpeakers: Int,
            frameSeconds: Float,
            onsetThreshold: Float,
            offsetThreshold: Float,
            minimumSeconds: Float
        ) {
            self.numSpeakers = numSpeakers
            self.frameSeconds = frameSeconds
            self.onsetThreshold = onsetThreshold
            self.offsetThreshold = min(onsetThreshold, offsetThreshold)
            self.minimumSeconds = minimumSeconds
            openStartFrame = Array(repeating: nil, count: numSpeakers)
        }

        var elapsedSeconds: Float { Float(frameCount) * frameSeconds }

        var speakerCount: Int { Set(spans.map(\.speakerIndex)).count }

        /// Closed spans plus spans still open at the latest frame.
        var spansIncludingOpen: [SpeakerSpan] {
            spans + openStartFrame.enumerated().compactMap { speaker, start in
                start.map { span(speaker: speaker, from: $0, to: frameCount) }
            }
        }

        mutating func append(_ chunks: [Nemotron3ChunkResult]) {
            for chunk in chunks {
                append(probabilities: chunk.probabilities, frames: chunk.frameCount)
            }
        }

        /// `probabilities` is `[frames * numSpeakers]`, frame-major.
        mutating func append(probabilities: [Float], frames: Int) {
            guard frames > 0, numSpeakers > 0 else { return }
            quantizedProbabilities.reserveCapacity(quantizedProbabilities.count + frames * numSpeakers)
            for frame in 0..<frames {
                let absoluteFrame = frameCount + frame
                for speaker in 0..<numSpeakers {
                    let raw = probabilities[frame * numSpeakers + speaker]
                    let clamped = raw.isFinite ? min(1, max(0, raw)) : 0
                    quantizedProbabilities.append(UInt8((clamped * 255).rounded()))

                    if openStartFrame[speaker] == nil {
                        if clamped > onsetThreshold {
                            openStartFrame[speaker] = absoluteFrame
                        }
                    } else if clamped <= offsetThreshold, let start = openStartFrame[speaker] {
                        close(speaker: speaker, from: start, to: absoluteFrame)
                    }
                }
            }
            frameCount += frames
        }

        /// Integrates continuous frame probabilities per speaker in `[startTime, endTime]`
        /// intersected with the processed timeline `[0, elapsedSeconds]`, ignoring values
        /// at or below `noiseFloor`.
        func probabilityMassBySpeaker(
            from startTime: Float,
            to endTime: Float,
            noiseFloor: Float = 0.15
        ) -> [Int: Float] {
            guard frameCount > 0, frameSeconds > 0, endTime > startTime else { return [:] }
            let totalSeconds = Float(frameCount) * frameSeconds
            let clampedStart = max(0, startTime)
            let clampedEnd = min(totalSeconds, endTime)
            guard clampedEnd > clampedStart else { return [:] }

            let startFrame = max(0, min(frameCount - 1, Int((clampedStart / frameSeconds).rounded(.down))))
            let endFrame = max(startFrame + 1, min(frameCount, Int((clampedEnd / frameSeconds).rounded(.up))))
            guard endFrame > startFrame else { return [:] }

            let quantizedFloor = UInt8((min(1, max(0, noiseFloor)) * 255).rounded())
            var sums = [Float](repeating: 0, count: numSpeakers)

            for frame in startFrame..<endFrame {
                let base = frame * numSpeakers
                for speaker in 0..<numSpeakers {
                    let q = quantizedProbabilities[base + speaker]
                    if q > quantizedFloor {
                        sums[speaker] += Float(q) / 255.0
                    }
                }
            }

            let count = Float(endFrame - startFrame)
            var result: [Int: Float] = [:]
            for speaker in 0..<numSpeakers where sums[speaker] > 0 {
                result[speaker] = sums[speaker] / count
            }
            return result
        }

        mutating func closeOpenSpans() {
            for speaker in 0..<numSpeakers {
                if let start = openStartFrame[speaker] {
                    close(speaker: speaker, from: start, to: frameCount)
                }
            }
        }

        mutating func reset() {
            spans = []
            openStartFrame = Array(repeating: nil, count: numSpeakers)
            frameCount = 0
            quantizedProbabilities.removeAll(keepingCapacity: false)
        }

        private mutating func close(speaker: Int, from start: Int, to end: Int) {
            openStartFrame[speaker] = nil
            if Float(end - start) * frameSeconds >= minimumSeconds {
                spans.append(span(speaker: speaker, from: start, to: end))
            }
        }

        private func span(speaker: Int, from start: Int, to end: Int) -> SpeakerSpan {
            SpeakerSpan(speakerIndex: speaker, start: Float(start) * frameSeconds, end: Float(end) * frameSeconds)
        }
    }
}

enum MeetingNemotronDiarizerError: LocalizedError {
    case modelNotDownloaded
    case notPrepared

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "Speaker model is not downloaded."
        case .notPrepared:
            return "Speaker model is not loaded."
        }
    }
}
