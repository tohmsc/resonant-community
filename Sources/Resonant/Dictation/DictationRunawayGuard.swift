@preconcurrency import AVFoundation
import Foundation
import os

/// Watches an active dictation or command capture for unattended runaway
/// conditions (sustained silence after an accidental toggle, or an extreme
/// wall-clock duration) without interrupting deliberate long dictations.
///
/// Pure state machine driven by `AudioRecorder`'s normalized `0...1` level ticks
/// (~10 Hz, linear in dB via `(dB + 60) / 60`) and monotonic `systemUptime`.
struct DictationRunawayGuard: Sendable, Equatable {
    enum TriggerReason: String, Sendable, Equatable {
        case initialSilence = "runaway_silence_no_speech"
        case sustainedSilence = "runaway_sustained_silence"
        case maxDuration = "runaway_max_duration"

        /// Whether spoken audio was detected before this trigger fired and
        /// should be preserved to History (without auto-pasting) for dictation
        /// captures rather than discarded.
        var shouldPreserveSpeechForDictation: Bool {
            switch self {
            case .initialSilence:
                return false
            case .sustainedSilence, .maxDuration:
                return true
            }
        }

        func noticeTitle(savedToHistory: Bool) -> String {
            if savedToHistory {
                return "Recording saved to History"
            }
            switch self {
            case .initialSilence, .sustainedSilence:
                return "Recording stopped"
            case .maxDuration:
                return "Recording limit reached"
            }
        }

        var noticeDetail: String {
            switch self {
            case .initialSilence:
                return "No voice detected for 1 minute"
            case .sustainedSilence:
                return "Stopped after 3 minutes of silence"
            case .maxDuration:
                return "Stopped after 2 hours to protect your session"
            }
        }
    }

    enum Evaluation: Sendable, Equatable {
        case active
        case warning(reason: TriggerReason, secondsRemaining: Int)
        case trigger(reason: TriggerReason)
    }

    struct Configuration: Sendable, Equatable {
        /// Auto-cancel when no speech has ever been detected since capture start.
        let initialSilenceTimeout: TimeInterval
        /// Show countdown hint this many seconds before `initialSilenceTimeout`.
        let initialSilenceWarningLead: TimeInterval
        /// Auto-stop (saving dictation to History without auto-paste) after
        /// continuous silence following detected speech.
        let sustainedSilenceTimeout: TimeInterval
        /// Show countdown hint this many seconds before `sustainedSilenceTimeout`.
        let sustainedSilenceWarningLead: TimeInterval
        /// Absolute wall-clock ceiling protecting against multi-hour room/TV audio.
        let maxDuration: TimeInterval
        /// Show countdown hint this many seconds before `maxDuration`.
        let maxDurationWarningLead: TimeInterval
        /// Minimum normalized level (`(dB + 60) / 60`) that can count as speech
        /// (~ -57 dB). Prevents digital silence or ultra-quiet hiss from firing.
        let minimumSpeechLevel: Float
        /// Minimum level rise above the rolling noise floor (~5.4 dB).
        let speechMarginAboveFloor: Float
        /// Minimum short-window dynamic range (~7.8 dB) for continuous speech
        /// over a loud room bed where syllables dip less cleanly to silence.
        let speechDynamicsThreshold: Float
        /// Minimum number of consecutive active ticks (~400 ms at 10 Hz) with
        /// no quiet gaps required to classify audio as speech. Rejects isolated
        /// and intermittent keyboard clicks.
        let requiredConsecutiveActiveTicks: Int
        /// Minimum spacing between counted consecutive ticks so duplicate ticks
        /// at the same timestamp cannot satisfy the consecutive count.
        let minimumActiveTickSpacingSeconds: TimeInterval
        /// Maximum gap between two active ticks that still counts as one
        /// continuous voiced span (accommodates 10 Hz timer jitter while
        /// breaking on longer pauses between typing clicks).
        let maximumConsecutiveTickGapSeconds: TimeInterval

