import Accelerate
@preconcurrency import AVFoundation
import Dispatch
import FluidAudio
import os

/// A transcribed span of one channel. `start`/`end` are seconds on the
/// channel's sample timeline (see `initialSampleOffset`).
struct MeetingTranscribedSegment: Sendable {
    let text: String
    let speaker: MeetingSpeaker
    let start: TimeInterval
    let end: TimeInterval
    let pauseGeneration: UInt64
    let words: [MeetingTranscribedWord]

    init(
        text: String,
        speaker: MeetingSpeaker,
        start: TimeInterval,
        end: TimeInterval,
        pauseGeneration: UInt64 = 0,
        words: [MeetingTranscribedWord] = []
    ) {
        self.text = text
        self.speaker = speaker
        self.start = start
        self.end = end
        self.pauseGeneration = pauseGeneration
        self.words = words
    }
}

/// Discrete VAD transition emitted to the streaming transcriber.
enum MeetingStreamingVADEvent: Sendable {
    case speechStart
    case speechEnd
}

/// Pluggable VAD adapter enabling deterministic unit tests of pause boundaries
/// and stop-drain flows without loading CoreML weights.
struct MeetingStreamingVADAdapter: Sendable {
    struct Session: Sendable {
        let processChunk: @Sendable ([Float]) async throws -> MeetingStreamingVADEvent?
        let reset: @Sendable () async -> Void
    }

    let makeSession: @Sendable () async -> Session

    private actor LiveSession {
        private let vadManager: VadManager
        private var state: VadStreamState

        init(vadManager: VadManager) async {
            self.vadManager = vadManager
            self.state = await vadManager.makeStreamState()
        }

        func processChunk(_ chunk: [Float]) async throws -> MeetingStreamingVADEvent? {
            let result = try await vadManager.processStreamingChunk(
                chunk,
                state: state,
                config: .default,
                returnSeconds: false,
                timeResolution: 2
            )
            state = result.state
            guard let event = result.event else { return nil }
            switch event.kind {
            case .speechStart:
                return .speechStart
            case .speechEnd:
                return .speechEnd
            }
        }

        func reset() async {
            state = await vadManager.makeStreamState()
        }
    }

    static func live(_ vadManager: VadManager) -> MeetingStreamingVADAdapter {
        MeetingStreamingVADAdapter {
            let session = await LiveSession(vadManager: vadManager)
            return Session(
                processChunk: { chunk in
                    try await session.processChunk(chunk)
                },
                reset: {
                    await session.reset()
                }
            )
        }
    }

    private actor ProviderSession {
        private let provider: any MeetingVADProvider
        private var session: any MeetingVADSession

        init(provider: any MeetingVADProvider) async {
            self.provider = provider
            self.session = await provider.makeSession()
        }

        func processChunk(_ chunk: [Float]) async throws -> MeetingStreamingVADEvent? {
            switch try await session.processChunk(chunk) {
            case .speechStart:
                return .speechStart
            case .speechEnd:
                return .speechEnd
            case nil:
                return nil
            }
        }

        func reset() async {
            self.session = await provider.makeSession()
        }
    }

    static func fromProvider(_ provider: any MeetingVADProvider) -> MeetingStreamingVADAdapter {
        MeetingStreamingVADAdapter {
            let session = await ProviderSession(provider: provider)
            return Session(
                processChunk: { chunk in
                    try await session.processChunk(chunk)
                },
                reset: {
                    await session.reset()
                }
            )
        }
    }
}

enum MeetingVADEventKind: Sendable {
    case speechStart
    case speechEnd
}

protocol MeetingVADSession: AnyObject, Sendable {
    func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind?
}

protocol MeetingVADProvider: Sendable {
    func makeSession() async -> any MeetingVADSession
}

struct FluidAudioVADProvider: MeetingVADProvider {
    let manager: VadManager

    func makeSession() async -> any MeetingVADSession {
        let initialState = await manager.makeStreamState()
        return Session(manager: manager, state: initialState)
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        let manager: VadManager
        var state: VadStreamState

        init(manager: VadManager, state: VadStreamState) {
            self.manager = manager
            self.state = state
        }

        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            let result = try await manager.processStreamingChunk(
                chunk,
                state: state,
                config: .default,
                returnSeconds: false,
                timeResolution: 2
            )
            state = result.state
            switch result.event?.kind {
            case .speechStart:
                return .speechStart
            case .speechEnd:
                return .speechEnd
            case nil:
                return nil
            }
        }
    }
}

/// Consumes an audio buffer stream, detects speech via Silero VAD,
/// and transcribes completed speech segments via the MeetingTranscriptionBackend protocol.
/// Ported from OpenOats StreamingTranscriber — adapted for Resonant.
final class MeetingStreamingTranscriber: @unchecked Sendable {

