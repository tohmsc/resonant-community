import Foundation

enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome, permissions, practice, done

    var analyticsKey: String {
        switch self {
        case .welcome:     "welcome"
        case .permissions: "permissions"
        case .practice:    "practice"
        case .done:        "done"
        }
    }

    var title: String {
        switch self {
        case .welcome:     "Welcome"
        case .permissions: "Permissions"
        case .practice:    "Try it"
        case .done:        "Done"
        }
    }

    init?(analyticsKey: String) {
        guard let match = Self.allCases.first(where: { $0.analyticsKey == analyticsKey }) else {
            return nil
        }
        self = match
    }
}

enum OnboardingPracticeOutcome: String, Sendable {
    case transcribed
    case alreadyActivated = "already_activated"
    case skipped
}

/// Why the fallback "Skip for now" was offered on the practice step.
enum OnboardingPracticeSkipReason: String, Equatable {
    case modelError = "model_error"
    case attemptFailed = "attempt_failed"
    case timeout
}

/// The practice step asks for one real dictation before onboarding can finish:
/// people who transcribe there keep dictating about twice as often as people
/// who skip. Skipping is an escape hatch, offered only when something suggests
/// the user cannot complete the practice right now.
enum OnboardingPracticeGate {
    static let failedAttemptsBeforeSkip = 2
    static let skipDelay: Duration = .seconds(30)

    static func canContinue(outcome: OnboardingPracticeOutcome?) -> Bool {
        outcome != nil
    }

    /// The reason the skip is on offer, or nil while it stays hidden.
    /// - Parameter skipDelayElapsed: `skipDelay` has passed since the step
    ///   appeared. This covers what the step cannot observe, such as a trigger
    ///   key that never reaches the app or a download that takes minutes.
    static func skipReason(
        outcome: OnboardingPracticeOutcome?,
        modelDownloadFailed: Bool,
        failedAttempts: Int,
        skipDelayElapsed: Bool
    ) -> OnboardingPracticeSkipReason? {
        guard outcome == nil else { return nil }
        if modelDownloadFailed { return .modelError }
        if failedAttempts >= failedAttemptsBeforeSkip { return .attemptFailed }
        if skipDelayElapsed { return .timeout }
        return nil
    }

    /// The microphone menu is offered while the practice is unresolved, so a
    /// user whose input is silent or missing can switch it without leaving
    /// onboarding: the main window is not reachable before onboarding finishes,
    /// and the notch's "Change Mic" action lands back here.
    static func showsMicrophonePicker(outcome: OnboardingPracticeOutcome?) -> Bool {
        outcome == nil
    }

    static func resolutionProperties(
        outcome: OnboardingPracticeOutcome,
        skipReason: OnboardingPracticeSkipReason?,
        failedAttempts: Int
    ) -> [String: Any] {
        var properties: [String: Any] = [
            "outcome": outcome.rawValue,
            "failed_attempts": failedAttempts,
        ]
        if outcome == .skipped, let skipReason {
            properties["skip_reason"] = skipReason.rawValue
        }
        return properties
    }
}

/// Counts practice attempts that ended without a transcript. An attempt is in
/// flight while the app records or finishes a capture; when it ends and no
/// transcript has arrived, it failed (too short, silent, or not recognized).
struct OnboardingPracticeAttemptTracker: Equatable {
    private(set) var failedAttempts = 0
    private var attemptInFlight = false

    /// The latest failed attempt never opened the microphone, so the hint
    /// points at the microphone instead of at how the key was held.
    private(set) var lastFailureWasMicrophoneStart = false

    mutating func observe(isCapturing: Bool, hasTranscript: Bool) {
        if isCapturing {
            attemptInFlight = true
        } else if attemptInFlight {
            attemptInFlight = false
            if !hasTranscript {
                failedAttempts += 1
                lastFailureWasMicrophoneStart = false
            }
        }
    }

    /// A press whose recording failed to start (permission lost, no input
    /// device, device would not open). No capture was ever in flight, so
    /// `observe` cannot see it.
    mutating func recordStartFailure() {
        failedAttempts += 1
        lastFailureWasMicrophoneStart = true
    }
}
