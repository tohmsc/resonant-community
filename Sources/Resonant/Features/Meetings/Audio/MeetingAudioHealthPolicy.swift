import Foundation

enum MeetingSystemAudioIssueReason: Equatable, Sendable {
    case noAudioDetected
    case captureFailed

    var companionHealthMessage: String {
        switch self {
        case .noAudioDetected:
            return "Not hearing the other side. Check System Settings > Screen & System Audio."
        case .captureFailed:
            return "System audio capture failed. Check System Settings > Screen & System Audio."
        }
    }

    var notchErrorMessage: String {
        switch self {
        case .noAudioDetected:
            return "Not hearing other side — check System Settings › Screen & System Audio"
        case .captureFailed:
            return "System audio capture failed — check System Settings › Screen & System Audio"
        }
    }
}

/// Pure, testable health thresholds and decision logic for meeting audio
/// capture (both microphone and system audio), mirroring `CaptureStallPolicy`
/// so problems are caught in seconds rather than hanging silently for a whole call.
enum MeetingAudioHealthPolicy {
    static let micFirstBufferGraceSeconds: TimeInterval = 3.0
    static let micStalledAfterSeconds: TimeInterval = 4.0
    static let micDigitalSilenceRestartAfterSeconds: TimeInterval = 5.0
    static let micDigitalSilenceWarningAfterSeconds: TimeInterval = 5.0
    static let maxMicRestartAttempts = 2
    static let maxMicDigitalSilenceRestarts = 1

    static let systemTapFirstBufferGraceSeconds: TimeInterval = 4.0
    static let systemTapStalledAfterSeconds: TimeInterval = 4.0
    static let systemTapPostRestartGraceSeconds: TimeInterval = 3.0
    static let systemSilenceStartGraceSeconds: TimeInterval = 8.0
    /// Cumulative seconds of active mic speech with silent system audio before
    /// tripping the silent-system-audio warning (not reset by brief pauses).
    static let systemSilenceCumulativeMicSeconds: TimeInterval = 30.0
    static let systemSilenceMicGate: Float = 0.04
    static let nonZeroAudioFloor: Float = 1e-6

    enum MicHealthDecision: Equatable, Sendable {
        case healthy
        case restartStalled
        case restartDigitalSilence
        case warnSilentMic
        case fatalUnresponsive
    }

    static func evaluateMicHealth(
        secondsSinceEngineStart: TimeInterval,
        hasReceivedAnyBuffer: Bool,
        secondsSinceLastBuffer: TimeInterval?,
        hasEverReceivedNonZeroAudio: Bool,
        secondsOfDigitalSilence: TimeInterval?,
        isPaused: Bool,
        isMutedForDictation: Bool,
        isRestarting: Bool,
        stallRestartsSoFar: Int,
        digitalSilenceRestartsSoFar: Int,
        didWarnSilentMic: Bool
    ) -> MicHealthDecision {
        guard !isPaused, !isMutedForDictation, !isRestarting else {
            return .healthy
        }

        if !hasReceivedAnyBuffer {
            if secondsSinceEngineStart >= micFirstBufferGraceSeconds {
                return stallRestartsSoFar < maxMicRestartAttempts ? .restartStalled : .fatalUnresponsive
            }
            return .healthy
        }

        if let gap = secondsSinceLastBuffer, gap >= micStalledAfterSeconds {
            return stallRestartsSoFar < maxMicRestartAttempts ? .restartStalled : .fatalUnresponsive
        }

        if !hasEverReceivedNonZeroAudio, let silence = secondsOfDigitalSilence {
            if digitalSilenceRestartsSoFar < maxMicDigitalSilenceRestarts,
               silence >= micDigitalSilenceRestartAfterSeconds {
                return .restartDigitalSilence
            }
            if digitalSilenceRestartsSoFar >= maxMicDigitalSilenceRestarts,
               !didWarnSilentMic,
               silence >= micDigitalSilenceWarningAfterSeconds {
                return .warnSilentMic
            }
        }

        return .healthy
    }

    enum SystemHealthDecision: Equatable, Sendable {
        case healthy
        case restartStalledTap
        case tripSilentSystem
        case recovered
    }

    struct SystemSilenceTracker: Equatable, Sendable {
        private(set) var cumulativeMicActiveSeconds: TimeInterval = 0
        private(set) var didRestartStalledTap: Bool = false
        private(set) var secondsSinceTapStart: TimeInterval = 0
        private(set) var lastObservedBufferCount: Int = 0
        private(set) var secondsSinceLastBufferAdvance: TimeInterval = 0
        private(set) var isTripped: Bool = false
        private(set) var hasEverSeenSystemAudio: Bool = false

        init() {}

        mutating func resetForTapRestart(isDeviceSwitch: Bool = false) {
            secondsSinceTapStart = 0
            lastObservedBufferCount = 0
            secondsSinceLastBufferAdvance = 0
            cumulativeMicActiveSeconds = 0
            hasEverSeenSystemAudio = false
            didRestartStalledTap = !isDeviceSwitch
        }

        mutating func markTripped() {
            isTripped = true
        }

