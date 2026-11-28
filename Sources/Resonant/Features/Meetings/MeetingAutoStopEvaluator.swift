import Foundation

struct MeetingAutoStopEvaluator {
    enum StopReason: String, Equatable {
        case strongLifecycleEnd = "strong_lifecycle_end"
        case weakLifecycleInactivity = "weak_lifecycle_inactivity"
        case calendarInactivity = "calendar_inactivity"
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

        init(
            lifecycleSignal: MeetingContextDetector.LifecycleSignal,
            cameraActive: Bool,
            systemAudioSilent: Bool,
            secondsSinceLastUtterance: TimeInterval?,
            recordingDuration: TimeInterval,
            calendarPastEndGrace: Bool,
            pendingStopStartedAt: Date?,
            now: Date,
            isPaused: Bool = false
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
        }
    }

    static let speechInactivityGrace: TimeInterval = 60
    /// With the call's audio silent, this much quiet from you is enough.
    static let silentCallSpeechGrace: TimeInterval = 20
    /// The rejoin buffer: after the meeting looks closed, keep recording this
    /// long so going straight back in (a window closed by accident, a dropped
    /// call) keeps one recording. Returning to the meeting cancels the stop.
    static let pendingStopGrace: TimeInterval = 45

    static func evaluate(_ snapshot: Snapshot) -> Decision {
        // The meeting window or app closed: stop after the rejoin buffer, even
        // while paused or with the camera on (closing the call ends it).
        if case .strongEndSignal = snapshot.lifecycleSignal {
            return bufferedStop(.strongLifecycleEnd, snapshot)
        }

        if snapshot.isPaused {
            return .keepRecording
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
        guard let pendingStopStartedAt = snapshot.pendingStopStartedAt else {
            return .pendingStop(reason)
        }
        if snapshot.now.timeIntervalSince(pendingStopStartedAt) >= pendingStopGrace {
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

        if case .weakEndSignal = snapshot.lifecycleSignal {
            return true
        }

        return false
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
