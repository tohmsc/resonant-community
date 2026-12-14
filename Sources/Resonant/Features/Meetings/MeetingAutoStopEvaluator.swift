import Foundation

struct MeetingAutoStopEvaluator {
    enum StopReason: String, Equatable, Sendable {
        case strongLifecycleEnd = "strong_lifecycle_end"
        case strongLifecycleEndWithFarewell = "strong_lifecycle_end_farewell"
        case weakLifecycleInactivity = "weak_lifecycle_inactivity"
        case calendarInactivity = "calendar_inactivity"
        case trackedAppAudioEnded = "tracked_app_audio_ended"
        case trackedAppAudioEndedWithFarewell = "tracked_app_audio_ended_farewell"
        case aloneInCall = "alone_in_call"
        case continuousSilence = "continuous_silence"
    }

    enum Decision: Equatable {
        case keepRecording
        case pendingStop(StopReason)
        case stop(StopReason)
    }

    struct Snapshot: Equatable {
        let lifecycleSignal: MeetingContextDetector.LifecycleSignal
        let cameraActive: Bool
        let systemAudioSilent: Bool
        let secondsSinceLastUtterance: TimeInterval?
        let secondsSinceLastMicUtterance: TimeInterval?
        let recordingDuration: TimeInterval
        let calendarPastEndGrace: Bool
        let pendingStopStartedAt: Date?
        let now: Date
        let isPaused: Bool
        let trackedAppHoldingMic: Bool
        let trackedAppProducingOutput: Bool?
        let continuousSilenceSeconds: TimeInterval?
        let sustainedSilenceSeconds: TimeInterval?
        let sustainedMicSilenceSeconds: TimeInterval?
        let isRoomMode: Bool
        let smartAutoStopEnabled: Bool
        let recentAudioDeviceSwitch: Bool
        let recentNetworkDrop: Bool
        let hasMutualFarewell: Bool
        let hasGlitchVeto: Bool
        let aloneInCall: Bool

        init(
            lifecycleSignal: MeetingContextDetector.LifecycleSignal,
            cameraActive: Bool,
            systemAudioSilent: Bool,
            secondsSinceLastUtterance: TimeInterval?,
            secondsSinceLastMicUtterance: TimeInterval? = nil,
            recordingDuration: TimeInterval,
            calendarPastEndGrace: Bool,
            pendingStopStartedAt: Date?,
            now: Date,
            isPaused: Bool = false,
            trackedAppHoldingMic: Bool = true,
            trackedAppProducingOutput: Bool? = nil,
            continuousSilenceSeconds: TimeInterval? = nil,
            sustainedSilenceSeconds: TimeInterval? = nil,
            sustainedMicSilenceSeconds: TimeInterval? = nil,
            isRoomMode: Bool = false,
            smartAutoStopEnabled: Bool = false,
            recentAudioDeviceSwitch: Bool = false,
            recentNetworkDrop: Bool = false,
            hasMutualFarewell: Bool = false,
            hasGlitchVeto: Bool = false,
            aloneInCall: Bool = false
        ) {
            self.lifecycleSignal = lifecycleSignal
            self.cameraActive = cameraActive
            self.systemAudioSilent = systemAudioSilent
            self.secondsSinceLastUtterance = secondsSinceLastUtterance
            self.secondsSinceLastMicUtterance = secondsSinceLastMicUtterance
            self.recordingDuration = recordingDuration
            self.calendarPastEndGrace = calendarPastEndGrace
            self.pendingStopStartedAt = pendingStopStartedAt
            self.now = now
            self.isPaused = isPaused
            self.trackedAppHoldingMic = trackedAppHoldingMic
            self.trackedAppProducingOutput = trackedAppProducingOutput
            self.continuousSilenceSeconds = continuousSilenceSeconds
            self.sustainedSilenceSeconds = sustainedSilenceSeconds
            self.sustainedMicSilenceSeconds = sustainedMicSilenceSeconds
            self.isRoomMode = isRoomMode
            self.smartAutoStopEnabled = smartAutoStopEnabled
            self.recentAudioDeviceSwitch = recentAudioDeviceSwitch
            self.recentNetworkDrop = recentNetworkDrop
            self.hasMutualFarewell = hasMutualFarewell
            self.hasGlitchVeto = hasGlitchVeto
            self.aloneInCall = aloneInCall
        }
    }

