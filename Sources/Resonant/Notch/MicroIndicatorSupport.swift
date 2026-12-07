import AppKit
import Foundation

// MARK: - Glass Orb geometry (pure, unit-tested)

/// Placement math for the floating Glass Orb. Positions are stored normalized
/// (0–1 of the travel inside a screen's visible frame) so a remembered spot
/// survives resolution changes and moves sensibly between displays.
enum GlassOrbGeometry {
    /// Bottom centre, just above the Dock.
    static let defaultPosition = CGPoint(x: 0.5, y: 0)
    /// Room around the orb for its glow and drop shadow.
    static let halo: CGFloat = 14
    /// Gap between the orb's edge and the visible frame.
    static let edgeInset: CGFloat = 12
    /// A drop this close (pt) to an edge, a corner or a centre line snaps onto it.
    static let snapDistance: CGFloat = 36
    /// Pointer travel (pt) below which a press counts as a click, not a drag.
    static let clickSlop: CGFloat = 3
    static let opacityRange: ClosedRange<Double> = 0.35...1

    static func panelSize(for size: GlassOrbSize) -> CGSize {
        let side = CGFloat(size.diameter) + halo * 2
        return CGSize(width: side, height: side)
    }

    static func clampedOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return opacityRange.upperBound }
        return min(max(value, opacityRange.lowerBound), opacityRange.upperBound)
    }

    static func clampedNormalized(_ point: CGPoint) -> CGPoint {
        func clamp(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, 0), 1) : fallback
        }
        return CGPoint(
            x: clamp(point.x, fallback: defaultPosition.x),
            y: clamp(point.y, fallback: defaultPosition.y)
        )
    }

    /// The rect the panel's origin may move in, so the orb itself (not its
    /// halo) stays `edgeInset` inside `visibleFrame`.
    static func travelRect(panelSize: CGSize, visibleFrame: CGRect) -> CGRect {
        let inset = edgeInset - halo
        let bounds = visibleFrame.insetBy(dx: inset, dy: inset)
        return CGRect(
            x: bounds.minX,
            y: bounds.minY,
            width: max(0, bounds.width - panelSize.width),
            height: max(0, bounds.height - panelSize.height)
        )
    }

    static func origin(normalized: CGPoint, panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let position = clampedNormalized(normalized)
        let travel = travelRect(panelSize: panelSize, visibleFrame: visibleFrame)
        return CGPoint(
            x: round(travel.minX + position.x * travel.width),
            y: round(travel.minY + position.y * travel.height)
        )
    }

    static func normalized(origin: CGPoint, panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let travel = travelRect(panelSize: panelSize, visibleFrame: visibleFrame)
        let x = travel.width > 0 ? (origin.x - travel.minX) / travel.width : 0.5
        let y = travel.height > 0 ? (origin.y - travel.minY) / travel.height : 0.5
        return clampedNormalized(CGPoint(x: x, y: y))
    }

    /// Keeps a dragged orb on screen.
    static func clampedDragOrigin(_ origin: CGPoint, panelSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let travel = travelRect(panelSize: panelSize, visibleFrame: visibleFrame)
        return CGPoint(
            x: round(min(max(origin.x, travel.minX), travel.maxX)),
            y: round(min(max(origin.y, travel.minY), travel.maxY))
        )
    }

    /// Magnetic edges: each axis snaps to 0, 0.5 or 1 when the drop lands
    /// within `snapDistance` points of it (or `centerSnapDistance` for the
    /// centre line 0.5 when specified), so corners, edge midpoints and the
    /// bottom centre are easy to hit while anywhere else stays free.
    static func snapped(
        _ normalized: CGPoint,
        travelSize: CGSize,
        snapDistance: CGFloat = GlassOrbGeometry.snapDistance,
        centerSnapDistance: CGFloat? = nil
    ) -> CGPoint {
        let centerDistance = centerSnapDistance ?? snapDistance
        func snap(_ value: CGFloat, length: CGFloat) -> CGFloat {
            guard length > 0 else { return 0.5 }
            for target: CGFloat in [0, 0.5, 1] {
                let threshold = target == 0.5 ? centerDistance : snapDistance
                if abs(value - target) * length <= threshold {
                    return target
                }
            }
            return value
        }
        let position = clampedNormalized(normalized)
        return CGPoint(
            x: snap(position.x, length: travelSize.width),
            y: snap(position.y, length: travelSize.height)
        )
    }

    /// The orb's own circle inside its panel (screen coordinates).
    static func orbRect(inPanelFrame panelFrame: CGRect) -> CGRect {
        panelFrame.insetBy(dx: halo, dy: halo)
    }

    /// True when `point` (screen coordinates) is on the orb, with a little slop.
    static func contains(_ point: CGPoint, panelFrame: CGRect) -> Bool {
        let orb = orbRect(inPanelFrame: panelFrame)
        guard orb.width > 0 else { return false }
        let radius = orb.width / 2 + 3
        return hypot(point.x - orb.midX, point.y - orb.midY) <= radius
    }
}