        static let `default` = Configuration(
            initialSilenceTimeout: 60,
            initialSilenceWarningLead: 15,
            sustainedSilenceTimeout: 180,
            sustainedSilenceWarningLead: 30,
            maxDuration: 7_200,
            maxDurationWarningLead: 60,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )
    }

    private static let floorWindowCapacity = 30 // ~3 s at 10 Hz
    private static let shortWindowCapacity = 20 // ~2 s at 10 Hz
    private static let shortVoicedBurstMinTicks = 3 // ~300 ms spoken monosyllable
    private static let recurringShortBurstsRequired = 2
    private static let recurringShortBurstWindowSeconds: TimeInterval = 4.0

    let startedUptime: TimeInterval
    let configuration: Configuration
    /// Peak normalized level (`0...1`) observed in pre-roll or startup audio
    /// before the watchdog armed. Evaluated against the post-arm noise floor at
    /// initial-silence expiry so a short spoken phrase captured during pre-roll
    /// routes to non-pasting finalization instead of being discarded.
    let preArmPeakLevel: Float

    private(set) var hasDetectedSpeech = false
    /// True if elevated audio ticks arrived while speech detection was
    /// suppressed for active keyboard typing. Prevents the initial-silence
    /// trigger from blindly discarding a recording where the user spoke while
    /// typing; the caller routes such captures through non-pasting finalization
    /// so genuine speech is saved to History while pure typing noise is dropped.
    private(set) var hadSuppressedAudioAboveFloor = false
    /// True if any post-arm audio tick rose above the noise floor even when it
    /// did not reach `requiredConsecutiveActiveTicks` (e.g. a brief "yes").
    /// The 4-tick rule still governs whether to extend the 60s timeout, while
    /// this flag ensures a brief word routes to non-pasting finalization
    /// instead of destructive cancellation.
    private(set) var hadPostArmAudioAboveFloor = false
    /// Loudest normalized level observed across pre-arm and post-arm audio so a
    /// brief word spoken on the very first meter ticks (before the noise floor
    /// settles) is compared against the settled room floor at timeout.
    private(set) var maxObservedLevel: Float
    /// Irreversibly latched once the rolling floor settles low enough that
    /// `maxObservedLevel` exceeds the speech margin, so a rising background
    /// noise floor later in the capture cannot reverse a preservation decision.
    private(set) var hasLatchedPeakAudioAboveFloor = false
    private(set) var lastSpeechUptime: TimeInterval?
    private(set) var lastObservedUptime: TimeInterval
    private var lastTranscriptText: String?
    private var floorSamples: [Float] = []
    private var shortSamples: [Float] = []
    private var consecutiveActiveTicks = 0
    private var lastActiveTickUptime: TimeInterval?
    private var countedCurrentShortBurst = false
    private var recentShortBurstUptimes: [TimeInterval] = []

    init(
        startedUptime: TimeInterval,
        configuration: Configuration = .default,
        preArmPeakLevel: Float = 0
    ) {
        let sanitizedStart = startedUptime.isFinite ? startedUptime : 0
        let sanitizedPreArm = Self.sanitizeLevel(preArmPeakLevel)
        self.startedUptime = sanitizedStart
        self.lastObservedUptime = sanitizedStart
        self.configuration = configuration
        self.preArmPeakLevel = sanitizedPreArm
        self.maxObservedLevel = sanitizedPreArm
    }