    static let speechInactivityGrace: TimeInterval = 60
    /// With the call's audio silent, this much quiet from you is enough.
    static let silentCallSpeechGrace: TimeInterval = 20
    /// Short rejoin buffer after explicit close signals (closed tab/app or "call ended").
    static let strongPendingStopGrace: TimeInterval = 15
    /// Countdown after inactivity, background ambiguity, or tracked app audio drop.
    static let pendingStopGrace: TimeInterval = 30
    /// Longer warning window before a long-silence failsafe auto-stop.
    static let continuousSilenceGrace: TimeInterval = 60
    /// Universal 15-minute silence failsafe across all platforms.
    static let continuousSilenceThreshold: TimeInterval = 900
    /// Smart v2 quiet-mic windows once the tracked call app releases both mic and audio output.
    static let smartAudioDropSpeechGrace: TimeInterval = 30
    static let smartCalendarAudioDropSpeechGrace: TimeInterval = 15
    static let smartAudioDropNoUtteranceSilence: TimeInterval = 60
    /// Accelerated farewell-backed and empty-room grace windows when Smart Auto-Stop is enabled.
    static let farewellStrongPendingStopGrace: TimeInterval = 2
    static let farewellAudioDropSpeechGrace: TimeInterval = 3
    static let farewellAudioDropPendingGrace: TimeInterval = 5
    static let aloneInCallSpeechGrace: TimeInterval = 20
    static let aloneInCallFarewellSpeechGrace: TimeInterval = 5
    static let aloneInCallGrace: TimeInterval = 20
    static let reconnectingHoldGrace: TimeInterval = 60

    static func grace(for reason: StopReason) -> TimeInterval {
        switch reason {
        case .strongLifecycleEnd:
            return strongPendingStopGrace
        case .strongLifecycleEndWithFarewell:
            return farewellStrongPendingStopGrace
        case .weakLifecycleInactivity, .calendarInactivity, .trackedAppAudioEnded:
            return pendingStopGrace
        case .trackedAppAudioEndedWithFarewell:
            return farewellAudioDropPendingGrace
        case .aloneInCall:
            return aloneInCallGrace
        case .continuousSilence:
            return continuousSilenceGrace
        }
    }

    static func effectiveGrace(for reason: StopReason, snapshot: Snapshot) -> TimeInterval {
        let baseGrace = grace(for: reason)
        if snapshot.smartAutoStopEnabled && (snapshot.recentNetworkDrop || snapshot.hasGlitchVeto) {
            return max(baseGrace, reconnectingHoldGrace)
        }
        return baseGrace
    }

    static func evaluate(_ snapshot: Snapshot) -> Decision {
        // Room / in-person recordings have no call window or remote audio to end on;
        // rely exclusively on the 15-minute silence failsafe.
        if snapshot.isRoomMode {
            if snapshot.isPaused {
                return .keepRecording
            }
            return evaluateSilenceFailsafe(snapshot) ?? .keepRecording
        }

        // The meeting window or app closed: stop after the rejoin buffer, even
        // while paused or with the camera on (closing the call ends it).
        if case .strongEndSignal = snapshot.lifecycleSignal {
            let canFastFarewellStop = snapshot.smartAutoStopEnabled
                && snapshot.hasMutualFarewell
                && !snapshot.trackedAppHoldingMic
                && snapshot.trackedAppProducingOutput != true
                && !snapshot.recentNetworkDrop
                && !snapshot.hasGlitchVeto
            let reason: StopReason = canFastFarewellStop
                ? .strongLifecycleEndWithFarewell
                : .strongLifecycleEnd
            return bufferedStop(reason, snapshot)
        }

        if snapshot.isPaused {
            return .keepRecording
        }

        if let silenceDecision = evaluateSilenceFailsafe(snapshot) {
            return silenceDecision
        }

        if snapshot.smartAutoStopEnabled,
           snapshot.aloneInCall,
           !snapshot.cameraActive,
           !snapshot.recentAudioDeviceSwitch,
           (snapshot.systemAudioSilent || snapshot.trackedAppProducingOutput == false),
           hasAloneInCallQuietMic(snapshot) {
            return bufferedStop(.aloneInCall, snapshot)
        }

        if case .active = snapshot.lifecycleSignal {
            return .keepRecording
        }

        if snapshot.smartAutoStopEnabled && snapshot.recentAudioDeviceSwitch {
            return .keepRecording
        }

        // Smart v2: if per-process inspection confirms the tracked meeting app dropped
        // both mic and playback output (even while unrelated apps like Spotify play),
        // stop once speech has been quiet briefly and camera is off.
        if snapshot.smartAutoStopEnabled,
           !snapshot.cameraActive,
           !snapshot.trackedAppHoldingMic,
           snapshot.trackedAppProducingOutput == false {
            if snapshot.hasMutualFarewell,
               !snapshot.recentNetworkDrop,
               !snapshot.hasGlitchVeto,
               hasFarewellAudioDropQuietMic(snapshot) {
                return bufferedStop(.trackedAppAudioEndedWithFarewell, snapshot)
            }
            if hasSmartAudioDropQuietMic(snapshot) {
                return bufferedStop(.trackedAppAudioEnded, snapshot)
            }
        }

        guard hasEndEvidence(snapshot) else {
            return .keepRecording
        }

        guard hasRuntimeInactivity(snapshot) else {
            return .keepRecording
        }

        let reason: StopReason = snapshot.calendarPastEndGrace
            ? .calendarInactivity
            : .weakLifecycleInactivity

        return bufferedStop(reason, snapshot)
    }