// MARK: - Glass Orb voice response (pure, unit-tested)

/// The ring inside the Glass Orb that says how the recording is held.
enum GlassOrbRing: Equatable, Sendable {
    case none
    /// The hotkey is being held: one crisp ring.
    case hold
    /// Locked or toggle (hands-free): two concentric rings.
    case handsFree

    var shaderValue: Float {
        switch self {
        case .none: 0
        case .hold: 1
        case .handsFree: 2
        }
    }

    static func resolve(phase: MicroIndicatorPhase, isLocked: Bool, hotkeyMode: HotkeyMode) -> GlassOrbRing {
        guard phase.isVoiceReactive else { return .none }
        if isLocked { return .handsFree }
        return hotkeyMode.normalized == .toggle ? .handsFree : .hold
    }
}

/// Turns the 10 Hz input meter into the orb's voice energy: silence and room
/// noise read as zero, soft speech as a small motion, loud speech as a big one.
/// Attack is fast (about 60 ms) and release slower (about 250 ms), so the orb
/// answers a syllable at once and settles without flicker.
struct GlassOrbVoiceEnvelope: Equatable, Sendable {
    static let attack: TimeInterval = 0.06
    static let release: TimeInterval = 0.25
    /// Meter level (`(dBFS + 60) / 60`) at and below which the orb is still:
    /// about -39 dBFS, above a quiet room and below soft speech.
    static let noiseFloor: Double = 0.35
    /// About -12 dBFS: loud speech, full motion.
    static let fullScale: Double = 0.80
    /// Reduce Motion keeps a hint of response (rim glow) but no wobble.
    static let reducedMotionScale: Double = 0.3

    private(set) var value: Double = 0

    /// 0–1 voice energy for a meter level. Anything under the silence
    /// tracker's threshold, or under the noise floor, is 0.
    static func target(forLevel level: Double) -> Double {
        guard level.isFinite,
              level >= Double(RecordingSilenceTracker.silenceThreshold),
              level > noiseFloor else { return 0 }
        let x = min(1, (level - noiseFloor) / (fullScale - noiseFloor))
        return pow(x, 0.8)
    }

    /// One-pole smoothing toward `target` with separate attack and release.
    mutating func step(toward target: Double, dt: TimeInterval) -> Double {
        let goal = target.isFinite ? min(max(target, 0), 1) : 0
        guard dt > 0, dt.isFinite else { return value }
        let tau = goal > value ? Self.attack : Self.release
        value += (goal - value) * (1 - exp(-dt / tau))
        if goal == 0, value < 0.002 { value = 0 }
        return value
    }

    mutating func reset() { value = 0 }

    /// How fast the orb's slow internal clock runs. Silence is nearly still.
    static func motionRate(for phase: MicroIndicatorPhase, energy: Double) -> Double {
        switch phase {
        case .idle: 0.25
        case .processing: 1.2
        case .listening, .command: 0.3 + 1.3 * min(max(energy, 0), 1)
        case .done, .error: 0.5
        }
    }
}

// MARK: - Microphone label (pure, unit-tested)

/// Short device names for the compact mic chip. The full name and why it was
/// picked stay in the hover tooltip.
enum MicLabelFormatter {
    static let compactMaxCharacters = 18

    /// Words that carry no identity on their own; a name reduced to one of
    /// these keeps its original wording.
    private static let genericLeftovers: Set<String> = [
        "external", "built-in", "builtin", "internal", "usb", "default", "system", "headset",
    ]

    private static let genericSuffixes = [
        " microphone array",
        " microphone",
        " mic",
    ]

    /// Strips a trailing generic microphone suffix ("Microphone Array",
    /// "Microphone", "Mic") unless doing so would reduce the name to a
    /// bare modifier such as "Built-in" or "External", in which case it
    /// keeps `"<modifier> Mic"`.
    static func stripGenericMicrophoneSuffix(_ name: String) -> String {
        let lowered = name.lowercased()
        guard let suffix = genericSuffixes.first(where: { lowered.hasSuffix($0) }) else {
            return name
        }
        let trimmed = collapseWhitespace(String(name.dropLast(suffix.count)))
        guard !trimmed.isEmpty else { return name }
        if genericLeftovers.contains(trimmed.lowercased()) {
            // "Built-in Microphone" → "Built-in Mic": the word that says what
            // it is stays, but short enough never to need an ellipsis.
            return trimmed + " Mic"
        }
        return trimmed
    }

