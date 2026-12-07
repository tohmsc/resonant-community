import Foundation

enum GlassPillMeetingState: Equatable, Sendable {
    case starting(title: String?)
    case recording(
        title: String?,
        isPaused: Bool,
        healthWarning: String?,
        healthSubtype: NotchOverlayState.ErrorSubtype?
    )
    case saving(title: String?)
    case saved(title: String?, wordCount: Int, alreadyOpened: Bool = false)
    case error(
        message: String,
        subtype: NotchOverlayState.ErrorSubtype?,
        canRetry: Bool
    )

    var isCapturing: Bool {
        switch self {
        case .starting, .recording: true
        case .saving, .saved, .error: false
        }
    }

    var showsTrailingStop: Bool {
        switch self {
        case .starting: true
        case .recording, .saving, .saved, .error: false
        }
    }
}