    /// Marks spoken content decoded by streaming/live transcript preview so a
    /// capture that already produced words (for example during pre-roll) cannot
    /// be discarded as initial silence. Only advances `lastSpeechUptime` when
    /// the decoded text actually changes so repeated unchanged batch previews
    /// during silence cannot keep the microphone open past the sustained-silence
    /// timeout.
    mutating func noteTranscriptSpeech(_ text: String, at uptime: TimeInterval) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, uptime.isFinite else { return }
        let sampleUptime = max(startedUptime, lastObservedUptime, uptime)
        lastObservedUptime = sampleUptime
        hasDetectedSpeech = true
        if lastTranscriptText != normalized {
            lastTranscriptText = normalized
            lastSpeechUptime = sampleUptime
        } else if lastSpeechUptime == nil {
            lastSpeechUptime = sampleUptime
        }
    }

    var hasPreArmAudioAboveFloor: Bool {
        let baseline = rollingNoiseFloor()
        return preArmPeakLevel >= configuration.minimumSpeechLevel
            && preArmPeakLevel >= baseline + configuration.speechMarginAboveFloor
    }

    /// Merges the live capture sink's peak level into `maxObservedLevel` and
    /// irreversibly latches preservation whenever the peak exceeds the current
    /// rolling noise floor, so a later rising floor cannot flip a "saving"
    /// capture back to destructive cancellation.
    mutating func observeSinkPeak(_ rawSinkPeakLevel: Float) {
        let peak = Self.sanitizeLevel(rawSinkPeakLevel)
        maxObservedLevel = max(maxObservedLevel, peak)
        let noiseFloor = rollingNoiseFloor()
        if maxObservedLevel >= configuration.minimumSpeechLevel,
           maxObservedLevel >= noiseFloor + configuration.speechMarginAboveFloor {
            hasLatchedPeakAudioAboveFloor = true
        }
    }

    var hasPeakAudioAboveFloor: Bool {
        hasPeakAudioAboveFloor(includingPeak: maxObservedLevel)
    }

    func hasPeakAudioAboveFloor(includingPeak candidatePeak: Float) -> Bool {
        let baseline = rollingNoiseFloor()
        let peak = max(maxObservedLevel, Self.sanitizeLevel(candidatePeak))
        return peak >= configuration.minimumSpeechLevel
            && peak >= baseline + configuration.speechMarginAboveFloor
    }

    func shouldPreserveSpeechForDictation(
        for reason: TriggerReason,
        currentSinkPeakLevel: Float = 0
    ) -> Bool {
        reason.shouldPreserveSpeechForDictation
            || hadSuppressedAudioAboveFloor
            || hadPostArmAudioAboveFloor
            || hasLatchedPeakAudioAboveFloor
            || hasPeakAudioAboveFloor(includingPeak: currentSinkPeakLevel)
    }

    mutating func recordLevel(
        _ rawLevel: Float,
        at uptime: TimeInterval,
        suppressSpeechDetection: Bool = false
    ) {
        guard uptime.isFinite else { return }
        let sampleUptime = max(startedUptime, lastObservedUptime, uptime)
        lastObservedUptime = sampleUptime

        let level = Self.sanitizeLevel(rawLevel)
        maxObservedLevel = max(maxObservedLevel, level)

        if suppressSpeechDetection {
            let baseline = rollingNoiseFloor()
            if level >= configuration.minimumSpeechLevel,
               level >= baseline + configuration.speechMarginAboveFloor {
                hadSuppressedAudioAboveFloor = true
            }
            consecutiveActiveTicks = 0
            lastActiveTickUptime = nil
            countedCurrentShortBurst = false
            return
        }

        appendSample(level, to: &floorSamples, capacity: Self.floorWindowCapacity)
        appendSample(level, to: &shortSamples, capacity: Self.shortWindowCapacity)

        let noiseFloor = rollingNoiseFloor()
        if maxObservedLevel >= configuration.minimumSpeechLevel,
           maxObservedLevel >= noiseFloor + configuration.speechMarginAboveFloor {
            hasLatchedPeakAudioAboveFloor = true
        }
        let shortBounds = shortWindowBounds()
        let risesAboveFloor = level >= noiseFloor + configuration.speechMarginAboveFloor
        let hasDynamicSpeechOverBed = (shortBounds.max - shortBounds.min) >= configuration.speechDynamicsThreshold
            && level >= shortBounds.min + configuration.speechMarginAboveFloor

        let isActiveTick = level >= configuration.minimumSpeechLevel
            && (risesAboveFloor || hasDynamicSpeechOverBed)

        guard isActiveTick else {
            consecutiveActiveTicks = 0
            lastActiveTickUptime = nil
            countedCurrentShortBurst = false
            return
        }
        hadPostArmAudioAboveFloor = true

        if let previous = lastActiveTickUptime {
            let delta = sampleUptime - previous
            if delta < configuration.minimumActiveTickSpacingSeconds {
                return
            }
            if delta > configuration.maximumConsecutiveTickGapSeconds {
                consecutiveActiveTicks = 1
                countedCurrentShortBurst = false
            } else {
                consecutiveActiveTicks += 1
            }
        } else {
            consecutiveActiveTicks = 1
            countedCurrentShortBurst = false
        }
        lastActiveTickUptime = sampleUptime

        // Recurring ~300 ms voiced bursts (e.g. dictating "one, two, three"
        // with brief pauses) register as speech while rejecting 1-2 tick
        // keyboard clicks and isolated non-speech bumps.
        if consecutiveActiveTicks >= Self.shortVoicedBurstMinTicks, !countedCurrentShortBurst {
            countedCurrentShortBurst = true
            recentShortBurstUptimes.append(sampleUptime)
            recentShortBurstUptimes.removeAll {
                sampleUptime - $0 > Self.recurringShortBurstWindowSeconds
            }
            if hasDetectedSpeech || recentShortBurstUptimes.count >= Self.recurringShortBurstsRequired {
                hasDetectedSpeech = true
                lastSpeechUptime = sampleUptime
            }
        }

        if consecutiveActiveTicks >= max(1, configuration.requiredConsecutiveActiveTicks) {
            hasDetectedSpeech = true
            lastSpeechUptime = sampleUptime
        }
    }

    func evaluate(at uptime: TimeInterval) -> Evaluation {
        let effectiveUptime: TimeInterval
        if uptime.isFinite {
            effectiveUptime = max(startedUptime, lastObservedUptime, uptime)
        } else {
            effectiveUptime = lastObservedUptime
        }

        let totalElapsed = max(0, effectiveUptime - startedUptime)
        let silenceOrigin = lastSpeechUptime ?? startedUptime
        let silenceElapsed = max(0, effectiveUptime - silenceOrigin)

        let silenceTimeout = hasDetectedSpeech
            ? configuration.sustainedSilenceTimeout
            : configuration.initialSilenceTimeout
        let silenceWarningLead = hasDetectedSpeech
            ? configuration.sustainedSilenceWarningLead
            : configuration.initialSilenceWarningLead
        let silenceReason: TriggerReason = hasDetectedSpeech ? .sustainedSilence : .initialSilence

        if configuration.maxDuration > 0, totalElapsed >= configuration.maxDuration {
            return .trigger(reason: .maxDuration)
        }
        if silenceTimeout > 0, silenceElapsed >= silenceTimeout {
            return .trigger(reason: silenceReason)
        }

        var earliestWarning: (reason: TriggerReason, remaining: TimeInterval)?

        if configuration.maxDuration > 0, configuration.maxDurationWarningLead > 0 {
            let remaining = configuration.maxDuration - totalElapsed
            if remaining <= configuration.maxDurationWarningLead {
                earliestWarning = (.maxDuration, remaining)
            }
        }

        if silenceTimeout > 0, silenceWarningLead > 0 {
            let remaining = silenceTimeout - silenceElapsed
            if remaining <= silenceWarningLead {
                if let current = earliestWarning {
                    if remaining < current.remaining {
                        earliestWarning = (silenceReason, remaining)
                    }
                } else {
                    earliestWarning = (silenceReason, remaining)
                }
            }
        }

        if let earliestWarning {
            let seconds = max(1, Int(ceil(earliestWarning.remaining)))
            return .warning(reason: earliestWarning.reason, secondsRemaining: seconds)
        }

        return .active
    }

    static func warningHintText(
        for reason: TriggerReason,
        secondsRemaining: Int,
        savesToHistory: Bool
    ) -> String {
        let clamped = max(1, secondsRemaining)
        let verb = savesToHistory ? "saving" : "cancelling"
        switch reason {
        case .initialSilence, .sustainedSilence:
            return "No voice detected — \(verb) in \(clamped)s"
        case .maxDuration:
            return "Recording limit — \(verb) in \(clamped)s"
        }
    }

    static func sanitizeLevel(_ rawLevel: Float) -> Float {
        guard rawLevel.isFinite else { return 0 }
        return max(0, min(1, rawLevel))
    }

    private func appendSample(_ value: Float, to buffer: inout [Float], capacity: Int) {
        buffer.append(value)
        if buffer.count > capacity {
            buffer.removeFirst(buffer.count - capacity)
        }
    }

    private func rollingNoiseFloor() -> Float {
        guard !floorSamples.isEmpty else { return 0 }
        let sorted = floorSamples.sorted()
        let index = Int(Double(sorted.count - 1) * 0.2)
        return sorted[index]
    }

    private func shortWindowBounds() -> (min: Float, max: Float) {
        guard let first = shortSamples.first else { return (0, 0) }
        var low = first
        var high = first
        for value in shortSamples {
            if value < low { low = value }
            if value > high { high = value }
        }
        return (low, high)
    }
}