    private let backend: any MeetingTranscriptionBackend
    private let locale: Locale
    /// The dictation language setting ("auto" or a code), for the word
    /// decisions of the segment repairs. `locale` cannot stand in for it:
    /// with "auto" it is the system locale, not the language spoken.
    private let language: String?
    private let vadAdapter: MeetingStreamingVADAdapter
    private let speaker: MeetingSpeaker
    private let channelLabel: String
    private let diarizer: (any MeetingSpeakerAttributing)?
    private let diarizerQueue: DispatchQueue?
    private let pendingDiarizerSamples = OSAllocatedUnfairLock(initialState: 0)
    private static let maxPendingDiarizerSamples = 512_000
    private let onAudioSamples: (@Sendable ([Float], TimeInterval) -> Void)?
    let initialSampleOffset: Int
    private let initialPauseGeneration: UInt64
    private let onFinal: @Sendable (MeetingTranscribedSegment) async -> Void
    private let ingestedSamples: OSAllocatedUnfairLock<Int>
    private let pausedState = OSAllocatedUnfairLock(initialState: PausedState())
    private let log = Logger.resonant("MeetingStreamingTranscriber")

    private struct PausedState: Sendable {
        var isPaused = false
        var needsReset = false
    }

    /// Resampler from source format to 16kHz mono Float32.
    private var converter: AVAudioConverter?
    private var scratchMonoFormat: AVAudioFormat?
    private var scratchOutputBuffer: AVAudioPCMBuffer?
    private let conversionFeedState = ConversionFeedState()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    convenience init(
        backend: any MeetingTranscriptionBackend,
        locale: Locale,
        language: String? = nil,
        vadManager: VadManager,
        speaker: MeetingSpeaker,
        channelLabel: String? = nil,
        diarizer: (any MeetingSpeakerAttributing)? = nil,
        initialSampleOffset: Int = 0,
        initialPauseGeneration: UInt64 = 0,
        onAudioSamples: (@Sendable ([Float], TimeInterval) -> Void)? = nil,
        onFinal: @escaping @Sendable (MeetingTranscribedSegment) async -> Void
    ) {
        self.init(
            backend: backend,
            locale: locale,
            language: language,
            vadAdapter: .live(vadManager),
            speaker: speaker,
            channelLabel: channelLabel,
            diarizer: diarizer,
            initialSampleOffset: initialSampleOffset,
            initialPauseGeneration: initialPauseGeneration,
            onAudioSamples: onAudioSamples,
            onFinal: onFinal
        )
    }

    convenience init(
        backend: any MeetingTranscriptionBackend,
        locale: Locale,
        language: String? = nil,
        vadProvider: any MeetingVADProvider,
        speaker: MeetingSpeaker,
        channelLabel: String? = nil,
        diarizer: (any MeetingSpeakerAttributing)? = nil,
        initialSampleOffset: Int = 0,
        initialPauseGeneration: UInt64 = 0,
        onAudioSamples: (@Sendable ([Float], TimeInterval) -> Void)? = nil,
        onFinal: @escaping @Sendable (MeetingTranscribedSegment) async -> Void
    ) {
        self.init(
            backend: backend,
            locale: locale,
            language: language,
            vadAdapter: .fromProvider(vadProvider),
            speaker: speaker,
            channelLabel: channelLabel,
            diarizer: diarizer,
            initialSampleOffset: initialSampleOffset,
            initialPauseGeneration: initialPauseGeneration,
            onAudioSamples: onAudioSamples,
            onFinal: onFinal
        )
    }

    init(
        backend: any MeetingTranscriptionBackend,
        locale: Locale,
        language: String? = nil,
        vadAdapter: MeetingStreamingVADAdapter,
        speaker: MeetingSpeaker,
        channelLabel: String? = nil,
        diarizer: (any MeetingSpeakerAttributing)? = nil,
        initialSampleOffset: Int = 0,
        initialPauseGeneration: UInt64 = 0,
        onAudioSamples: (@Sendable ([Float], TimeInterval) -> Void)? = nil,
        onFinal: @escaping @Sendable (MeetingTranscribedSegment) async -> Void
    ) {
        self.backend = backend
        self.locale = locale
        self.language = language
        self.vadAdapter = vadAdapter
        self.speaker = speaker
        let resolvedChannelLabel = channelLabel ?? speaker.storageKey
        self.channelLabel = resolvedChannelLabel
        self.diarizer = diarizer
        self.diarizerQueue = diarizer != nil
            ? DispatchQueue(
                label: "com.resonance.resonant.meeting-diarizer-ingest.\(resolvedChannelLabel)",
                qos: .utility
            )
            : nil
        self.onAudioSamples = onAudioSamples
        self.initialSampleOffset = initialSampleOffset
        self.initialPauseGeneration = initialPauseGeneration
        self.ingestedSamples = OSAllocatedUnfairLock(initialState: initialSampleOffset)
        self.onFinal = onFinal
    }

    /// Position on the channel timeline after the last ingested sample. A
    /// transcriber that replaces this one on the same channel (system capture
    /// restart) starts here, so timestamps and a shared diarizer stay aligned.
    var ingestedSampleCount: Int {
        ingestedSamples.withLock { $0 }
    }

    func setPaused(_ paused: Bool) {
        pausedState.withLock { state in
            if state.isPaused != paused {
                state.isPaused = paused
                if paused {
                    state.needsReset = true
                }
            }
        }
    }