        mutating func tick(
            dt: TimeInterval,
            isPaused: Bool,
            isRestarting: Bool = false,
            micLevel: Float,
            systemLevel: Float,
            receivedBufferCount: Int,
            hasReceivedNonZeroAudio: Bool = false
        ) -> SystemHealthDecision {
            guard !isPaused, !isRestarting else {
                if receivedBufferCount > lastObservedBufferCount {
                    lastObservedBufferCount = receivedBufferCount
                }
                secondsSinceLastBufferAdvance = 0
                return .healthy
            }

            let step = max(0, dt)
            secondsSinceTapStart += step

            let buffersAdvanced = receivedBufferCount > lastObservedBufferCount
            if buffersAdvanced {
                lastObservedBufferCount = receivedBufferCount
                secondsSinceLastBufferAdvance = 0
            } else {
                secondsSinceLastBufferAdvance += step
            }

            if receivedBufferCount == 0 {
                if !didRestartStalledTap && secondsSinceTapStart >= systemTapFirstBufferGraceSeconds {
                    didRestartStalledTap = true
                    secondsSinceTapStart = 0
                    secondsSinceLastBufferAdvance = 0
                    return .restartStalledTap
                }
                if didRestartStalledTap && !isTripped && secondsSinceTapStart >= systemTapPostRestartGraceSeconds {
                    isTripped = true
                    return .tripSilentSystem
                }
                return .healthy
            }

            if !buffersAdvanced {
                if !didRestartStalledTap && secondsSinceLastBufferAdvance >= systemTapStalledAfterSeconds {
                    didRestartStalledTap = true
                    secondsSinceTapStart = 0
                    secondsSinceLastBufferAdvance = 0
                    return .restartStalledTap
                }
                if didRestartStalledTap && !isTripped && secondsSinceLastBufferAdvance >= systemTapPostRestartGraceSeconds {
                    isTripped = true
                    return .tripSilentSystem
                }
                return .healthy
            }

            let sawSystemAudio = hasReceivedNonZeroAudio || systemLevel > 0
            if sawSystemAudio {
                hasEverSeenSystemAudio = true
                cumulativeMicActiveSeconds = 0
                if isTripped {
                    isTripped = false
                    return .recovered
                }
                return .healthy
            }

            if !hasEverSeenSystemAudio,
               secondsSinceTapStart >= systemSilenceStartGraceSeconds,
               micLevel >= systemSilenceMicGate {
                cumulativeMicActiveSeconds += step
                if !isTripped && cumulativeMicActiveSeconds >= systemSilenceCumulativeMicSeconds {
                    isTripped = true
                    return .tripSilentSystem
                }
            }

            return .healthy
        }
    }
}

/// Maps raw meeting startup/runtime errors into concise, user-actionable
/// issues with accurate `ErrorSubtype` routing and retry eligibility.
enum MeetingErrorClassifier {
    struct ClassifiedError: Equatable, Sendable {
        let message: String
        let subtype: NotchOverlayState.ErrorSubtype
        let isRetryable: Bool
    }

    static func classify(message raw: String) -> ClassifiedError {
        let cleaned = stripOSStatusSuffix(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let lowered = cleaned.lowercased()

        if lowered.contains("microphone access")
            || lowered.contains("privacy & security -> microphone")
            || (lowered.contains("permission") && !lowered.contains("system audio") && !lowered.contains("screen")) {
            return ClassifiedError(
                message: "Microphone access is off",
                subtype: .microphone,
                isRetryable: false
            )
        }

        if lowered.contains("system audio")
            || lowered.contains("screen & system audio")
            || lowered.contains("not hearing")
            || lowered.contains("call audio") {
            return ClassifiedError(
                message: "Not hearing the other side",
                subtype: .meetingSystemAudio,
                isRetryable: false
            )
        }

        if lowered.contains("model isn't downloaded")
            || lowered.contains("model isn’t downloaded")
            || lowered.contains("download a local speech model")
            || lowered.contains("speech model")
            || lowered.contains("model") {
            let concise = firstSentence(cleaned).nilIfEmpty ?? "Speech model isn't ready"
            return ClassifiedError(
                message: concise,
                subtype: .model,
                isRetryable: false
            )
        }

        if lowered.contains("no microphone")
            || lowered.contains("no input device")
            || lowered.contains("selected microphone is not available") {
            return ClassifiedError(
                message: DictationMicrophoneGuidance.noInputDeviceMessage,
                subtype: .microphone,
                isRetryable: false
            )
        }

        if let device = extractDeviceName(after: "No sound from ", in: cleaned)
            ?? extractDeviceName(after: "Not receiving audio from ", in: cleaned) {
            return ClassifiedError(
                message: DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: device),
                subtype: .microphone,
                isRetryable: true
            )
        }

        if lowered.contains("not receiving audio")
            || lowered.contains("microphone stopped responding")
            || lowered.contains("selected microphone")
            || (lowered.contains("could not start") && lowered.contains("microphone")) {
            return ClassifiedError(
                message: "Microphone isn't responding",
                subtype: .microphone,
                isRetryable: true
            )
        }

        if cleaned.isEmpty
            || lowered == "could not start meeting recording."
            || lowered == "could not start meeting transcription." {
            return ClassifiedError(
                message: "Couldn't start meeting recording",
                subtype: .generic,
                isRetryable: true
            )
        }

        let trimmedMessage = cleaned.hasSuffix(".") ? String(cleaned.dropLast()) : cleaned
        return ClassifiedError(
            message: trimmedMessage,
            subtype: .generic,
            isRetryable: true
        )
    }

    static func stripOSStatusSuffix(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"\s*\(OSStatus\s*-?\d+\)"#,
            options: [.caseInsensitive]
        ) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
            .replacingOccurrences(of: " .", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractDeviceName(after prefix: String, in text: String) -> String? {
        guard let range = text.range(of: prefix, options: .caseInsensitive) else { return nil }
        let tail = text[range.upperBound...]
        let upToPeriod = tail.split(separator: ".", maxSplits: 1).first.map(String.init) ?? String(tail)
        let trimmed = upToPeriod.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstSentence(_ text: String) -> String {
        guard let dot = text.firstIndex(of: ".") else { return text }
        let sentence = String(text[..<dot]).trimmingCharacters(in: .whitespacesAndNewlines)
        return sentence.isEmpty ? text : sentence
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
