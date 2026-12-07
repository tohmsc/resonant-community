import Foundation

/// Live input/output channel attribution shown at the top of the meeting mic hover drop.
struct GlassPillListeningFrom: Equatable, Sendable {
    enum ChannelStatus: Equatable, Sendable {
        case active
        case silentWarning
        case disabled
    }

    let micLabel: String
    let micStatus: ChannelStatus
    let systemLabel: String
    let systemStatus: ChannelStatus

    static func resolve(
        micName: String?,
        captureMode: MeetingCaptureMode,
        systemDeviceName: String?,
        detectedAppName: String?,
        healthSubtype: NotchOverlayState.ErrorSubtype?,
        hasHealthWarning: Bool
    ) -> GlassPillListeningFrom {
        let micStatus: ChannelStatus = (hasHealthWarning && healthSubtype == .microphone)
            ? .silentWarning
            : .active

        let resolvedMic: String = {
            if micStatus == .silentWarning {
                return "Mic silent"
            }
            if let trimmed = micName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                let compact = MicLabelFormatter.compactName(trimmed, maxCharacters: 22)
                return compact.isEmpty ? trimmed : compact
            }
            return "System Default"
        }()

        let (resolvedSystem, systemStatus): (String, ChannelStatus) = {
            if captureMode != .onlineCall {
                return ("Mic only (Room)", .disabled)
            }
            if hasHealthWarning && healthSubtype == .meetingSystemAudio {
                return ("Not heard", .silentWarning)
            }
            if let dev = systemDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !dev.isEmpty {
                let compact = MicLabelFormatter.compactName(dev, maxCharacters: 22)
                return (compact.isEmpty ? dev : compact, .active)
            }
            if let app = detectedAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                return ("System · \(app)", .active)
            }
            return ("System audio", .active)
        }()

        return GlassPillListeningFrom(
            micLabel: resolvedMic,
            micStatus: micStatus,
            systemLabel: resolvedSystem,
            systemStatus: systemStatus
        )
    }
}