    /// Silero VAD expects chunks of 4096 samples (256ms at 16kHz).
    private static let vadChunkSize = 4096
    private static let minimumSpeechSamples = 8000
    private static let prerollChunkCount = 2
    /// Acoustic-valley segmentation window: look for natural quiet micro-pauses
    /// between 4.0s (`softFlushSamples`) and 6.5s (`hardFlushSamples`) before cutting.
    static let softFlushSamples = 64_000
    static let hardFlushSamples = 104_000
    static let valleyWindowSamples = 1_600
    static let valleySearchStep = 400
    static let valleyRmsThreshold: Float = 0.012
    /// Speech segments allowed to wait for ASR. Segments are ~5s each, so this is
    /// roughly five minutes of backlog (~20 MB) before the oldest one is dropped.
    /// The recording on disk is unaffected — only the live transcript loses text.
    static let maxPendingSegments = 60

    private struct PendingSegment: Sendable {
        let samples: [Float]
        let startSample: Int
        let pauseGeneration: UInt64
    }

    nonisolated static func normalizeTranscribedText(_ text: String, language: String? = nil) -> String {
        let repaired = FragmentedWordRepair.repair(
            CollapsedRunRepair.repair(text, language: language),
            language: language
        )
        if repaired == text {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Meeting segments skip the dictation pipeline and its per-stage
        // guard, so the two repairs are checked against the segment as the
        // recognizer returned it, with a stage's join rules. The user's
        // dictionary is not available here; the meeting's final cleanup
        // runs with it.
        return WordBoundaryGuard.restore(
            before: text,
            after: repaired,
            policy: .stage(language: language, knownTerms: [])
        ).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func resolvedSpeaker(
        configuredSpeaker: MeetingSpeaker,
        segmentSpeaker: MeetingSpeaker?
    ) -> MeetingSpeaker? {
        if configuredSpeaker.isFixedChannelSpeaker {
            return configuredSpeaker
        }
        return segmentSpeaker
    }

    /// Main loop: consumes generation-tagged stream events, runs VAD, and drains all
    /// trailing speech and queued ASR segments on normal stream finish.
    func run(eventStream: AsyncStream<MeetingAudioStreamEvent>) async {
        try? await runEventSequence(
            eventStream,
            usesLegacyPauseState: false,
            losslessBackpressure: false
        )
    }

    /// Legacy buffer-stream overload preserved for live/legacy callers and unit tests.
    func run(stream: AsyncStream<AVAudioPCMBuffer>) async {
        let generation = initialPauseGeneration
        let mappedStream = stream.map { buffer in
            MeetingAudioStreamEvent.buffer(
                buffer,
                generation: generation,
                captureUptime: ProcessInfo.processInfo.systemUptime
            )
        }
        try? await runEventSequence(
            mappedStream,
            usesLegacyPauseState: true,
            losslessBackpressure: false
        )
    }

    /// Pull-based lossless file-import overload: maps decoded buffers lazily on demand
    /// and awaits ASR transcription inline so decoder backpressure is preserved and
    /// long files never drop segments under a slow backend.
    func run(throwingStream: AsyncThrowingStream<AVAudioPCMBuffer, Error>) async throws {
        let generation = initialPauseGeneration
        let mappedStream = throwingStream.map { buffer in
            MeetingAudioStreamEvent.buffer(
                buffer,
                generation: generation,
                captureUptime: ProcessInfo.processInfo.systemUptime
            )
        }
        try await runEventSequence(
            mappedStream,
            usesLegacyPauseState: true,
            losslessBackpressure: true
        )
    }

    private func runEventSequence<S: AsyncSequence>(
        _ eventStream: S,
        usesLegacyPauseState: Bool,
        losslessBackpressure: Bool
    ) async throws where S.Element == MeetingAudioStreamEvent {
        log.notice("Transcriber started channel=\(self.channelLabel, privacy: .public) backend=\(self.backend.displayName, privacy: .public) speaker=\(self.speaker.storageKey, privacy: .public)")
        if losslessBackpressure {
            do {
                try await ingest(
                    eventStream: eventStream,
                    usesLegacyPauseState: usesLegacyPauseState,
                    segments: nil
                )
                await drainDiarizerQueue()
                log.info("Transcriber finished channel=\(self.channelLabel, privacy: .public)")
                return
            } catch {
                await drainDiarizerQueue()
                throw error
            }
        }

        // ASR runs on its own worker so a slow or thermally throttled machine
        // cannot stall the ingest loop: the disk recording, diarizer and VAD keep
        // pace with the microphone while finished segments wait here, in order.
        let (segmentStream, segmentContinuation) = AsyncStream<PendingSegment>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.maxPendingSegments)
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                for await segment in segmentStream {
                    guard !Task.isCancelled else { break }
                    await transcribeSegment(
                        segment.samples,
                        startSample: segment.startSample,
                        endSample: segment.startSample + segment.samples.count,
                        pauseGeneration: segment.pauseGeneration
                    )
                }
            }
            do {
                try await ingest(
                    eventStream: eventStream,
                    usesLegacyPauseState: usesLegacyPauseState,
                    segments: segmentContinuation
                )
                segmentContinuation.finish()
                try await group.waitForAll()
                await drainDiarizerQueue()
            } catch {
                segmentContinuation.finish()
                group.cancelAll()
                _ = try? await group.waitForAll()
                await drainDiarizerQueue()
                throw error
            }
        }
    }

    /// Reads audio events, records them, runs VAD, and queues or directly transcribes speech segments for ASR.
    private func ingest<S: AsyncSequence>(
        eventStream: S,
        usesLegacyPauseState: Bool,
        segments: AsyncStream<PendingSegment>.Continuation?
    ) async throws where S.Element == MeetingAudioStreamEvent {
        let vadSession = await vadAdapter.makeSession()
        var speechSamples: [Float] = []
        var vadBuffer: [Float] = []
        var vadReadOffset = 0
        var recentChunks: [[Float]] = []
        var isSpeaking = false
        var totalObservedSamples = initialSampleOffset
        var currentSpeechStartSample: Int?
        var currentGeneration: UInt64 = initialPauseGeneration
        var currentSpeechGeneration: UInt64 = initialPauseGeneration
        var valleyScanner = IncrementalAcousticValleyScanner()
        var didLogFirstBuffer = false
        var nextProgressLogSample = initialSampleOffset + 16000 * 30

        var droppedSegmentCount = 0
        func enqueue(_ samples: [Float], startSample: Int, pauseGeneration: UInt64) async throws {
            try Task.checkCancellation()
            guard let segments else {
                await transcribeSegment(
                    samples,
                    startSample: startSample,
                    endSample: startSample + samples.count,
                    pauseGeneration: pauseGeneration
                )
                try Task.checkCancellation()
                return
            }
            let result = segments.yield(PendingSegment(
                samples: samples,
                startSample: startSample,
                pauseGeneration: pauseGeneration
            ))
            if case .dropped(let dropped) = result {
                droppedSegmentCount += 1
                log.error("ASR backlog full channel=\(self.channelLabel, privacy: .public) dropped_segment_s=\(Double(dropped.samples.count) / 16000.0, privacy: .public) dropped_total=\(droppedSegmentCount, privacy: .public)")
            }
        }

        func handlePauseBoundary(nextGeneration: UInt64?) async throws {
            let unreadCount = vadBuffer.count - vadReadOffset
            if unreadCount > 0 {
                if isSpeaking {
                    speechSamples.append(contentsOf: vadBuffer[vadReadOffset...])
                }
                // Advance the observed media timeline even for sub-chunk (<4096) samples
                // already written to disk so post-pause segments match WAV offsets.
                totalObservedSamples += unreadCount
                vadBuffer.removeAll(keepingCapacity: true)
                vadReadOffset = 0
            }
            if isSpeaking,
               speechSamples.count > Self.minimumSpeechSamples,
               let segmentStartSample = currentSpeechStartSample {
                try await enqueue(
                    speechSamples,
                    startSample: segmentStartSample,
                    pauseGeneration: currentSpeechGeneration
                )
            }
            speechSamples.removeAll(keepingCapacity: true)
            recentChunks.removeAll(keepingCapacity: true)
            isSpeaking = false
            currentSpeechStartSample = nil
            valleyScanner.reset()
            await vadSession.reset()
            if let nextGeneration {
                currentGeneration = nextGeneration
                currentSpeechGeneration = nextGeneration
            }
        }

        for try await event in eventStream {
            if Task.isCancelled {
                throw CancellationError()
            }
            let buffer: AVAudioPCMBuffer
            let captureUptime: TimeInterval
            switch event {
            case .pauseBoundary(let boundaryGeneration):
                if boundaryGeneration > currentGeneration {
                    try await handlePauseBoundary(nextGeneration: boundaryGeneration)
                }
                continue

            case .buffer(let incomingBuffer, let generation, let stampedUptime):
                if generation < currentGeneration {
                    // Late buffer from before an already-committed pause boundary.
                    continue
                }
                if generation > currentGeneration {
                    try await handlePauseBoundary(nextGeneration: generation)
                }
                buffer = incomingBuffer
                captureUptime = stampedUptime
            }

            if usesLegacyPauseState {
                let (isPaused, needsReset) = pausedState.withLock { state -> (Bool, Bool) in
                    let reset = state.needsReset
                    state.needsReset = false
                    return (state.isPaused, reset)
                }
                if needsReset {
                    try await handlePauseBoundary(nextGeneration: nil)
                }
                if isPaused { continue }
            }
            guard let samples = extractSamples(buffer) else { continue }
            if !didLogFirstBuffer {
                didLogFirstBuffer = true
                let format = buffer.format
                log.notice("First audio buffer channel=\(self.channelLabel, privacy: .public) frames=\(Int(buffer.frameLength), privacy: .public) sample_rate=\(format.sampleRate, privacy: .public) channels=\(format.channelCount, privacy: .public)")
            }
            onAudioSamples?(samples, captureUptime)

            // Feed all audio to diarizer asynchronously on a dedicated bounded queue
            // so synchronous ML diarizer steps never stall audio capture/VAD.
            if let diarizer, let diarizerQueue {
                let sampleCount = samples.count
                let accepted = pendingDiarizerSamples.withLock { pending -> Bool in
                    guard pending + sampleCount <= Self.maxPendingDiarizerSamples else { return false }
                    pending += sampleCount
                    return true
                }
                if accepted {
                    diarizerQueue.async { [weak self] in
                        diarizer.feedAudio(samples)
                        self?.pendingDiarizerSamples.withLock { $0 = max(0, $0 - sampleCount) }
                    }
                } else {
                    log.warning("Diarizer ingest backlog full channel=\(self.channelLabel, privacy: .public); dropped_samples=\(sampleCount, privacy: .public)")
                }
            }
            ingestedSamples.withLock { $0 += samples.count }

            vadBuffer.append(contentsOf: samples)

            while vadBuffer.count - vadReadOffset >= Self.vadChunkSize {
                let chunk = Array(vadBuffer[vadReadOffset..<(vadReadOffset + Self.vadChunkSize)])
                vadReadOffset += Self.vadChunkSize
                let chunkStartSample = totalObservedSamples
                totalObservedSamples += chunk.count
                let chunkEndSample = totalObservedSamples
                let wasSpeaking = isSpeaking

                var startedSpeech = false
                var endedSpeech = false
                do {
                    let event = try await vadSession.processChunk(chunk)

                    if let event {
                        switch event {
                        case .speechStart:
                            if !wasSpeaking {
                                isSpeaking = true
                                startedSpeech = true
                                currentSpeechGeneration = currentGeneration
                                let prerollChunks = Array(recentChunks.suffix(Self.prerollChunkCount))
                                speechSamples = prerollChunks.flatMap { $0 }
                                let prerollSamples = prerollChunks.reduce(0) { $0 + $1.count }
                                currentSpeechStartSample = max(0, chunkStartSample - prerollSamples)
                                valleyScanner.reset()
                                log.info("VAD speech start channel=\(self.channelLabel, privacy: .public) offset_s=\(Double(currentSpeechStartSample ?? chunkStartSample) / 16000.0, privacy: .public)")
                            }

                        case .speechEnd:
                            endedSpeech = wasSpeaking || isSpeaking
                            if endedSpeech, let segmentStartSample = currentSpeechStartSample {
                                log.info("VAD speech end channel=\(self.channelLabel, privacy: .public) offset_s=\(Double(chunkEndSample) / 16000.0, privacy: .public) duration_s=\(Double(chunkEndSample - segmentStartSample) / 16000.0, privacy: .public)")
                            }
                        }
                    }

                    if wasSpeaking || startedSpeech || endedSpeech {
                        speechSamples.append(contentsOf: chunk)
                        recentChunks.removeAll(keepingCapacity: true)
                    } else {
                        recentChunks.append(chunk)
                        if recentChunks.count > Self.prerollChunkCount {
                            recentChunks.removeFirst(recentChunks.count - Self.prerollChunkCount)
                        }
                    }

                    if endedSpeech {
                        isSpeaking = false
                        valleyScanner.reset()
                        if speechSamples.count > Self.minimumSpeechSamples,
                           let segmentStartSample = currentSpeechStartSample {
                            let segment = speechSamples
                            speechSamples.removeAll(keepingCapacity: true)
                            try await enqueue(
                                segment,
                                startSample: segmentStartSample,
                                pauseGeneration: currentSpeechGeneration
                            )
                        } else {
                            speechSamples.removeAll(keepingCapacity: true)
                        }
                        currentSpeechStartSample = nil
                    } else if isSpeaking {
                        // Prefer splitting at low-energy acoustic valleys inside [4.0s, 6.5s]
                        // so continuous speech isn't sliced mid-word.
                        if let cutIndex = valleyScanner.nextSplitIndex(in: speechSamples),
                           let segmentStartSample = currentSpeechStartSample {
                            let segment = Array(speechSamples[..<cutIndex])
                            speechSamples = Array(speechSamples[cutIndex...])
                            valleyScanner.reset()
                            try await enqueue(
                                segment,
                                startSample: segmentStartSample,
                                pauseGeneration: currentSpeechGeneration
                            )
                            currentSpeechStartSample = segmentStartSample + cutIndex
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log.error("VAD error channel=\(self.channelLabel, privacy: .public): \(error.localizedDescription)")
                }

                if totalObservedSamples >= nextProgressLogSample {
                    log.info("Audio observed channel=\(self.channelLabel, privacy: .public) seconds=\(Double(totalObservedSamples) / 16000.0, privacy: .public) speaking=\(isSpeaking, privacy: .public) pending_speech_s=\(Double(speechSamples.count) / 16000.0, privacy: .public)")
                    nextProgressLogSample += 16000 * 30
                }
            }
            if vadReadOffset == vadBuffer.count {
                vadBuffer.removeAll(keepingCapacity: true)
                vadReadOffset = 0
            } else if vadReadOffset >= Self.vadChunkSize * 4 {
                vadBuffer.removeFirst(vadReadOffset)
                vadReadOffset = 0
            }
        }

        // Flush partial trailing VAD tail (< vadChunkSize) before closing speech.
        if vadReadOffset < vadBuffer.count {
            let tail = Array(vadBuffer[vadReadOffset...])
            vadBuffer.removeAll(keepingCapacity: true)
            vadReadOffset = 0
            let tailStartSample = totalObservedSamples
            totalObservedSamples += tail.count

            if isSpeaking {
                speechSamples.append(contentsOf: tail)
            } else {
                var padded = tail
                padded.append(contentsOf: repeatElement(0, count: Self.vadChunkSize - tail.count))
                do {
                    if let event = try await vadSession.processChunk(padded), event == .speechStart {
                        isSpeaking = true
                        currentSpeechGeneration = currentGeneration
                        let prerollChunks = Array(recentChunks.suffix(Self.prerollChunkCount))
                        speechSamples = prerollChunks.flatMap { $0 }
                        let prerollSamples = prerollChunks.reduce(0) { $0 + $1.count }
                        speechSamples.append(contentsOf: tail)
                        currentSpeechStartSample = max(0, tailStartSample - prerollSamples)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log.error("VAD tail error channel=\(self.channelLabel, privacy: .public): \(error.localizedDescription)")
                }
            }
        }
        // Flush remaining speech at end of stream
        if speechSamples.count > Self.minimumSpeechSamples,
           let segmentStartSample = currentSpeechStartSample {
            try await enqueue(
                speechSamples,
                startSample: segmentStartSample,
                pauseGeneration: currentSpeechGeneration
            )
        }
        log.info("Transcriber finished channel=\(self.channelLabel, privacy: .public) observed_s=\(Double(totalObservedSamples) / 16000.0, privacy: .public)")
    }

    /// Waits non-cancellably for all previously enqueued diarizer work to finish
    /// before teardown or reuse can touch the diarizer instance.
    private func drainDiarizerQueue() async {
        guard let diarizerQueue else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            diarizerQueue.async {
                continuation.resume()
            }
        }
    }

    private struct DiarizerDrainFence: Sendable {
        private struct State: Sendable {
            var completed = false
            var continuation: CheckedContinuation<Void, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        static func arm(on queue: DispatchQueue) -> DiarizerDrainFence {
            let fence = DiarizerDrainFence()
            queue.async {
                fence.signal()
            }
            return fence
        }

        private func signal() {
            let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
                s.completed = true
                let continuation = s.continuation
                s.continuation = nil
                return continuation
            }
            waiter?.resume()
        }

        func wait() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeImmediately = state.withLock { s -> Bool in
                        if s.completed || Task.isCancelled {
                            return true
                        }
                        s.continuation = continuation
                        return false
                    }
                    if resumeImmediately {
                        continuation.resume()
                    }
                }
            } onCancel: {
                signal()
            }
        }
    }

    struct IncrementalAcousticValleyScanner: Sendable {
        private let softStart: Int
        private let hardLimit: Int
        private let minRemaining: Int
        private var nextWindowStart: Int
        private var bestStart: Int
        private var bestRms: Float = .greatestFiniteMagnitude

        init(
            softStart: Int = MeetingStreamingTranscriber.softFlushSamples,
            hardLimit: Int = MeetingStreamingTranscriber.hardFlushSamples,
            minRemaining: Int = 800
        ) {
            self.softStart = softStart
            self.hardLimit = hardLimit
            self.minRemaining = minRemaining
            let start = max(
                MeetingStreamingTranscriber.minimumSpeechSamples,
                softStart - MeetingStreamingTranscriber.valleyWindowSamples
            )
            self.nextWindowStart = start
            self.bestStart = start
        }

        mutating func reset() {
            let start = max(
                MeetingStreamingTranscriber.minimumSpeechSamples,
                softStart - MeetingStreamingTranscriber.valleyWindowSamples
            )
            nextWindowStart = start
            bestStart = start
            bestRms = .greatestFiniteMagnitude
        }

        mutating func nextSplitIndex(in samples: [Float]) -> Int? {
            let window = MeetingStreamingTranscriber.valleyWindowSamples
            let minSpeech = MeetingStreamingTranscriber.minimumSpeechSamples
            let maxCutEnd = samples.count - minRemaining - window
            guard samples.count >= softStart + window, maxCutEnd > minSpeech else {
                return nil
            }

            let searchStart = max(minSpeech, softStart - window)
            guard searchStart <= maxCutEnd else { return nil }

            while nextWindowStart <= maxCutEnd {
                let rms = MeetingStreamingTranscriber.windowRMS(
                    samples: samples,
                    start: nextWindowStart,
                    count: window
                )
                if rms < bestRms {
                    bestRms = rms
                    bestStart = nextWindowStart
                }
                nextWindowStart += MeetingStreamingTranscriber.valleySearchStep
            }

            if samples.count < hardLimit && bestRms > MeetingStreamingTranscriber.valleyRmsThreshold {
                return nil
            }

            let midpoint = bestStart + window / 2
            return min(max(midpoint, minSpeech), samples.count - minRemaining)
        }
    }

    nonisolated static func findAcousticSplitIndex(
        in samples: [Float],
        softStart: Int = softFlushSamples,
        hardLimit: Int = hardFlushSamples,
        minRemaining: Int = 800
    ) -> Int? {
        var scanner = IncrementalAcousticValleyScanner(
            softStart: softStart,
            hardLimit: hardLimit,
            minRemaining: minRemaining
        )
        return scanner.nextSplitIndex(in: samples)
    }

    private nonisolated static func windowRMS(samples: [Float], start: Int, count: Int) -> Float {
        guard count > 0 else { return 0 }
        let end = min(samples.count, start + count)
        let length = end - start
        guard length > 0 else { return 0 }
        var sumSquares: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_svesq(base.advanced(by: start), 1, &sumSquares, vDSP_Length(length))
        }
        return sqrt(sumSquares / Float(length))
    }

    // MARK: - Transcription

    private func transcribeSegment(
        _ samples: [Float],
        startSample: Int,
        endSample: Int,
        pauseGeneration: UInt64
    ) async {
        guard !Task.isCancelled, !AppTerminationGate.isTerminating else { return }
        let drainFence = diarizer != nil ? diarizerQueue.map(DiarizerDrainFence.arm(on:)) : nil
        let duration = Double(endSample - startSample) / 16000.0
        log.info("ASR segment start channel=\(self.channelLabel, privacy: .public) duration_s=\(duration, privacy: .public) start_s=\(Double(startSample) / 16000.0, privacy: .public) samples=\(samples.count, privacy: .public)")
        do {
            let segments = try await backend.transcribeSegments(samples, locale: locale)
            guard !Task.isCancelled, !AppTerminationGate.isTerminating else { return }
            if let drainFence, !segments.isEmpty {
                await drainFence.wait()
                guard !Task.isCancelled, !AppTerminationGate.isTerminating else { return }
            }
            var emittedAnySegment = false
            for segment in segments {
                if Task.isCancelled { return }
                let rawText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawText.isEmpty else { continue }

                let chunkBase = TimeInterval(startSample) / 16000.0
                let relativeStart = boundedOffset(segment.startOffset, duration: duration, fallback: 0)
                let relativeEnd = boundedOffset(segment.endOffset, duration: duration, fallback: duration)
                let absoluteStart = chunkBase + relativeStart
                let absoluteEnd = max(absoluteStart, chunkBase + relativeEnd)

                let absoluteWords: [MeetingTranscribedWord] = segment.words.map { word in
                    let wordStart = min(absoluteEnd, max(absoluteStart, chunkBase + word.startOffset))
                    let wordEnd = min(absoluteEnd, max(wordStart, chunkBase + word.endOffset))
                    return MeetingTranscribedWord(text: word.text, startOffset: wordStart, endOffset: wordEnd)
                }

                if let diarizer,
                   segment.speaker == nil,
                   !absoluteWords.isEmpty,
                   (speaker == .them || !speaker.isFixedChannelSpeaker) {
                    let turns = MeetingWordSpeakerAligner.splitIntoTurns(
                        text: rawText,
                        words: absoluteWords,
                        segmentStart: absoluteStart,
                        segmentEnd: absoluteEnd,
                        fallback: speaker,
                        speakerScores: { [speaker] start, end in
                            let probs = diarizer.speakerProbabilities(from: start, to: end)
                            if !probs.isEmpty {
                                return probs
                            }
                            let dominant = diarizer.dominantMeetingSpeaker(from: start, to: end, fallback: speaker)
                            return [dominant: 1.0]
                        }
                    )
                    for turn in turns {
                        let cleanTurnText = Self.normalizeTranscribedText(turn.text, language: language)
                        guard !cleanTurnText.isEmpty else { continue }
                        let turnWords = Self.normalizeTurnWords(turn.words, cleanText: cleanTurnText, start: turn.start, end: turn.end)
                        let wordsCount = cleanTurnText.split(separator: " ").count
                        log.info("ASR turn final channel=\(self.channelLabel, privacy: .public) words=\(wordsCount, privacy: .public) speaker=\(turn.speaker.storageKey, privacy: .public)")
                        await onFinal(MeetingTranscribedSegment(
                            text: cleanTurnText,
                            speaker: turn.speaker,
                            start: turn.start,
                            end: turn.end,
                            pauseGeneration: pauseGeneration,
                            words: turnWords
                        ))
                        emittedAnySegment = true
                    }
                    continue
                }

                let text = Self.normalizeTranscribedText(segment.text, language: language)
                guard !text.isEmpty else { continue }
                let resolvedSpeaker = resolvedSpeaker(
                    for: segment,
                    absoluteStart: absoluteStart,
                    absoluteEnd: absoluteEnd
                )
                let normalizedWords = Self.normalizeTurnWords(
                    absoluteWords,
                    cleanText: text,
                    start: absoluteStart,
                    end: absoluteEnd
                )
                let words = text.split(separator: " ")

                log.info("ASR segment final channel=\(self.channelLabel, privacy: .public) words=\(words.count, privacy: .public) speaker=\(resolvedSpeaker.storageKey, privacy: .public)")
                await onFinal(MeetingTranscribedSegment(
                    text: text,
                    speaker: resolvedSpeaker,
                    start: absoluteStart,
                    end: absoluteEnd,
                    pauseGeneration: pauseGeneration,
                    words: normalizedWords
                ))
                emittedAnySegment = true
            }

            if !emittedAnySegment {
                log.warning("ASR returned empty channel=\(self.channelLabel, privacy: .public) duration_s=\(duration, privacy: .public)")
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            log.error("ASR error channel=\(self.channelLabel, privacy: .public) speaker=\(self.speaker.storageKey, privacy: .public): \(error.localizedDescription)")
        }
    }

    private func resolvedSpeaker(
        for segment: MeetingTranscriptionSegment,
        absoluteStart: TimeInterval,
        absoluteEnd: TimeInterval
    ) -> MeetingSpeaker {
        Self.resolvedSpeaker(
            configuredSpeaker: speaker,
            segmentSpeaker: segment.speaker,
            diarizer: diarizer,
            start: Float(absoluteStart),
            end: Float(max(absoluteStart, absoluteEnd))
        )
    }

    nonisolated static func resolvedSpeaker(
        configuredSpeaker: MeetingSpeaker,
        segmentSpeaker: MeetingSpeaker?,
        diarizer: (any MeetingSpeakerAttributing)?,
        start: Float,
        end: Float
    ) -> MeetingSpeaker {
        // A fixed channel label ("Them") yields to an attached diarizer: the
        // system channel of a call carries every remote participant.
        if configuredSpeaker.isFixedChannelSpeaker, let diarizer {
            return diarizer.dominantMeetingSpeaker(from: start, to: end, fallback: configuredSpeaker)
        }
        if let resolved = resolvedSpeaker(configuredSpeaker: configuredSpeaker, segmentSpeaker: segmentSpeaker) {
            return resolved
        }
        return diarizer?.dominantMeetingSpeaker(from: start, to: end, fallback: configuredSpeaker)
            ?? configuredSpeaker
    }

    private func boundedOffset(
        _ value: TimeInterval?,
        duration: TimeInterval,
        fallback: TimeInterval
    ) -> TimeInterval {
        let raw = value ?? fallback
        guard raw.isFinite else { return fallback }
        return min(max(0, raw), duration)
    }

    private nonisolated static func normalizeTurnWords(
        _ words: [MeetingTranscribedWord],
        cleanText: String,
        start: TimeInterval,
        end: TimeInterval
    ) -> [MeetingTranscribedWord] {
        guard !words.isEmpty else { return [] }
        let cleanTokens = cleanText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard cleanTokens.count == words.count else {
            return words
        }
        return zip(cleanTokens, words).map { token, word in
            MeetingTranscribedWord(
                text: token,
                startOffset: max(start, word.startOffset),
                endOffset: min(max(start, end), max(word.startOffset, word.endOffset))
            )
        }
    }

    // MARK: - Audio Format Conversion

    /// Extract [Float] samples from an AVAudioPCMBuffer, resampling if needed.
    private func extractSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let sourceFormat = buffer.format
        guard buffer.frameLength > 0 else {
            logExtractionFailure("empty input buffer", format: sourceFormat)
            return nil
        }

        let inputBuffer: AVAudioPCMBuffer
        if sourceFormat.commonFormat == .pcmFormatFloat32 {
            // Fast path: already Float32 at 16kHz (downmixed if multi-channel)
            if sourceFormat.sampleRate == targetFormat.sampleRate {
                guard let mono = MeetingAudioBufferReader.monoSamples(from: buffer) else {
                    logExtractionFailure("unreadable float channel data", format: sourceFormat)
                    return nil
                }
                return mono
            }

            // Downmix multi-channel directly into a fresh mono buffer (with cached format) before resampling
            if sourceFormat.channelCount > 1 {
                guard let monoBuffer = MeetingAudioBufferReader.makeDownmixedMonoBuffer(
                    from: buffer,
                    monoFormat: &scratchMonoFormat
                ) else {
                    logExtractionFailure("unreadable float channel data", format: sourceFormat)
                    return nil
                }
                inputBuffer = monoBuffer
            } else {
                guard MeetingAudioBufferReader.hasReadableStorage(buffer) else {
                    logExtractionFailure("unreadable buffer storage", format: sourceFormat)
                    return nil
                }
                inputBuffer = buffer
            }
        } else {
            guard MeetingAudioBufferReader.hasReadableStorage(buffer) else {
                logExtractionFailure("unreadable buffer storage", format: sourceFormat)
                return nil
            }
            inputBuffer = buffer
        }

        // Slow path: resample via AVAudioConverter
        let inputFormat = inputBuffer.format
        if converter == nil || converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        }
        guard let converter else {
            logExtractionFailure("failed to create AVAudioConverter", format: inputFormat)
            return nil
        }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let frameEstimate = ceil(Double(inputBuffer.frameLength) * ratio)
        guard frameEstimate.isFinite,
              frameEstimate >= 1,
              frameEstimate <= Double(AVAudioFrameCount.max)
        else {
            logExtractionFailure("invalid output frame estimate", format: inputFormat)
            return nil
        }
        let outputFrames = AVAudioFrameCount(frameEstimate)

        let outputBuffer: AVAudioPCMBuffer
        if let existing = scratchOutputBuffer, existing.frameCapacity >= outputFrames {
            outputBuffer = existing
        } else {
            guard let created = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: outputFrames
            ) else {
                logExtractionFailure("failed to allocate output buffer", format: targetFormat)
                return nil
            }
            scratchOutputBuffer = created
            outputBuffer = created
        }
        outputBuffer.frameLength = 0

        var error: NSError?
        let feedState = conversionFeedState
        feedState.consumed = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if feedState.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            feedState.consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if let error {
            log.error("Resample error: \(error.localizedDescription)")
            return nil
        }

        guard outputBuffer.frameLength > 0 else {
            logExtractionFailure("converter produced empty output", format: inputFormat)
            return nil
        }

        guard let channel = outputBuffer.floatChannelData?[0] else {
            logExtractionFailure("missing float channel data after conversion", format: targetFormat)
            return nil
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength)))
    }

    private func logExtractionFailure(_ reason: String, format: AVAudioFormat) {
        log.error(
            "Dropping audio chunk: \(reason, privacy: .public) [format=\(self.formatDescription(format), privacy: .public)]"
        )
    }

    private func formatDescription(_ format: AVAudioFormat) -> String {
        // %.0f, not Int(_:): this describes rejected formats, and Int(_:)
        // traps on a NaN or infinite sample rate.
        "\(String(format: "%.0f", format.sampleRate))Hz/\(format.channelCount)ch/\(format.commonFormat.rawValue)"
    }
}

private final class ConversionFeedState {
    var consumed = false
}
