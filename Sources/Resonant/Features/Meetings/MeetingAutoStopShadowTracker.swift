import Foundation

/// Runs Smart Auto-Stop v2 silently while the Labs flag is off so we can
/// measure how often v2 would have stopped early before speech resumed.
struct MeetingAutoStopShadowTracker: Equatable, Sendable {

    struct Summary: Equatable, Sendable {
        let wouldHaveStopped: Bool
        let wouldStopReason: String
        let actualStopWasAuto: Bool
        let appName: String
        let isRoomMode: Bool
        let leadTimeSeconds: Int?
        let speechAfterWouldStop: Bool
        let speechEventsAfterWouldStop: Int
        let trackedAppMicActive: Bool?
        let trackedAppOutputActive: Bool?
        let lifecycleSignal: String?
        let recordingDurationSeconds: Int

        func analyticsProperties() -> [String: Any] {
            var props: [String: Any] = [
                "schema_version": 1,
                "would_have_stopped": wouldHaveStopped,
                "would_stop_reason": wouldStopReason,
                "actual_stop_was_auto": actualStopWasAuto,
                "app_name": appName,
                "is_room_mode": isRoomMode,
                "speech_after_would_stop": speechAfterWouldStop,
                "speech_events_after_would_stop": speechEventsAfterWouldStop,
                "recording_duration_seconds": recordingDurationSeconds,
            ]
            if let leadTimeSeconds {
                props["lead_time_seconds"] = leadTimeSeconds
            }
            if let trackedAppMicActive {
                props["tracked_app_mic_active"] = trackedAppMicActive
            }
            if let trackedAppOutputActive {
                props["tracked_app_output_active"] = trackedAppOutputActive
            }
            if let lifecycleSignal {
                props["lifecycle_signal"] = lifecycleSignal
            }
            return props
        }
    }

    private static let postStopSpeechGraceSeconds: TimeInterval = 2.0

    private var sessionID: UUID?
    private var isRoomMode = false
    private var pendingStartedAt: Date?
    private var pendingReason: MeetingAutoStopEvaluator.StopReason?
    private var firstWouldStopAt: Date?
    private var firstWouldStopReason: MeetingAutoStopEvaluator.StopReason?
    private var firstWouldStopAppName: String?
    private var firstWouldStopLifecycleSignal: String?
    private var firstWouldStopTrackedAppMicActive: Bool?
    private var firstWouldStopTrackedAppOutputActive: Bool?
    private var speechAfterWouldStop = false
    private var speechEventsAfterWouldStop = 0
    private var lastRecordedMicSpeechAt: Date?
    private var lastRecordedAnySpeechAt: Date?

    mutating func reset(sessionID: UUID, isRoomMode: Bool) {
        self.sessionID = sessionID
        self.isRoomMode = isRoomMode
        pendingStartedAt = nil
        pendingReason = nil
        firstWouldStopAt = nil
        firstWouldStopReason = nil
        firstWouldStopAppName = nil
        firstWouldStopLifecycleSignal = nil
        firstWouldStopTrackedAppMicActive = nil
        firstWouldStopTrackedAppOutputActive = nil
        speechAfterWouldStop = false
        speechEventsAfterWouldStop = 0
        lastRecordedMicSpeechAt = nil
        lastRecordedAnySpeechAt = nil
    }

    mutating func noteActiveLifecycle() {
        pendingStartedAt = nil
        pendingReason = nil
    }

    mutating func recordSpeechActivity(at timestamp: Date?) {
        recordSpeechActivity(micUtteranceAt: timestamp, anyUtteranceAt: timestamp)
    }

    private static func isStrongLifecycleEndReason(_ reason: MeetingAutoStopEvaluator.StopReason?) -> Bool {
        reason == .strongLifecycleEnd || reason == .strongLifecycleEndWithFarewell
    }

    private static func isTrackedAppAudioEndedReason(_ reason: MeetingAutoStopEvaluator.StopReason?) -> Bool {
        reason == .trackedAppAudioEnded || reason == .trackedAppAudioEndedWithFarewell
    }