/// Revocable admission token checked off-main before Hot Mic installs its tap,
/// starts `AVAudioEngine`, or forwards audio buffers.
struct HotMicHardwareActivationToken: Sendable {
    let generation: UInt64
    let generationLock: OSAllocatedUnfairLock<UInt64>
    let isVetoedOffMain: @Sendable () -> Bool

    var isPermitted: Bool {
        generationLock.withLock { $0 } == generation && !isVetoedOffMain()
    }

    func ensurePermitted() throws {
        guard isPermitted else { throw CancellationError() }
    }
}

extension HotMicManager {
    func revokePendingMicrophoneStarts() {
        hardwareGeneration.withLock { $0 &+= 1 }
    }

    func makeHardwareActivationToken() -> HotMicHardwareActivationToken {
        HotMicHardwareActivationToken(
            generation: hardwareGeneration.withLock { $0 },
            generationLock: hardwareGeneration,
            isVetoedOffMain: isHardwareActivationVetoedOffMain
        )
    }

    func acceptStartedEngineIfPermitted(
        _ engine: AVAudioEngine,
        token: HotMicHardwareActivationToken
    ) throws {
        guard token.isPermitted else {
            Self.retireEngine(engine, removingTap: true)
            throw CancellationError()
        }
        audioEngine = engine
    }

    func canProceedAfterEngineStartFailure(_ error: Error, generation: UInt64) -> Bool {
        generation == lifecycleGeneration
            && !(error is CancellationError)
            && shouldAllowMicrophoneActivation()
    }

    func finishRestartAdmissionLoss() {
        markPausedForAdmissionLoss()
        _ = teardownPipeline()
        onActivationPausedByAdmissionLoss?()
    }

    func shouldContinueRestartAttempt(generation: UInt64) -> Bool {
        guard !Task.isCancelled, generation == lifecycleGeneration else { return false }
        guard isActive else {
            isRestarting.withLock { $0 = false }
            return false
        }
        guard shouldAllowMicrophoneActivation() else {
            finishRestartAdmissionLoss()
            return false
        }
        return true
    }

    func shouldRetryRestartAfterError(_ error: Error, generation: UInt64) -> Bool {
        guard !Task.isCancelled, generation == lifecycleGeneration else { return false }
        guard isActive else {
            isRestarting.withLock { $0 = false }
            return false
        }
        if !shouldAllowMicrophoneActivation() || error is CancellationError {
            finishRestartAdmissionLoss()
            return false
        }
        isRestarting.withLock { $0 = false }
        return true
    }
}
