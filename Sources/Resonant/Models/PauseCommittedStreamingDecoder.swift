import Accelerate
import Foundation
import os

struct PauseCommittedStreamingPolicy: Sendable, Equatable {
    static let sampleRate = 16_000
    static let frameSize = 320 // 20 ms at 16 kHz

    var firstCommitMinSamples: Int = 5 * sampleRate
    var subsequentCommitMinSamples: Int = 4 * sampleRate
    var minPauseDurationSamples: Int = 11_200 // 700 ms sustained silence
    var minMarginSamples: Int = 4_800 // 300 ms silence kept on both sides of cut
    var hardMaxPendingSamples: Int = 28 * sampleRate
    var hardSplitMaxChunkSamples: Int = 24 * sampleRate
    var minimumPreviewSamples: Int = sampleRate
    var initialPreviewDelaySeconds: TimeInterval = 1.0
    var previewIntervalSeconds: TimeInterval = 2.0
    var previewWindowSamples: Int = 6 * sampleRate
}

enum PauseCommittedStreamingRejection: Error, Equatable {
    case emptyVoicedSegment
    case pendingLimitExceededWhileBusy
}

/// Shared pause-committed speculative streaming decoder engine.
///
/// Decodes and commits completed speech segments on sustained intra-dictation pauses
/// while recording, leaving only the uncommitted tail (or zero ASR work when paused
/// before release) for key-release `finish()`. Short utterances with no sustained pause
/// fall through on the single-pass `fullRecording` path.
actor PauseCommittedStreamingDecoder: DictationStreamingDecoder {

    enum DecodePhase: Sendable, Equatable {
        case fullRecording
        case commitPrefix
        case tail
        case preview
    }

    struct DecodeRequest: Sendable {
        let samples: [Float]
        let preparedInput: TranscriberAudioSupport.PreparedInput?
        let durationSeconds: Double
        let detectedLanguageSoFar: String?
        let phase: DecodePhase
    }

    struct DecodeResult: Sendable {
        let text: String
        let detectedLanguage: String?
        let tokenTimings: [TranscriptTokenTiming]
        let boostAudit: VocabularyBoostAudit?

        init(
            text: String,
            detectedLanguage: String?,
            tokenTimings: [TranscriptTokenTiming],
            boostAudit: VocabularyBoostAudit? = nil
        ) {
            self.text = text
            self.detectedLanguage = detectedLanguage
            self.tokenTimings = tokenTimings
            self.boostAudit = boostAudit
        }
    }

    typealias DecodeSegment = @Sendable (DecodeRequest) async throws -> DecodeResult
    typealias MeetingBusyCheck = @Sendable () async -> Bool
    typealias LivePreviewAllowedCheck = @Sendable () -> Bool

    private let policy: PauseCommittedStreamingPolicy
    private let decodeSegment: DecodeSegment
    private let isMeetingBusy: MeetingBusyCheck
    private let isLivePreviewSystemAllowed: LivePreviewAllowedCheck
    private let uptimeProvider: @Sendable () -> TimeInterval

    private struct FinishAndPreviewState: Sendable {
        var isFinishing = false
        var rollingPreviewEnabled: Bool
        var previewTask: Task<DecodeResult, Error>?
    }

    private var pendingSamples: [Float] = []
    private var totalReceivedSamples = 0
    private var committedSampleOffset = 0
    private var committedTexts: [String] = []
    private var committedTimings: [TranscriptTokenTiming] = []
    private var committedAudits: [VocabularyBoostAudit] = []
    private var pendingPreviewTranscript = DictationPreviewTranscript()
    private var detectedLanguage: String?
    private var invalidationError: PauseCommittedStreamingRejection?

    private var nextScanFrameIndex = 0
    private var voicedFramesSeen = 0
    private var consecutiveSilentFrames = 0
    private var lastVoicedSampleInPending = 0
    private var noiseFloorRMS: Float = 0.002

    private var streamStartedUptime: TimeInterval?
    private var lastPreviewCompletedUptime: TimeInterval?
    private var lastPreviewDecodeDurationSeconds: TimeInterval = 0
    private var lastPreviewTailText = ""
    private var rollingPreviewEmissions = 0
    private var isCancelled = false

    private let stateLock: OSAllocatedUnfairLock<FinishAndPreviewState>

    init(
        policy: PauseCommittedStreamingPolicy = PauseCommittedStreamingPolicy(),
        emitRollingPreview: Bool,
        decodeSegment: @escaping DecodeSegment,
        isMeetingBusy: @escaping MeetingBusyCheck,
        isLivePreviewSystemAllowed: @escaping LivePreviewAllowedCheck = {
            SystemLoadLevel.resolve(
                thermalState: ProcessInfo.processInfo.thermalState,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
            ).allowsLiveTranscriptPreview
        },
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.policy = policy
        self.decodeSegment = decodeSegment
        self.isMeetingBusy = isMeetingBusy
        self.isLivePreviewSystemAllowed = isLivePreviewSystemAllowed
        self.uptimeProvider = uptimeProvider
        self.stateLock = OSAllocatedUnfairLock(
            initialState: FinishAndPreviewState(
                isFinishing: false,
                rollingPreviewEnabled: emitRollingPreview,
                previewTask: nil
            )
        )
    }

    nonisolated func prepareForFinish() async {
        let task = stateLock.withLock { state -> Task<DecodeResult, Error>? in
            state.isFinishing = true
            let existing = state.previewTask
            state.previewTask = nil
            return existing
        }
        task?.cancel()
    }

    nonisolated func setRollingPreviewEnabled(_ enabled: Bool) {
        let task = stateLock.withLock { state -> Task<DecodeResult, Error>? in
            state.rollingPreviewEnabled = enabled
            guard !enabled else { return nil }
            let existing = state.previewTask
            state.previewTask = nil
            return existing
        }
        task?.cancel()
    }

    func append(_ samples: [Float]) async throws -> String {
        guard !isCancelled else { throw CancellationError() }
        if let invalidationError { throw invalidationError }
        guard !samples.isEmpty else {
            let allowPreview = stateLock.withLock { $0.rollingPreviewEnabled && !$0.isFinishing }
            return currentDisplayText(tail: allowPreview ? lastPreviewTailText : "")
        }

        if streamStartedUptime == nil {
            streamStartedUptime = uptimeProvider()
        }
        pendingSamples.append(contentsOf: samples)
        totalReceivedSamples += samples.count
        if stateLock.withLock({ $0.isFinishing }) {
            return currentDisplayText(tail: "")
        }
        scanPendingPauseFrames()

        let committedNow = try await commitPauseSegmentIfReady()
        guard !isCancelled else { throw CancellationError() }
        if let invalidationError { throw invalidationError }

        if committedNow {
            let allowPreview = stateLock.withLock { $0.rollingPreviewEnabled && !$0.isFinishing }
            if !allowPreview {
                lastPreviewTailText = ""
            }
            return currentDisplayText(tail: allowPreview ? lastPreviewTailText : "")
        }

        if stateLock.withLock({ $0.rollingPreviewEnabled && !$0.isFinishing }),
           let previewTail = try await decodeRollingPreviewIfDue() {
            guard stateLock.withLock({ $0.rollingPreviewEnabled && !$0.isFinishing }) else {
                lastPreviewTailText = ""
                return currentDisplayText(tail: "")
            }
            lastPreviewTailText = previewTail
            return currentDisplayText(tail: previewTail)
        }

        let allowPreview = stateLock.withLock { $0.rollingPreviewEnabled && !$0.isFinishing }
        if !allowPreview {
            lastPreviewTailText = ""
        }
        return currentDisplayText(tail: allowPreview ? lastPreviewTailText : "")
    }

    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription {
        guard !isCancelled else { throw CancellationError() }
        if let invalidationError { throw invalidationError }
        await prepareForFinish()
        if !remainingSamples.isEmpty {
            if streamStartedUptime == nil {
                streamStartedUptime = uptimeProvider()
            }
            pendingSamples.append(contentsOf: remainingSamples)
            totalReceivedSamples += remainingSamples.count
        }
        return try await finish()
    }

    func finish() async throws -> DetailedTranscription {
        guard !isCancelled else { throw CancellationError() }
        if let invalidationError { throw invalidationError }
        await prepareForFinish()
        try Task.checkCancellation()

        if committedSampleOffset == 0 {
            let prepared = try TranscriberAudioSupport.preparedInput(pendingSamples)
            let rawDurationSeconds = Double(prepared.originalSampleCount) / Double(PauseCommittedStreamingPolicy.sampleRate)
            let result = try await decodeSegment(
                DecodeRequest(
                    samples: prepared.preparedSamples,
                    preparedInput: prepared,
                    durationSeconds: rawDurationSeconds,
                    detectedLanguageSoFar: detectedLanguage,
                    phase: .fullRecording
                )
            )
            return DetailedTranscription(
                text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                tokenTimings: result.tokenTimings,
                boostAudit: result.boostAudit
            )
        }

        if pendingSamples.isEmpty || CohereTranscribe2Adapter.isSilentAudio(pendingSamples) {
            return DetailedTranscription(
                text: CohereTranscribe2Adapter.joinChunkTexts(committedTexts),
                tokenTimings: committedTimings,
                boostAudit: Self.mergedBoostAudit(committedAudits)
            )
        }

        let tailHasVoicedSpeech = containsSubstantialVoicedSpeech(pendingSamples)
        let preparedTail = try TranscriberAudioSupport.preparedInput(pendingSamples)
        let tailDurationSeconds = Double(preparedTail.originalSampleCount) / Double(PauseCommittedStreamingPolicy.sampleRate)
        let tailResult = try await decodeSegment(
            DecodeRequest(
                samples: preparedTail.preparedSamples,
                preparedInput: preparedTail,
                durationSeconds: tailDurationSeconds,
                detectedLanguageSoFar: detectedLanguage,
                phase: .tail
            )
        )
        let trimmedTailText = tailResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTailText.isEmpty && tailHasVoicedSpeech {
            invalidationError = .emptyVoicedSegment
            pendingSamples.removeAll(keepingCapacity: false)
            throw PauseCommittedStreamingRejection.emptyVoicedSegment
        }
        var allTexts = committedTexts
        if !trimmedTailText.isEmpty {
            allTexts.append(trimmedTailText)
        }
        var allAudits = committedAudits
        if let tailAudit = tailResult.boostAudit {
            allAudits.append(tailAudit)
        }

        let combinedTimings = Self.mergeTimings(
            committed: committedTimings,
            tail: tailResult.tokenTimings,
            tailOffsetSeconds: Double(committedSampleOffset) / Double(PauseCommittedStreamingPolicy.sampleRate)
        )

        return DetailedTranscription(
            text: CohereTranscribe2Adapter.joinChunkTexts(allTexts),
            tokenTimings: combinedTimings,
            boostAudit: Self.mergedBoostAudit(allAudits)
        )
    }

    func cancel() async {
        isCancelled = true
        await prepareForFinish()
        pendingSamples.removeAll(keepingCapacity: false)
        committedTexts.removeAll(keepingCapacity: false)
        committedTimings.removeAll(keepingCapacity: false)
        committedAudits.removeAll(keepingCapacity: false)
        pendingPreviewTranscript = DictationPreviewTranscript()
        lastPreviewTailText = ""
    }

    func metricsSnapshot() -> (
        committedChunks: Int,
        committedSamples: Int,
        pendingSamples: Int,
        rollingPreviewEmissions: Int
    ) {
        (committedTexts.count, committedSampleOffset, pendingSamples.count, rollingPreviewEmissions)
    }

    // MARK: - Incremental Pause Tracking & Chunk Commits

    private func scanPendingPauseFrames() {
        let frameSize = PauseCommittedStreamingPolicy.frameSize
        while (nextScanFrameIndex + 1) * frameSize <= pendingSamples.count {
            let start = nextScanFrameIndex * frameSize
            let stats = Self.frameStats(pendingSamples, start: start, count: frameSize)
            let voicedThreshold = max(Float(0.008), noiseFloorRMS * 3.5)
            let silentRMSThreshold = max(Float(0.004), noiseFloorRMS * 2.2)

            if stats.rms >= voicedThreshold {
                voicedFramesSeen += 1
                consecutiveSilentFrames = 0
                lastVoicedSampleInPending = start + frameSize
            } else if stats.rms < silentRMSThreshold && stats.peak < 0.018 {
                consecutiveSilentFrames += 1
                let updatedFloor = noiseFloorRMS * 0.9 + stats.rms * 0.1
                noiseFloorRMS = min(0.004, max(0.0005, updatedFloor))
            } else {
                consecutiveSilentFrames = 0
            }
            nextScanFrameIndex += 1
        }
    }

    private func containsSubstantialVoicedSpeech(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        let voicedThreshold = max(Float(0.008), noiseFloorRMS * 3.5)
        let frameSize = PauseCommittedStreamingPolicy.frameSize
        var consecutiveVoiced = 0
        var maxConsecutiveVoiced = 0
        var totalVoiced = 0
        var offset = 0
        while offset < samples.count {
            let count = min(frameSize, samples.count - offset)
            let stats = Self.frameStats(samples, start: offset, count: count)
            if stats.rms >= voicedThreshold {
                consecutiveVoiced += 1
                totalVoiced += 1
                if consecutiveVoiced > maxConsecutiveVoiced {
                    maxConsecutiveVoiced = consecutiveVoiced
                }
            } else {
                consecutiveVoiced = 0
            }
            offset += count
        }
        // Require >= 120 ms continuous voiced energy or >= 240 ms total voiced frames
        // so a 40–60 ms mechanical key-release thud does not discard committed speech.
        return maxConsecutiveVoiced >= 6 || totalVoiced >= 12
    }

    private func commitPauseSegmentIfReady() async throws -> Bool {
        if await isMeetingBusy() {
            if pendingSamples.count >= policy.hardMaxPendingSamples {
                invalidationError = .pendingLimitExceededWhileBusy
                pendingSamples.removeAll(keepingCapacity: false)
                throw PauseCommittedStreamingRejection.pendingLimitExceededWhileBusy
            }
            return false
        }
        guard !isCancelled else { return false }

        let minRequiredSamples = committedTexts.isEmpty
            ? policy.firstCommitMinSamples
            : policy.subsequentCommitMinSamples
        let silentRunSamples = consecutiveSilentFrames * PauseCommittedStreamingPolicy.frameSize

        if voicedFramesSeen >= 5,
           pendingSamples.count >= minRequiredSamples,
           silentRunSamples >= policy.minPauseDurationSamples {
            let midpointCut = pendingSamples.count - (silentRunSamples / 2)
            let earliestCut = lastVoicedSampleInPending + policy.minMarginSamples
            let latestCut = pendingSamples.count - policy.minMarginSamples
            if earliestCut <= latestCut {
                let cutPoint = min(latestCut, max(earliestCut, midpointCut))
                if cutPoint >= policy.minMarginSamples {
                    try await decodeAndCommitPrefix(sampleCount: cutPoint)
                    return true
                }
            }
        }

        if pendingSamples.count >= policy.hardMaxPendingSamples {
            let ranges = CohereTranscribe2Adapter.splitAudioRanges(
                samples: pendingSamples,
                maxChunkSamples: policy.hardSplitMaxChunkSamples,
                sampleRate: PauseCommittedStreamingPolicy.sampleRate
            )
            if let firstRange = ranges.first, firstRange.upperBound < pendingSamples.count {
                try await decodeAndCommitPrefix(sampleCount: firstRange.upperBound)
                return true
            }
            invalidationError = .pendingLimitExceededWhileBusy
            pendingSamples.removeAll(keepingCapacity: false)
            throw PauseCommittedStreamingRejection.pendingLimitExceededWhileBusy
        }

        return false
    }

    private func decodeAndCommitPrefix(sampleCount: Int) async throws {
        guard sampleCount > 0, sampleCount <= pendingSamples.count else { return }
        let chunkSamples = Array(pendingSamples[0..<sampleCount])
        let chunkHasVoicedSpeech = containsSubstantialVoicedSpeech(chunkSamples)
        let offsetSeconds = Double(committedSampleOffset) / Double(PauseCommittedStreamingPolicy.sampleRate)

        pendingSamples.removeFirst(sampleCount)
        committedSampleOffset += sampleCount
        let committedCutoffSeconds = Double(committedSampleOffset) / Double(PauseCommittedStreamingPolicy.sampleRate)
        pendingPreviewTranscript.dropWords(before: committedCutoffSeconds)
        lastPreviewTailText = pendingPreviewTranscript.text
        resetPauseTrackerForRemainingTail()

        let chunkDuration = Double(chunkSamples.count) / Double(PauseCommittedStreamingPolicy.sampleRate)
        let result = try await decodeSegment(
            DecodeRequest(
                samples: chunkSamples,
                preparedInput: nil,
                durationSeconds: chunkDuration,
                detectedLanguageSoFar: detectedLanguage,
                phase: .commitPrefix
            )
        )

        if detectedLanguage == nil {
            detectedLanguage = result.detectedLanguage
        }
        let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && chunkHasVoicedSpeech {
            invalidationError = .emptyVoicedSegment
            pendingSamples.removeAll(keepingCapacity: false)
            pendingPreviewTranscript = DictationPreviewTranscript()
            lastPreviewTailText = ""
            throw PauseCommittedStreamingRejection.emptyVoicedSegment
        }
        if !trimmed.isEmpty {
            committedTexts.append(trimmed)
        }
        if let boostAudit = result.boostAudit {
            committedAudits.append(boostAudit)
        }
        committedTimings = Self.mergeTimings(
            committed: committedTimings,
            tail: result.tokenTimings,
            tailOffsetSeconds: offsetSeconds
        )
    }

    private func resetPauseTrackerForRemainingTail() {
        nextScanFrameIndex = 0
        voicedFramesSeen = 0
        consecutiveSilentFrames = 0
        lastVoicedSampleInPending = 0
        scanPendingPauseFrames()
    }

    // MARK: - Rolling Preview (Aborted Immediately on Finish)

    private func decodeRollingPreviewIfDue() async throws -> String? {
        guard totalReceivedSamples >= policy.minimumPreviewSamples else { return nil }
        guard stateLock.withLock({ !$0.isFinishing && $0.rollingPreviewEnabled }) else { return nil }
        guard isLivePreviewSystemAllowed() else { return nil }
        guard !(await isMeetingBusy()) else { return nil }
        guard !isCancelled, stateLock.withLock({ !$0.isFinishing && $0.rollingPreviewEnabled }) else { return nil }

        let now = uptimeProvider()
        if let lastCompleted = lastPreviewCompletedUptime {
            let requiredDelay = max(policy.previewIntervalSeconds, lastPreviewDecodeDurationSeconds * 9.0)
            guard now - lastCompleted >= requiredDelay else { return nil }
        } else {
            let started = streamStartedUptime ?? now
            guard now - started >= policy.initialPreviewDelaySeconds else { return nil }
        }

        let pendingCountAtStart = pendingSamples.count
        let committedOffsetAtStart = committedSampleOffset
        let previewSamples = Array(pendingSamples.suffix(policy.previewWindowSamples))
        guard previewSamples.count >= policy.minimumPreviewSamples else { return nil }
        let windowStartSeconds = Double(committedOffsetAtStart + (pendingCountAtStart - previewSamples.count))
            / Double(PauseCommittedStreamingPolicy.sampleRate)
        let rawDurationSeconds = Double(previewSamples.count) / Double(PauseCommittedStreamingPolicy.sampleRate)
        let decodeSegment = self.decodeSegment
        let request = DecodeRequest(
            samples: previewSamples,
            preparedInput: nil,
            durationSeconds: rawDurationSeconds,
            detectedLanguageSoFar: detectedLanguage,
            phase: .preview
        )

        let startedAt = uptimeProvider()
        let task: Task<DecodeResult, Error>? = stateLock.withLock { state in
            guard !state.isFinishing, state.rollingPreviewEnabled else { return nil }
            let created = Task {
                try Task.checkCancellation()
                return try await decodeSegment(request)
            }
            state.previewTask = created
            return created
        }
        guard let task else { return nil }
        defer { stateLock.withLock { $0.previewTask = nil } }

        let result: DecodeResult
        do {
            result = try await task.value
        } catch is CancellationError {
            return nil
        }

        guard !isCancelled,
              committedSampleOffset == committedOffsetAtStart,
              stateLock.withLock({ !$0.isFinishing && $0.rollingPreviewEnabled }) else {
            return nil
        }

        let finishedAt = uptimeProvider()
        lastPreviewCompletedUptime = finishedAt
        lastPreviewDecodeDurationSeconds = max(0, finishedAt - startedAt)

        let tokens = result.tokenTimings
        let trimmedRawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let updatedPreview: String
        if !tokens.isEmpty {
            updatedPreview = pendingPreviewTranscript.update(tokens: tokens, windowStart: windowStartSeconds)
        } else if pendingPreviewTranscript.text.isEmpty && pendingCountAtStart <= policy.previewWindowSamples {
            updatedPreview = trimmedRawText
        } else {
            updatedPreview = pendingPreviewTranscript.text
        }
        if !updatedPreview.isEmpty && (!tokens.isEmpty || !trimmedRawText.isEmpty) {
            rollingPreviewEmissions += 1
        }
        return updatedPreview
    }

    // MARK: - Helpers

    private func currentDisplayText(tail: String) -> String {
        let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTail.isEmpty {
            return CohereTranscribe2Adapter.joinChunkTexts(committedTexts)
        }
        return CohereTranscribe2Adapter.joinChunkTexts(committedTexts + [trimmedTail])
    }

    static func mergedBoostAudit(_ audits: [VocabularyBoostAudit]) -> VocabularyBoostAudit? {
        guard !audits.isEmpty else { return nil }
        if audits.count == 1 { return audits[0] }
        return VocabularyBoostAudit(decisions: audits.flatMap(\.decisions))
    }

    private static func mergeTimings(
        committed: [TranscriptTokenTiming],
        tail: [TranscriptTokenTiming],
        tailOffsetSeconds: TimeInterval
    ) -> [TranscriptTokenTiming] {
        guard !tail.isEmpty else { return committed }
        guard !committed.isEmpty else {
            return tail.map {
                TranscriptTokenTiming(
                    token: $0.token,
                    startTime: $0.startTime + tailOffsetSeconds,
                    endTime: $0.endTime + tailOffsetSeconds
                )
            }
        }
        var merged = committed
        let lastCommittedTrimmed = committed.last?.token.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for (idx, timing) in tail.enumerated() {
            var tokenText = timing.token
            if idx == 0 {
                let trimmedFirst = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                let needsSpace = CohereTranscribe2Adapter.shouldInsertSpace(
                    between: lastCommittedTrimmed,
                    and: trimmedFirst
                )
                tokenText = needsSpace ? " \(trimmedFirst)" : trimmedFirst
            }
            merged.append(
                TranscriptTokenTiming(
                    token: tokenText,
                    startTime: timing.startTime + tailOffsetSeconds,
                    endTime: timing.endTime + tailOffsetSeconds
                )
            )
        }
        return merged
    }

    private static func frameStats(_ samples: [Float], start: Int, count: Int) -> (rms: Float, peak: Float) {
        var meanSquare: Float = 0
        var maxMag: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let ptr = base + start
            vDSP_measqv(ptr, 1, &meanSquare, vDSP_Length(count))
            vDSP_maxmgv(ptr, 1, &maxMag, vDSP_Length(count))
        }
        let rms = meanSquare.isFinite ? sqrt(max(0, meanSquare)) : 0
        let peak = maxMag.isFinite ? maxMag : 0
        return (rms, peak)
    }
}