    mutating func recordSpeechActivity(micUtteranceAt: Date?, anyUtteranceAt: Date?) {
        if let micUtteranceAt,
           lastRecordedMicSpeechAt.map({ abs(micUtteranceAt.timeIntervalSince($0)) >= 0.001 }) ?? true {
            lastRecordedMicSpeechAt = micUtteranceAt
            if Self.isTrackedAppAudioEndedReason(firstWouldStopReason) {
                maybeCountPostStopSpeech(at: micUtteranceAt)
            }
        }
        let combinedTimestamp = anyUtteranceAt ?? micUtteranceAt
        if let combinedTimestamp,
           lastRecordedAnySpeechAt.map({ abs(combinedTimestamp.timeIntervalSince($0)) >= 0.001 }) ?? true {
            lastRecordedAnySpeechAt = combinedTimestamp
            if !Self.isTrackedAppAudioEndedReason(firstWouldStopReason) {
                maybeCountPostStopSpeech(at: combinedTimestamp)
            }
        }
    }

    private mutating func maybeCountPostStopSpeech(at timestamp: Date) {
        guard let firstWouldStopAt,
              timestamp.timeIntervalSince(firstWouldStopAt) >= Self.postStopSpeechGraceSeconds
        else {
            return
        }
        speechAfterWouldStop = true
        speechEventsAfterWouldStop += 1
    }

    mutating func evaluate(
        snapshot: MeetingAutoStopEvaluator.Snapshot,
        appName: String?,
        now: Date,
        failsafeOnly: Bool = false
    ) {
        let inferredSpeechAge: TimeInterval? = Self.isTrackedAppAudioEndedReason(firstWouldStopReason)
            ? snapshot.secondsSinceLastMicUtterance
            : (snapshot.secondsSinceLastUtterance ?? snapshot.secondsSinceLastMicUtterance)
        if let lastUtteranceSeconds = inferredSpeechAge {
            let inferredUtteranceAt = now.addingTimeInterval(-max(0, lastUtteranceSeconds))
            if Self.isTrackedAppAudioEndedReason(firstWouldStopReason) {
                if lastRecordedMicSpeechAt.map({ inferredUtteranceAt > $0.addingTimeInterval(0.25) }) ?? true {
                    recordSpeechActivity(micUtteranceAt: inferredUtteranceAt, anyUtteranceAt: nil)
                }
            } else if lastRecordedAnySpeechAt.map({ inferredUtteranceAt > $0.addingTimeInterval(0.25) }) ?? true {
                recordSpeechActivity(micUtteranceAt: nil, anyUtteranceAt: inferredUtteranceAt)
            }
        }

        // Once shadow mode already saw a full v2 stop decision, keep watching for
        // post-stop speech rather than overwriting the first trigger timestamp.
        guard firstWouldStopAt == nil else { return }

        let effectiveSignal: MeetingContextDetector.LifecycleSignal
        if !failsafeOnly, Self.isStrongLifecycleEndReason(pendingReason) {
            if case .active = snapshot.lifecycleSignal {
                effectiveSignal = snapshot.lifecycleSignal
            } else {
                effectiveSignal = .strongEndSignal
            }
        } else {
            effectiveSignal = snapshot.lifecycleSignal
        }

        let effectivePendingStart: Date? = {
            guard let pendingStartedAt else { return nil }
            if !failsafeOnly, case .strongEndSignal = effectiveSignal, !Self.isStrongLifecycleEndReason(pendingReason) {
                return nil
            }
            if failsafeOnly && pendingReason != .continuousSilence {
                return nil
            }
            return pendingStartedAt
        }()

        let shadowSnapshot = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: effectiveSignal,
            cameraActive: snapshot.cameraActive,
            systemAudioSilent: snapshot.systemAudioSilent,
            secondsSinceLastUtterance: snapshot.secondsSinceLastUtterance,
            secondsSinceLastMicUtterance: snapshot.secondsSinceLastMicUtterance,
            recordingDuration: snapshot.recordingDuration,
            calendarPastEndGrace: snapshot.calendarPastEndGrace,
            pendingStopStartedAt: effectivePendingStart,
            now: now,
            isPaused: snapshot.isPaused,
            trackedAppHoldingMic: snapshot.trackedAppHoldingMic,
            trackedAppProducingOutput: snapshot.trackedAppProducingOutput,
            continuousSilenceSeconds: snapshot.continuousSilenceSeconds,
            sustainedSilenceSeconds: snapshot.sustainedSilenceSeconds,
            sustainedMicSilenceSeconds: snapshot.sustainedMicSilenceSeconds,
            isRoomMode: snapshot.isRoomMode,
            smartAutoStopEnabled: true,
            recentAudioDeviceSwitch: snapshot.recentAudioDeviceSwitch,
            recentNetworkDrop: snapshot.recentNetworkDrop,
            hasMutualFarewell: snapshot.hasMutualFarewell,
            hasGlitchVeto: snapshot.hasGlitchVeto,
            aloneInCall: snapshot.aloneInCall
        )