    /// "MacBook Pro Microphone" → "MacBook Pro"; "Shure MV7 (USB Audio)" →
    /// "Shure MV7"; anything still long ends in "…".
    static func compactName(_ name: String, maxCharacters: Int = compactMaxCharacters) -> String {
        let original = collapseWhitespace(name)
        guard !original.isEmpty else { return "" }

        var result = collapseWhitespace(
            original.replacingOccurrences(
                of: #"\s*[\(\[][^\)\]]*[\)\]]"#,
                with: "",
                options: .regularExpression
            )
        )
        if result.isEmpty { result = original }

        // An owner's name on the first word: "Sam's AirPods Pro" → "AirPods Pro"
        // (the same rule as `MeetingIndicatorLabel.shortMicrophoneName`).
        for marker in ["\u{2019}s ", "'s "] {
            if let range = result.range(of: marker), !result[..<range.lowerBound].contains(" ") {
                let rest = collapseWhitespace(String(result[range.upperBound...]))
                if !rest.isEmpty { result = rest }
                break
            }
        }

        result = stripGenericMicrophoneSuffix(result)

        let limit = max(2, maxCharacters)
        guard result.count > limit else { return result }
        let head = String(result.prefix(limit - 1)).trimmingCharacters(in: .whitespaces)
        return head + "…"
    }

