import Foundation

struct MeetingAutoStopEvaluator {
    enum StopReason: String, Equatable {
        case strongLifecycleEnd = "strong_lifecycle_end"
        case weakLifecycleInactivity = "weak_lifecycle_inactivity"
        case calendarInactivity = "calendar_inactivity"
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
        let recordingDuration: TimeInterval
        let calendarPastEndGrace: Bool
        let pendingStopStartedAt: Date?
        let now: Date
        let isPaused: Bool
        let trackedAppHoldingMic: Bool
        let continuousSilenceSeconds: TimeInterval?

        init(
            lifecycleSignal: MeetingContextDetector.LifecycleSignal,
            cameraActive: Bool,
            systemAudioSilent: Bool,
            secondsSinceLastUtterance: TimeInterval?,
            recordingDuration: TimeInterval,
            calendarPastEndGrace: Bool,
            pendingStopStartedAt: Date?,
            now: Date,
            isPaused: Bool = false,
            trackedAppHoldingMic: Bool = true,
            continuousSilenceSeconds: TimeInterval? = nil
        ) {
            self.lifecycleSignal = lifecycleSignal
            self.cameraActive = cameraActive
            self.systemAudioSilent = systemAudioSilent
            self.secondsSinceLastUtterance = secondsSinceLastUtterance
            self.recordingDuration = recordingDuration
            self.calendarPastEndGrace = calendarPastEndGrace
            self.pendingStopStartedAt = pendingStopStartedAt
            self.now = now
            self.isPaused = isPaused
            self.trackedAppHoldingMic = trackedAppHoldingMic
            self.continuousSilenceSeconds = continuousSilenceSeconds
        }
    }

    static let speechInactivityGrace: TimeInterval = 60
    /// With the call's audio silent, this much quiet from you is enough.
    static let silentCallSpeechGrace: TimeInterval = 20
    /// Short rejoin buffer after explicit close signals (closed tab/app or "call ended").
    static let strongPendingStopGrace: TimeInterval = 15
    /// Countdown after inactivity, background ambiguity, or silence failsafe.
    static let pendingStopGrace: TimeInterval = 30
    /// Universal silence failsafe when both call audio and mic stay silent.
    static let continuousSilenceThreshold: TimeInterval = 180

    static func grace(for reason: StopReason) -> TimeInterval {
        switch reason {
        case .strongLifecycleEnd:
            return strongPendingStopGrace
        case .weakLifecycleInactivity, .calendarInactivity, .continuousSilence:
            return pendingStopGrace
        }
    }

    static func evaluate(_ snapshot: Snapshot) -> Decision {
        // The meeting window or app closed: stop after the rejoin buffer, even
        // while paused or with the camera on (closing the call ends it).
        if case .strongEndSignal = snapshot.lifecycleSignal {
            return bufferedStop(.strongLifecycleEnd, snapshot)
        }

        if snapshot.isPaused {
            return .keepRecording
        }

        // Universal 3-minute continuous silence failsafe across all platforms.
        if !snapshot.cameraActive,
           snapshot.systemAudioSilent,
           let continuousSilence = snapshot.continuousSilenceSeconds {
            let micSilent = snapshot.secondsSinceLastUtterance.map { $0 >= continuousSilenceThreshold }
                ?? (snapshot.recordingDuration >= continuousSilenceThreshold)
            if continuousSilence >= continuousSilenceThreshold && micSilent {
                return bufferedStop(.continuousSilence, snapshot)
            }
        }

        if case .active = snapshot.lifecycleSignal {
            return .keepRecording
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
        let requiredGrace = grace(for: reason)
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

    private static func hasEndEvidence(_ snapshot: Snapshot) -> Bool {
        if snapshot.calendarPastEndGrace {
            return true
        }

        switch snapshot.lifecycleSignal {
        case .weakEndSignal:
            return true
        case .ambiguous:
            return !snapshot.trackedAppHoldingMic && snapshot.systemAudioSilent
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
        // Silent call audio alone isn't enough: a presenter on another tab
        // keeps talking while the others listen. Require a quiet mic too.
        guard snapshot.systemAudioSilent, let since = snapshot.secondsSinceLastUtterance else { return false }
        return since >= silentCallSpeechGrace
    }

    private static func hasSpeechInactivity(_ snapshot: Snapshot) -> Bool {
        guard let secondsSinceLastUtterance = snapshot.secondsSinceLastUtterance else {
            return false
        }

        return secondsSinceLastUtterance >= speechInactivityGrace
    }
}