    /// Stop once the rejoin buffer has run out; until then, a pending stop.
    static func bufferedStop(_ reason: StopReason, _ snapshot: Snapshot) -> Decision {
        let requiredGrace = effectiveGrace(for: reason, snapshot: snapshot)
        guard let pendingStopStartedAt = snapshot.pendingStopStartedAt else {
            return .pendingStop(reason)
        }
        if snapshot.now.timeIntervalSince(pendingStopStartedAt) >= requiredGrace {
            return .stop(reason)
        }
        return .pendingStop(reason)
    }

    static func lifecycleSignalName(_ signal: MeetingContextDetector.LifecycleSignal) -> String {
        switch signal {
        case .active:
            return "active"
        case .ambiguous:
            return "ambiguous"
        case .weakEndSignal:
            return "weak_end"
        case .strongEndSignal:
            return "strong_end"
        }
    }

    private static func evaluateSilenceFailsafe(_ snapshot: Snapshot) -> Decision? {
        guard !snapshot.cameraActive else { return nil }
        let isolatedCallAudioReleased = snapshot.smartAutoStopEnabled
            && !snapshot.isRoomMode
            && snapshot.trackedAppProducingOutput == false
            && !snapshot.trackedAppHoldingMic
        let effectiveSilence: TimeInterval?
        if isolatedCallAudioReleased {
            effectiveSilence = snapshot.sustainedMicSilenceSeconds
                ?? snapshot.sustainedSilenceSeconds
                ?? snapshot.continuousSilenceSeconds
        } else if snapshot.smartAutoStopEnabled {
            effectiveSilence = snapshot.sustainedSilenceSeconds ?? snapshot.continuousSilenceSeconds
        } else {
            effectiveSilence = snapshot.continuousSilenceSeconds
        }
        guard let effectiveSilence, effectiveSilence >= continuousSilenceThreshold else {
            return nil
        }
        let callAudioAllowsFailsafe = snapshot.isRoomMode
            || snapshot.systemAudioSilent
            || isolatedCallAudioReleased
        guard callAudioAllowsFailsafe else { return nil }
        let relevantSpeechAge = isolatedCallAudioReleased
            ? (snapshot.secondsSinceLastMicUtterance ?? snapshot.secondsSinceLastUtterance)
            : snapshot.secondsSinceLastUtterance
        let micSilent = relevantSpeechAge.map { $0 >= continuousSilenceThreshold }
            ?? (snapshot.recordingDuration >= continuousSilenceThreshold)
        guard micSilent else { return nil }
        return bufferedStop(.continuousSilence, snapshot)
    }

