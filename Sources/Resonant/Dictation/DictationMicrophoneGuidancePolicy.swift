import Foundation

/// Decides how a denied-microphone start failure is shown, so a user who keeps
/// pressing the trigger without the permission is guided instead of getting
/// the same error strip and error sound on every press.
///
/// The first denial shows the normal strip with the error sound. A second
/// consecutive denial means that strip did not work, so every later press
/// shows the step-by-step guidance strip, without sound. Every press shows
/// something, and System Settings opens only when the user clicks the strip's
/// "Open Settings" action: opening it unasked would take focus from the app
/// they are typing in. A recording that starts resets everything.
struct DictationMicrophonePermissionGuidancePolicy: Equatable {
    enum Presentation: String, Equatable {
        /// Error strip with the "Open Settings" action and the error sound.
        case strip
        /// Soundless strip that says where to switch Resonant on.
        case guidance
    }

    static let denialsBeforeGuidance = 2

    private(set) var consecutiveDenials = 0

    mutating func recordDenial() -> Presentation {
        consecutiveDenials += 1
        return consecutiveDenials < Self.denialsBeforeGuidance ? .strip : .guidance
    }

    /// A recording started, so the permission is granted again.
    mutating func reset() {
        self = Self()
    }

    static func playsErrorSound(_ presentation: Presentation) -> Bool {
        presentation == .strip
    }
}

/// Separates a microphone that delivered only silence from an accidental tap.
/// Presses shorter than `DictationCaptureFailurePolicy.nearSilentWallClockThresholdMs`
/// are dismissed quietly by that policy; a longer recording that never rose
/// above the same near-silence ceiling means the input device gave nothing.
enum DictationSilentMicrophonePolicy {
    static func isSilentMicrophone(
        error: Error,
        wallClockDurationMs: Int?,
        silenceDiagnostics: DictationAudioAnalyzer.Diagnostics?,
        captureIsIntact: Bool = true
    ) -> Bool {
        guard case DictationError.emptyTranscription = error,
              captureIsIntact,
              let wallClockDurationMs,
              wallClockDurationMs >= DictationCaptureFailurePolicy.nearSilentWallClockThresholdMs,
              let diagnostics = silenceDiagnostics,
              diagnostics.speechSegmentCount == 0,
              diagnostics.peakDb.isFinite
        else {
            return false
        }
        return diagnostics.peakDb < DictationCaptureFailurePolicy.nearSilentPeakDbCeiling
    }
}

/// The notch renders issues from message strings, so the microphone messages
/// and the checks that recognize them live together here.
enum DictationMicrophoneGuidance {
    static let privacySettingsURLString =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"

    static let permissionDeniedMessage = "Enable microphone access"
    static let permissionGuidanceMessage = "Enable microphone access in System Settings"
    static let noInputDeviceMessage = "No microphone input found"

    private static let silentMicrophonePrefix = "No sound from "

    static func silentMicrophoneMessage(deviceName: String?) -> String {
        let trimmed = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return silentMicrophonePrefix + (trimmed.isEmpty ? "your microphone" : trimmed)
    }

    static func isPermissionGuidance(_ message: String) -> Bool {
        message == permissionGuidanceMessage
    }

    static func isNoInputDevice(_ message: String) -> Bool {
        message == noInputDeviceMessage
    }

    /// Whether the strip's action for this message opens Resonant's microphone
    /// picker. Checked before the keyword-based deep links, so a device name
    /// such as "Privacy Mic" does not send the user to System Settings.
    static func opensMicrophonePicker(_ message: String) -> Bool {
        isNoInputDevice(message) || silentMicrophoneDeviceName(in: message) != nil
    }

    /// The device named by a silent-microphone message, or nil for any other message.
    static func silentMicrophoneDeviceName(in message: String) -> String? {
        guard message.hasPrefix(silentMicrophonePrefix) else { return nil }
        return String(message.dropFirst(silentMicrophonePrefix.count))
    }
}