        let decision = MeetingAutoStopEvaluator.evaluate(shadowSnapshot)
        if failsafeOnly {
            switch decision {
            case .keepRecording:
                if pendingReason == .continuousSilence {
                    pendingStartedAt = nil
                    pendingReason = nil
                }
            case .pendingStop(let reason) where reason == .continuousSilence:
                pendingStartedAt = effectivePendingStart ?? now
                pendingReason = .continuousSilence
            case .stop(let reason) where reason == .continuousSilence:
                recordFirstWouldStop(
                    reason: reason,
                    appName: appName,
                    effectiveSignal: effectiveSignal,
                    snapshot: snapshot,
                    now: now
                )
            default:
                break
            }
            return
        }

        switch decision {
        case .keepRecording:
            pendingStartedAt = nil
            pendingReason = nil
        case .pendingStop(let reason):
            pendingStartedAt = effectivePendingStart ?? now
            pendingReason = reason
        case .stop(let reason):
            recordFirstWouldStop(
                reason: reason,
                appName: appName,
                effectiveSignal: effectiveSignal,
                snapshot: snapshot,
                now: now
            )
        }
    }

    private mutating func recordFirstWouldStop(
        reason: MeetingAutoStopEvaluator.StopReason,
        appName: String?,
        effectiveSignal: MeetingContextDetector.LifecycleSignal,
        snapshot: MeetingAutoStopEvaluator.Snapshot,
        now: Date
    ) {
        pendingStartedAt = nil
        pendingReason = nil
        firstWouldStopAt = now
        firstWouldStopReason = reason
        firstWouldStopAppName = appName
        firstWouldStopLifecycleSignal = MeetingAutoStopEvaluator.lifecycleSignalName(effectiveSignal)
        firstWouldStopTrackedAppMicActive = snapshot.trackedAppHoldingMic
        firstWouldStopTrackedAppOutputActive = snapshot.trackedAppProducingOutput
    }

    func finalize(
        stoppedAt: Date,
        recordingDuration: TimeInterval,
        fallbackAppName: String?,
        actualStopWasAuto: Bool
    ) -> Summary {
        let leadTimeSeconds = firstWouldStopAt.map {
            max(0, Int(round(stoppedAt.timeIntervalSince($0))))
        }
        let resolvedAppName = [firstWouldStopAppName, fallbackAppName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "unknown"

        return Summary(
            wouldHaveStopped: firstWouldStopAt != nil,
            wouldStopReason: firstWouldStopReason?.rawValue ?? "none",
            actualStopWasAuto: actualStopWasAuto,
            appName: resolvedAppName,
            isRoomMode: isRoomMode,
            leadTimeSeconds: leadTimeSeconds,
            speechAfterWouldStop: speechAfterWouldStop,
            speechEventsAfterWouldStop: speechEventsAfterWouldStop,
            trackedAppMicActive: firstWouldStopTrackedAppMicActive,
            trackedAppOutputActive: firstWouldStopTrackedAppOutputActive,
            lifecycleSignal: firstWouldStopLifecycleSignal,
            recordingDurationSeconds: max(0, Int(round(recordingDuration)))
        )
    }
}