    private static func hasSmartAudioDropQuietMic(_ snapshot: Snapshot) -> Bool {
        let requiredQuiet = snapshot.calendarPastEndGrace
            ? smartCalendarAudioDropSpeechGrace
            : smartAudioDropSpeechGrace
        if let sinceMic = snapshot.secondsSinceLastMicUtterance {
            if let micSilence = snapshot.sustainedMicSilenceSeconds {
                return sinceMic >= requiredQuiet && micSilence >= requiredQuiet
            }
            return sinceMic >= requiredQuiet
        }
        if let micSilence = snapshot.sustainedMicSilenceSeconds {
            return micSilence >= smartAudioDropNoUtteranceSilence
        }
        if let secondsSinceLastUtterance = snapshot.secondsSinceLastUtterance {
            return secondsSinceLastUtterance >= requiredQuiet
        }
        let silence = snapshot.sustainedSilenceSeconds ?? snapshot.continuousSilenceSeconds ?? 0
        return silence >= smartAudioDropNoUtteranceSilence
    }

    private static func hasFarewellAudioDropQuietMic(_ snapshot: Snapshot) -> Bool {
        if let sinceMic = snapshot.secondsSinceLastMicUtterance {
            if let micSilence = snapshot.sustainedMicSilenceSeconds {
                return sinceMic >= farewellAudioDropSpeechGrace && micSilence >= farewellAudioDropSpeechGrace
            }
            return sinceMic >= farewellAudioDropSpeechGrace
        }
        if let micSilence = snapshot.sustainedMicSilenceSeconds {
            return micSilence >= farewellAudioDropSpeechGrace
        }
        if let secondsSinceLastUtterance = snapshot.secondsSinceLastUtterance {
            return secondsSinceLastUtterance >= farewellAudioDropSpeechGrace
        }
        return false
    }

    private static func hasAloneInCallQuietMic(_ snapshot: Snapshot) -> Bool {
        let requiredQuiet = (snapshot.hasMutualFarewell && !snapshot.recentNetworkDrop && !snapshot.hasGlitchVeto)
            ? aloneInCallFarewellSpeechGrace
            : aloneInCallSpeechGrace
        if let sinceMic = snapshot.secondsSinceLastMicUtterance {
            return sinceMic >= requiredQuiet
        }
        if let since = snapshot.secondsSinceLastUtterance {
            return since >= requiredQuiet
        }
        if let micSilence = snapshot.sustainedMicSilenceSeconds {
            return micSilence >= requiredQuiet
        }
        if let sustained = snapshot.sustainedSilenceSeconds {
            return sustained >= requiredQuiet
        }
        return (snapshot.continuousSilenceSeconds ?? 0) >= requiredQuiet
    }

    private static func hasEndEvidence(_ snapshot: Snapshot) -> Bool {
        if snapshot.calendarPastEndGrace {
            return true
        }

        switch snapshot.lifecycleSignal {
        case .weakEndSignal:
            return true
        case .ambiguous:
            if snapshot.trackedAppHoldingMic { return false }
            if snapshot.smartAutoStopEnabled, let trackedOutput = snapshot.trackedAppProducingOutput {
                return !trackedOutput
            }
            return snapshot.systemAudioSilent
        case .active, .strongEndSignal:
            return false
        }
    }

    /// Nobody is still in the call: the camera is off and either no one has
    /// spoken for a while or the call's audio (the other side) went silent,
    /// which is what a closed browser tab looks like.
    private static func hasRuntimeInactivity(_ snapshot: Snapshot) -> Bool {
        guard !snapshot.cameraActive else { return false }
        if hasSpeechInactivity(snapshot) { return true }
        let callSilent: Bool
        if snapshot.smartAutoStopEnabled, let trackedOutput = snapshot.trackedAppProducingOutput {
            callSilent = !trackedOutput
        } else {
            callSilent = snapshot.systemAudioSilent
        }
        // Silent call audio alone isn't enough: a presenter on another tab
        // keeps talking while the others listen. Require a quiet mic too.
        guard callSilent, let since = snapshot.secondsSinceLastUtterance else { return false }
        return since >= silentCallSpeechGrace
    }

    private static func hasSpeechInactivity(_ snapshot: Snapshot) -> Bool {
        guard let secondsSinceLastUtterance = snapshot.secondsSinceLastUtterance else {
            return false
        }

        return secondsSinceLastUtterance >= speechInactivityGrace
    }
}
