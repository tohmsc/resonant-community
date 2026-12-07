import Foundation

/// Hover-pausable countdown supporting the 5-second auto-dismiss progress bar.
struct WordLearningCountdown: Equatable, Sendable {
    static let resumeGraceFloor: TimeInterval = 1.2

    let totalDuration: TimeInterval
    private(set) var remainingAtAnchor: TimeInterval
    private(set) var anchorDate: Date
    private(set) var isPaused: Bool

    init(duration: TimeInterval, now: Date = Date()) {
        let clamped = max(0, duration)
        self.totalDuration = clamped
        self.remainingAtAnchor = clamped
        self.anchorDate = now
        self.isPaused = false
    }

    func remaining(at now: Date) -> TimeInterval {
        if isPaused {
            return max(0, remainingAtAnchor)
        }
        let elapsed = max(0, now.timeIntervalSince(anchorDate))
        return max(0, remainingAtAnchor - elapsed)
    }

    func progress(at now: Date) -> Double {
        guard totalDuration > 0 else { return 0 }
        return min(max(remaining(at: now) / totalDuration, 0), 1)
    }

    mutating func pause(at now: Date) {
        guard !isPaused else { return }
        remainingAtAnchor = remaining(at: now)
        anchorDate = now
        isPaused = true
    }

    mutating func resume(at now: Date) {
        guard isPaused else { return }
        remainingAtAnchor = min(totalDuration, max(remainingAtAnchor, Self.resumeGraceFloor))
        anchorDate = now
        isPaused = false
    }
}

/// Which surface renders an active learning prompt based on the user's chosen
/// dictation indicator.
enum LearningPromptSurface: Equatable, Sendable {
    case notch
    case bottomPill
    /// The Glass Circle's own liquid drop.
    case glassCircle
    /// A capsule beside the caret that was just edited; the indicator only
    /// takes the absorb.
    case caret
    case floating(anchorStyle: DictationIndicatorStyle)

    var analyticsName: String {
        switch self {
        case .notch:
            return "notch"
        case .bottomPill:
            return "bottomPill"
        case .glassCircle:
            return "glassCircle"
        case .caret:
            return "caret"
        case .floating(let anchorStyle):
            return "floating:\(anchorStyle.rawValue)"
        }
    }
}

enum LearningPromptSurfaceRouter {
    /// `glassCircleEnabled` is true only while the Glass Circle is the
    /// indicator on screen (the Glass layout with the circle turned on): it
    /// then shows the prompt as its own drop.
    static func resolve(
        style: DictationIndicatorStyle,
        notchHidden: Bool,
        glassCircleEnabled: Bool = false
    ) -> LearningPromptSurface {
        switch style {
        case .notch:
            return notchHidden ? .floating(anchorStyle: .notch) : .notch
        case .bottomPill:
            return glassCircleEnabled ? .glassCircle : .bottomPill
        case .glassOrb, .caretDot, .bezelSlit, .menuBarGlyph, .leftMarginSliver, .cornerChamfer, .windowCornerPip:
            return .floating(anchorStyle: style)
        }
    }
}