    private static func collapseWhitespace(_ value: String) -> String {
        value
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

// MARK: - Which mic is listening, for the indicators without room for a name

/// How the indicators that can't fit a name (Glass Orb, Caret Dot, Bezel Slit,
/// Left Margin Sliver, Corner Chamfer, Window Corner Pip, Menu Bar Glyph) say
/// which microphone is listening:
///
/// - Normally not at all until you point at the indicator; then the shared
///   tooltip shows at once, outside the indicator, on the side with room.
/// - While there's a problem (a fallback mic is standing in for the chosen
///   one) the name stays up beside the indicator for as long as it lasts.
///
/// There is no timed or periodic reveal. The Bottom Pill names its mic itself.
enum MicroMicDisplayPolicy {
    /// Hover targets are at least this big (pt), so a 2.5 pt slit or a 4 pt
    /// sliver can still be pointed at.
    static let minimumHoverSide: CGFloat = 24

    /// True while the mic needs calling out without a hover.
    static func isProblem(_ info: RecordingMicrophoneInfo?) -> Bool {
        guard let info,
              !info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return info.isFallback
    }

    /// The indicator's rect grown to `minimumHoverSide` on each axis, centred.
    static func hoverRect(around indicator: CGRect) -> CGRect {
        guard !indicator.isEmpty else { return .zero }
        let dx = max(0, (minimumHoverSide - indicator.width) / 2)
        let dy = max(0, (minimumHoverSide - indicator.height) / 2)
        return indicator.insetBy(dx: -dx, dy: -dy)
    }

    /// The side of the indicator the mic tooltip sits on: away from the screen
    /// edge the indicator hugs, so it never covers the indicator or runs off
    /// screen (`FloatingTooltipPlacement` still flips and clamps if needed).
    static func tooltipEdge(
        for style: DictationIndicatorStyle,
        indicator: CGRect,
        visibleFrame: CGRect?
    ) -> FloatingTooltipEdge {
        switch style {
        case .leftMarginSliver:
            return .right
        case .windowCornerPip, .menuBarGlyph, .notch:
            return .below
        case .caretDot, .bezelSlit, .cornerChamfer, .bottomPill:
            return .above
        case .glassOrb:
            guard let visibleFrame, !visibleFrame.isEmpty else { return .above }
            // On a side edge, roughly halfway up: beside it, pointing inwards.
            let sideBand = visibleFrame.width * 0.15
            let middleBand = visibleFrame.height * 0.25
            if abs(indicator.midY - visibleFrame.midY) <= middleBand {
                if indicator.midX <= visibleFrame.minX + sideBand { return .right }
                if indicator.midX >= visibleFrame.maxX - sideBand { return .left }
            }
            return indicator.midY > visibleFrame.midY ? .below : .above
        }
    }
}

/// Shows which mic is listening in the shared instant tooltip next to an
/// indicator that has no room for the name, per `MicroMicDisplayPolicy`:
/// while the pointer rests on it, and for as long as a fallback mic is in use.
@MainActor
final class MicroMicTooltipController {
    static let shared = MicroMicTooltipController()

    private let token = UUID()
    private var isHovered = false
    private var info: RecordingMicrophoneInfo?
    private var anchorScreenRect: CGRect = .zero
    private var edge: FloatingTooltipEdge = .above
    private(set) var isShowing = false

    /// The passive warning card on screen (no shadow margin), or nil.
    var passiveCardFrame: CGRect? {
        guard isShowing else { return nil }
        return FloatingTooltipPresenter.shared.visibleCardFrame(token: token)
    }

    private init() {}

    /// Call whenever the indicator, its position or the mic changes while
    /// recording. Shows the mic while there's a problem (or a hover), hides it otherwise.
    func sync(_ info: RecordingMicrophoneInfo?, anchorScreenRect: CGRect, edge: FloatingTooltipEdge) {
        self.info = info
        self.anchorScreenRect = anchorScreenRect
        self.edge = edge
        apply()
    }

    /// Instant, and stays until `endHover()`.
    func beginHover(_ info: RecordingMicrophoneInfo?, anchorScreenRect: CGRect, edge: FloatingTooltipEdge) {
        isHovered = true
        sync(info, anchorScreenRect: anchorScreenRect, edge: edge)
    }

    /// Hides at once unless there's a problem to keep showing.
    func endHover() {
        guard isHovered else { return }
        isHovered = false
        apply()
    }

    /// Recording ended, the style changed or the orb is being dragged: hide,
    /// whatever the reason it was showing.
    func hide() {
        isHovered = false
        info = nil
        anchorScreenRect = .zero
        MicSwitcherPopoverController.shared.dismiss(owner: token)
        apply()
    }

    /// Hover: the interactive mic card (name + picker chevron). Otherwise, while
    /// a fallback mic is in use, a passive name tag with the warning.
    private func apply() {
        if isHovered, let info, !anchorScreenRect.isEmpty {
            if isShowing {
                isShowing = false
                FloatingTooltipPresenter.shared.hide(token: token)
            }
            MicSwitcherPopoverController.shared.beginHover(
                info,
                anchorScreenRect: anchorScreenRect,
                edge: edge,
                owner: token
            )
            return
        }
        MicSwitcherPopoverController.shared.endHover(owner: token)
        let wantsPassive = MicroMicDisplayPolicy.isProblem(info)
            && !anchorScreenRect.isEmpty
            && !MicSwitcherPopoverController.shared.isPresented
        guard wantsPassive, let info else {
            guard isShowing else { return }
            isShowing = false
            FloatingTooltipPresenter.shared.hide(token: token)
            return
        }
        isShowing = true
        FloatingTooltipPresenter.shared.show(
            title: MicSwitcherPolicy.displayName(for: info),
            subtitle: MicSwitcherPolicy.fallbackTooltip(for: info),
            isFallback: info.isFallback,
            anchorScreenRect: anchorScreenRect,
            preferredEdge: edge,
            token: token
        )
    }
}

// MARK: - Anchor refresh policy (pure, unit-tested)

/// How often the caret dot / window pip re-reads its Accessibility anchor.
/// The display link ticks every frame; this decides which ticks do AX work.
enum MicroAnchorRefreshPolicy {
    /// After an AX notification, scroll or drag, refresh every frame for this long.
    static let burstWindow: TimeInterval = 0.6
    /// Otherwise a light heartbeat catches apps that post no notifications.
    static let idleInterval: TimeInterval = 0.1
    /// Re-query the focused element (not just its caret) at least this often.
    static let focusRevalidationInterval: TimeInterval = 1.0

    static func shouldRefresh(
        now: TimeInterval,
        lastRefreshAt: TimeInterval?,
        lastActivityAt: TimeInterval?,
        isMouseButtonDown: Bool
    ) -> Bool {
        guard let lastRefreshAt else { return true }
        if isMouseButtonDown { return true }
        if let lastActivityAt, now - lastActivityAt <= burstWindow { return true }
        return now - lastRefreshAt >= idleInterval
    }

    /// A full resolve re-reads which element (or window) has focus; other
    /// refreshes only re-read the cached element's caret or frame. With
    /// nothing focused the pointer tier tracks every frame without AX, so a
    /// new focus is looked for at the revalidation rate, or at once after a
    /// focus notification or a failed read.
    static func needsFullResolve(
        now: TimeInterval,
        lastFullResolveAt: TimeInterval?,
        focusInvalidated: Bool
    ) -> Bool {
        if focusInvalidated { return true }
        guard let lastFullResolveAt else { return true }
        return now - lastFullResolveAt >= focusRevalidationInterval
    }
}
