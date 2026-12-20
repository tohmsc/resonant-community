import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class MicroIndicatorPresentationModel {
    var isPresented = false
    var style: DictationIndicatorStyle = .caretDot
    var renderedState: NotchOverlayState = .idle
    var hasModelTransfer = false
    var isHovered = false
    /// Glass Orb only: the orb is being dragged.
    var isDragging = false
}

enum MicroIndicatorPhase: Equatable {
    case idle
    case listening(mode: DictationMode)
    case command
    case processing
    case done
    case error

    static func from(_ state: NotchOverlayState) -> MicroIndicatorPhase {
        switch state {
        case .recording(let mode, _, _):
            return mode == .command ? .command : .listening(mode: mode)
        case .command(.listening):
            return .command
        case .processing, .command(.thinking):
            return .processing
        case .done:
            return .done
        case .command(.result(_, let success)):
            return success ? .done : .error
        case .error:
            return .error
        case .idle, .notice, .hotMic:
            return .idle
        }
    }

    var isVoiceReactive: Bool {
        switch self {
        case .listening, .command: return true
        case .idle, .processing, .done, .error: return false
        }
    }
}

private enum MicroIndicatorPalette {
    static func accentColor(for phase: MicroIndicatorPhase, isDark: Bool) -> Color {
        switch phase {
        case .done:
            return Color(red: 0.20, green: 0.83, blue: 0.60)
        case .error:
            return Color(red: 0.96, green: 0.36, blue: 0.36)
        case .command:
            return Color(red: 0.96, green: 0.62, blue: 0.04)
        case .listening(let mode) where mode == .memo:
            return Color(red: 0.98, green: 0.44, blue: 0.42)
        case .listening, .processing, .idle:
            return isDark ? Color(red: 0.96, green: 0.96, blue: 0.98) : Color(red: 0.09, green: 0.09, blue: 0.11)
        }
    }

    static func materialFill(isDark: Bool) -> Color {
        isDark
            ? Color(red: 0.08, green: 0.08, blue: 0.095).opacity(0.92)
            : Color(red: 0.98, green: 0.98, blue: 0.97).opacity(0.94)
    }

    static func materialStroke(isDark: Bool) -> Color {
        isDark ? .white.opacity(0.14) : .black.opacity(0.14)
    }

    static func foregroundInk(isDark: Bool) -> Color {
        isDark ? Color(red: 0.96, green: 0.96, blue: 0.98) : Color(red: 0.09, green: 0.09, blue: 0.11)
    }
}

struct MicroDictationIndicatorRootView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let coordinator: NotchCoordinator
    let presentation: MicroIndicatorPresentationModel
    let onSliverAction: () -> Void

    var body: some View {
        let basePhase = MicroIndicatorPhase.from(presentation.renderedState)
        let phase: MicroIndicatorPhase = (basePhase == .idle && presentation.hasModelTransfer)
            ? .processing
            : basePhase
        let isDark = colorScheme == .dark
        let visible = presentation.isPresented && presentation.style.usesFloatingMicroPanel && phase != .idle

        // The orb is larger and liquid, so it gets a higher frame rate (scaled under load)
        // while static completion/error states pause idle animation updates.
        let baseInterval = presentation.style == .glassOrb ? (1.0 / 60.0) : (1.0 / 30.0)
        let frameInterval = SystemLoadMonitor.shared.level.animationInterval(baseInterval)
        let isStaticTerminalPhase = (phase == .done || phase == .error)

        TimelineView(.animation(minimumInterval: frameInterval, paused: !visible || reduceMotion || isStaticTerminalPhase)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            let level = phase.isVoiceReactive && !coordinator.isAudioInputSilent
                ? Double(min(max(coordinator.audioLevel, 0), 1))
                : 0
            let isLocked = coordinator.recordingLocked
            let isToggleMode = appState.settingsManager.hotkeyMode.normalized == .toggle
            let showsStopOnSliver: Bool = {
                switch phase {
                case .command:
                    return true
                case .listening(let mode) where mode == .memo:
                    return isLocked
                default:
                    return isLocked || isToggleMode
                }
            }()

            Group {
                switch presentation.style {
                case .glassOrb:
                    GlassOrbView(
                        phase: phase,
                        level: level,
                        isLocked: isLocked,
                        ring: GlassOrbRing.resolve(
                            phase: phase,
                            isLocked: isLocked,
                            hotkeyMode: appState.settingsManager.hotkeyMode
                        ),
                        isHovered: presentation.isHovered,
                        isDragging: presentation.isDragging,
                        diameter: CGFloat(appState.settingsManager.glassOrbSize.diameter),
                        tint: appState.settingsManager.glassOrbTint,
                        restingOpacity: GlassOrbGeometry.clampedOpacity(appState.settingsManager.glassOrbOpacity),
                        isDark: isDark,
                        time: now,
                        reduceMotion: reduceMotion
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

                case .caretDot, .windowCornerPip:
                    MicroApertureView(
                        phase: phase,
                        level: level,
                        isLocked: isLocked,
                        isDark: isDark,
                        time: now,
                        reduceMotion: reduceMotion
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

                case .bezelSlit:
                    BezelSlitView(
                        phase: phase,
                        level: level,
                        isLocked: isLocked,
                        time: now,
                        reduceMotion: reduceMotion
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                case .leftMarginSliver:
                    LeftMarginSliverView(
                        phase: phase,
                        level: level,
                        isLocked: isLocked,
                        showsStopAction: showsStopOnSliver,
                        isHovered: presentation.isHovered,
                        isDark: isDark,
                        time: now,
                        reduceMotion: reduceMotion,
                        onAction: onSliverAction
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

                case .cornerChamfer:
                    CornerChamferView(
                        phase: phase,
                        level: level,
                        isLocked: isLocked,
                        isDark: isDark,
                        time: now,
                        reduceMotion: reduceMotion
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                case .notch, .bottomPill, .menuBarGlyph:
                    EmptyView()
                }
            }
            .opacity(visible ? 1 : 0)
            .scaleEffect(visible || reduceMotion ? 1 : 0.88)
            .animation(
                visible
                    ? (reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.24, dampingFraction: 0.84))
                    : .easeOut(duration: 0.18),
                value: visible
            )
        }
    }
}

// MARK: - 00 Glass Orb (24–44 pt, floating, draggable)

/// A floating 3D raymarched Liquid Glass orb rendered via Metal when available,
/// with a SwiftUI material/Tahoe fallback when headless or without a Metal device.
struct GlassOrbView: View {
    let phase: MicroIndicatorPhase
    let level: Double
    let isLocked: Bool
    var ring: GlassOrbRing = .none
    let isHovered: Bool
    let isDragging: Bool
    let diameter: CGFloat
    let tint: GlassOrbTint
    let restingOpacity: Double
    let isDark: Bool
    let time: TimeInterval
    let reduceMotion: Bool

    private var tintColor: Color? {
        tint.rgb.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
    }

    /// The voice core. Memo, command, done and error keep their shared state
    /// colors; plain listening uses white in tinted glass, ink in clear glass.
    private var coreColor: Color {
        switch phase {
        case .command, .done, .error:
            return MicroIndicatorPalette.accentColor(for: phase, isDark: isDark)
        case .listening(let mode) where mode == .memo:
            return MicroIndicatorPalette.accentColor(for: phase, isDark: isDark)
        case .listening, .processing, .idle:
            if tintColor != nil { return .white }
            return MicroIndicatorPalette.foregroundInk(isDark: isDark)
        }
    }

    private var glowColor: Color {
        switch phase {
        case .listening(let mode) where mode != .memo:
            return tintColor ?? coreColor
        case .processing:
            return tintColor ?? coreColor
        case .listening, .command, .done, .error, .idle:
            return coreColor
        }
    }

    /// 0–1 voice energy: still in silence, small for soft speech, big when loud.
    private var energy: Double {
        phase.isVoiceReactive ? GlassOrbVoiceEnvelope.target(forLevel: level) : 0
    }

    var body: some View {
        let halo = GlassOrbGeometry.halo
        let panelSide = diameter + halo * 2
        let swell: CGFloat = reduceMotion ? 1 : 1 + 0.05 * CGFloat(energy)
        let lift: CGFloat = isDragging && !reduceMotion ? 1.06 : 1

        Group {
            if GlassOrbMetalPipeline.shared != nil {
                ZStack {
                    GlassOrbMetalView(
                        phase: phase,
                        energy: energy,
                        ring: ring,
                        isDragging: isDragging,
                        diameter: diameter,
                        tint: tint,
                        isDark: isDark,
                        time: time,
                        reduceMotion: reduceMotion
                    )
                    .allowsHitTesting(false)

                    statusGlyph
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                }
                .frame(width: panelSide, height: panelSide)
                .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0), value: phase)
            } else {
                ZStack {
                    glow
                        .frame(width: panelSide, height: panelSide)
                        .allowsHitTesting(false)

                    orbBody
                        .frame(width: diameter, height: diameter)
                        .scaleEffect(swell * lift)
                }
            }
        }
        .opacity(isHovered || isDragging ? 1 : restingOpacity)
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0), value: isDragging)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        switch phase {
        case .listening(let mode): mode == .memo ? "Recording memo" : (isLocked ? "Listening, hands-free" : "Listening")
        case .command: "Listening for a command"
        case .processing: "Transcribing"
        case .done: "Done"
        case .error: "Dictation problem"
        case .idle: "Dictation indicator"
        }
    }

    private var glow: some View {
        let strength: Double = switch phase {
        case .listening, .command: 0.10 + 0.42 * energy
        case .processing: reduceMotion ? 0.18 : 0.14 + 0.08 * (0.5 + 0.5 * sin(time * 3.0))
        case .done, .error: 0.34
        case .idle: 0
        }
        return Circle()
            .fill(
                RadialGradient(
                    colors: [glowColor.opacity(strength), glowColor.opacity(0)],
                    center: .center,
                    startRadius: diameter * 0.32,
                    endRadius: diameter / 2 + GlassOrbGeometry.halo
                )
            )
    }

    private var orbBody: some View {
        let shape = Circle()
        return ZStack {
            liquidCore
            processingArc
            statusGlyph
            switch ring {
            case .none:
                EmptyView()
            case .hold:
                shape
                    .inset(by: diameter * 0.17)
                    .stroke(coreColor.opacity(0.7), lineWidth: 1)
            case .handsFree:
                shape
                    .inset(by: diameter * 0.12)
                    .stroke(coreColor.opacity(0.55), lineWidth: 0.75)
                shape
                    .inset(by: diameter * 0.2)
                    .stroke(coreColor.opacity(0.55), lineWidth: 0.75)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0), value: phase)
        .frame(width: diameter, height: diameter)
        .clipShape(shape)
        .modifier(GlassOrbSurface(tint: tintColor, isDark: isDark))
    }

    private var liquidCore: some View {
        Canvas(rendersAsynchronously: false) { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            let core = coreColor
            let level = CGFloat(energy)

            var blobs: [(point: CGPoint, radius: CGFloat, alpha: Double)] = []
            switch phase {
            case .listening, .command:
                // Three soft blobs drifting around the centre read as liquid;
                // the voice swells them and widens their drift.
                let base = radius * (0.42 + 0.40 * level)
                let drift: CGFloat = reduceMotion ? 0 : radius * (0.01 + 0.14 * level)
                for index in 0..<3 {
                    let i = Double(index)
                    let angle = time * (0.8 + 0.3 * i) + i * 2.09
                    let point = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * drift,
                        y: center.y + CGFloat(sin(angle)) * drift
                    )
                    blobs.append((point, base * (1 - 0.14 * CGFloat(i)), 0.55 + 0.4 * energy))
                }
            case .processing:
                let breathe: CGFloat = reduceMotion ? 0 : CGFloat(0.06 * sin(time * 3.0))
                blobs.append((center, radius * (0.42 + breathe), 0.55))
            case .done, .error:
                blobs.append((center, radius * 0.95, 0.9))
            case .idle:
                break
            }

            for blob in blobs {
                let rect = CGRect(
                    x: blob.point.x - blob.radius,
                    y: blob.point.y - blob.radius,
                    width: blob.radius * 2,
                    height: blob.radius * 2
                )
                context.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(
                        Gradient(colors: [core.opacity(blob.alpha), core.opacity(0)]),
                        center: blob.point,
                        startRadius: 0,
                        endRadius: blob.radius
                    )
                )
            }
        }
    }

    @ViewBuilder
    private var processingArc: some View {
        if phase == .processing {
            Circle()
                .inset(by: diameter * 0.14)
                .trim(from: 0, to: 0.3)
                .stroke(glowColor.opacity(0.9), style: StrokeStyle(lineWidth: max(1.5, diameter * 0.07), lineCap: .round))
                .rotationEffect(.radians(reduceMotion ? -.pi / 2 : time * 4.2))
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if phase == .done || phase == .error {
            Image(systemName: phase == .done ? "checkmark" : "exclamationmark")
                .font(.system(size: diameter * 0.36, weight: .bold))
                .foregroundStyle(.white)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .scale(scale: 0.25).combined(with: .opacity)
                )
        }
    }
}

/// The glass itself: Liquid Glass on macOS 26, a material disc with a
/// specular rim and soft shadow on earlier systems.
private struct GlassOrbSurface: ViewModifier {
    let tint: Color?
    let isDark: Bool

    func body(content: Content) -> some View {
        let shape = Circle()
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint?.opacity(0.5)), in: shape)
                .shadow(color: .black.opacity(isDark ? 0.30 : 0.14), radius: 6, y: 2)
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        if let tint {
                            shape.fill(tint.opacity(0.34))
                        }
                    }
                }
                .overlay {
                    // Specular sheen on the upper half.
                    shape
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(isDark ? 0.20 : 0.45), Color.white.opacity(0)],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                        .allowsHitTesting(false)
                }
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
                }
                .clipShape(shape)
                .shadow(color: .black.opacity(isDark ? 0.36 : 0.16), radius: 6, y: 2)
        }
    }
}

// MARK: - 01 Caret Dot & 07 Window Corner Pip (16×16 pt)

struct MicroApertureView: View {
    let phase: MicroIndicatorPhase
    let level: Double
    let isLocked: Bool
    let isDark: Bool
    let time: TimeInterval
    let reduceMotion: Bool

    var body: some View {
        let accent = MicroIndicatorPalette.accentColor(for: phase, isDark: isDark)
        let fg = MicroIndicatorPalette.foregroundInk(isDark: isDark)

        ZStack {
            Circle()
                .fill(MicroIndicatorPalette.materialFill(isDark: isDark))
                .frame(width: 16, height: 16)
                .overlay(
                    Circle()
                        .stroke(MicroIndicatorPalette.materialStroke(isDark: isDark), lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(isDark ? 0.36 : 0.14), radius: 4, y: 1)

            Canvas(rendersAsynchronously: false) { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let ringRadius = 4.6 + (phase.isVoiceReactive ? level * 0.85 : 0)
                let ringTint = phase == .command ? Color(red: 0.96, green: 0.62, blue: 0.04) : fg

                for idx in 0..<8 {
                    let angle = (Double(idx) / 8.0) * .pi * 2 - .pi / 2
                    let px = center.x + cos(angle) * ringRadius
                    let py = center.y + sin(angle) * ringRadius
                    let dotAlpha: Double
                    switch phase {
                    case .processing:
                        let wave = max(0, cos(angle - time * 4.6))
                        dotAlpha = reduceMotion ? 0.45 : (0.14 + 0.86 * pow(wave, 5))
                    case .done:
                        dotAlpha = 0.55
                    case .error:
                        dotAlpha = 0.72
                    case .listening, .command:
                        let harmonic = reduceMotion ? 0.8 : (0.62 + 0.38 * sin(time * 9.0 + Double(idx) * 2.1))
                        dotAlpha = min(1, 0.2 + 0.8 * min(1, level * 1.45) * harmonic)
                    case .idle:
                        dotAlpha = 0.15
                    }
                    let r: CGFloat = 0.78
                    let rect = CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)
                    context.fill(Path(ellipseIn: rect), with: .color(ringTint.opacity(dotAlpha)))
                }

                let coreRadius: CGFloat = switch phase {
                case .processing:
                    reduceMotion ? 1.55 : CGFloat(1.45 + 0.25 * sin(time * 3.0))
                case .done, .error:
                    2.4
                case .listening, .command:
                    CGFloat(1.4 + 1.35 * min(1, level * 1.25))
                case .idle:
                    1.2
                }
                let coreAlpha: Double = phase == .processing ? 0.65 : 1.0
                let coreRect = CGRect(
                    x: center.x - coreRadius,
                    y: center.y - coreRadius,
                    width: coreRadius * 2,
                    height: coreRadius * 2
                )
                context.fill(Path(ellipseIn: coreRect), with: .color(accent.opacity(coreAlpha)))

                if isLocked && phase.isVoiceReactive {
                    let lockRect = CGRect(x: center.x - 7.1, y: center.y - 7.1, width: 14.2, height: 14.2)
                    context.stroke(
                        Path(ellipseIn: lockRect),
                        with: .color(fg.opacity(0.55)),
                        lineWidth: 0.6
                    )
                }
            }
            .frame(width: 16, height: 16)
        }
    }
}

// MARK: - 02 Bezel Slit (68×2.5 pt)

struct BezelSlitView: View {
    let phase: MicroIndicatorPhase
    let level: Double
    let isLocked: Bool
    let time: TimeInterval
    let reduceMotion: Bool

    var body: some View {
        Canvas(rendersAsynchronously: false) { context, size in
            let midX = size.width / 2
            let height: CGFloat = 2.5
            let baseY = size.height - height

            let backRect = CGRect(x: midX - 35, y: baseY - 0.5, width: 70, height: height + 0.5)
            context.fill(Path(roundedRect: backRect, cornerRadius: 1), with: .color(Color(red: 0.024, green: 0.024, blue: 0.028)))

            let tint: Color = switch phase {
            case .done: Color(red: 0.20, green: 0.83, blue: 0.60)
            case .error: Color(red: 0.96, green: 0.36, blue: 0.36)
            case .command: Color(red: 0.96, green: 0.62, blue: 0.04)
            default: Color(red: 0.93, green: 0.93, blue: 0.95)
            }

            let isMemo: Bool = {
                if case .listening(let mode) = phase { return mode == .memo }
                return false
            }()

            for i in 0..<17 {
                let x = midX - 34 + CGFloat(i) * 4
                let dist = abs(Double(i) - 8.0) / 8.0
                var alpha: Double
                switch phase {
                case .processing:
                    if reduceMotion {
                        alpha = 0.45 - dist * 0.2
                    } else {
                        let sweep = ((time * 0.8).truncatingRemainder(dividingBy: 1.4)) - 0.2
                        let u = Double(i) / 16.0
                        alpha = 0.1 + 0.9 * exp(-pow((u - sweep) / 0.1, 2))
                    }
                case .done, .error:
                    alpha = 0.9 - dist * 0.45
                case .listening, .command:
                    let ripple = reduceMotion ? 0 : 0.08 * sin(time * 9.0 + Double(i))
                    alpha = min(1, max(0.12, (level * 1.3 - dist * 0.88) * 2.1 + 0.12 + ripple))
                    if isLocked && (i == 0 || i == 16) {
                        alpha = max(alpha, 0.78)
                    }
                case .idle:
                    alpha = 0.12
                }

                let segColor = (isMemo && i == 8) ? Color(red: 0.98, green: 0.44, blue: 0.42) : tint
                let segRect = CGRect(x: x, y: baseY, width: 3, height: height)
                context.fill(
                    Path(roundedRect: segRect, cornerRadius: 0.7),
                    with: .color(segColor.opacity(alpha))
                )
            }
        }
        .frame(width: 72, height: 8)
    }
}

// MARK: - 04 Left Margin Sliver (4 → 22 × 36 pt)

struct LeftMarginSliverView: View {
    let phase: MicroIndicatorPhase
    let level: Double
    let isLocked: Bool
    let showsStopAction: Bool
    let isHovered: Bool
    let isDark: Bool
    let time: TimeInterval
    let reduceMotion: Bool
    let onAction: () -> Void

    var body: some View {
        let expanded = isHovered && phase.isVoiceReactive
        let width: CGFloat = expanded ? 22 : 4
        let height: CGFloat = 36
        let accent = MicroIndicatorPalette.accentColor(for: phase, isDark: isDark)
        let fg = MicroIndicatorPalette.foregroundInk(isDark: isDark)
        let actionLabel = showsStopAction ? "Stop recording" : "Lock hands-free"

        ZStack(alignment: .leading) {
            let tabRadius: CGFloat = expanded ? 5 : 2
            RightRoundedTabShape(radius: tabRadius)
                .fill(MicroIndicatorPalette.materialFill(isDark: isDark))
                .overlay(
                    RightRoundedTabShape(radius: tabRadius)
                        .stroke(MicroIndicatorPalette.materialStroke(isDark: isDark), lineWidth: 0.6)
                )
                .frame(width: width, height: height)

            HStack(spacing: 3) {
                Canvas(rendersAsynchronously: false) { context, size in
                    let cy = size.height / 2
                    let isMemo: Bool = {
                        if case .listening(let mode) = phase { return mode == .memo }
                        return false
                    }()
                    for k in -2...2 {
                        let d = abs(Double(k)) / 2.0
                        var alpha: Double
                        switch phase {
                        case .processing:
                            if reduceMotion {
                                alpha = 0.55
                            } else {
                                let offset = Double(k) - sin(time * 3.2) * 2.0
                                alpha = 0.14 + 0.86 * exp(-pow(offset / 0.7, 2))
                            }
                        case .done, .error:
                            alpha = 0.9
                        case .listening, .command:
                            let shimmer = reduceMotion ? 0 : 0.06 * sin(time * 9.0 + Double(k))
                            alpha = 0.16 + 0.84 * min(1, max(0, (level * 1.4 - d * 0.78) * 1.8 + shimmer))
                            if isLocked && abs(k) == 2 {
                                alpha = max(alpha, 0.75)
                            }
                        case .idle:
                            alpha = 0.16
                        }
                        let col = (isMemo && k == 0) ? Color(red: 0.98, green: 0.44, blue: 0.42) : accent
                        let r: CGFloat = 0.85
                        let dotRect = CGRect(x: 1.5 - r, y: cy + CGFloat(k) * 6 - r, width: r * 2, height: r * 2)
                        context.fill(Path(ellipseIn: dotRect), with: .color(col.opacity(alpha)))
                    }
                }
                .frame(width: 3.5, height: height)

                if expanded {
                    Button(action: onAction) {
                        Image(systemName: showsStopAction ? "stop.fill" : "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(fg.opacity(0.9))
                            .frame(width: 13, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(actionLabel)
                    .accessibilityLabel(actionLabel)
                    .transition(.opacity)
                }
            }
            .padding(.leading, 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(phase == .command ? "Command indicator" : "Dictation indicator")
        .accessibilityAction(named: Text(actionLabel)) {
            if phase.isVoiceReactive {
                onAction()
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.22, dampingFraction: 0.85), value: expanded)
    }
}

// MARK: - 05 Corner Chamfer (22×22 pt)

struct CornerChamferView: View {
    let phase: MicroIndicatorPhase
    let level: Double
    let isLocked: Bool
    let isDark: Bool
    let time: TimeInterval
    let reduceMotion: Bool

    var body: some View {
        let accent = MicroIndicatorPalette.accentColor(for: phase, isDark: isDark)
        let fg = MicroIndicatorPalette.foregroundInk(isDark: isDark)

        ZStack(alignment: .bottomLeading) {
            QuarterCircleCornerShape()
                .fill(MicroIndicatorPalette.materialFill(isDark: isDark))
                .overlay(
                    QuarterCircleArcBorder()
                        .stroke(MicroIndicatorPalette.materialStroke(isDark: isDark), lineWidth: 0.6)
                )
                .frame(width: 22, height: 22)

            Canvas(rendersAsynchronously: false) { context, size in
                let origin = CGPoint(x: 0, y: size.height)
                let isMemo: Bool = {
                    if case .listening(let mode) = phase { return mode == .memo }
                    return false
                }()
                let arcs: [(r: Double, count: Int, a0: Double, a1: Double, offset: Double)] = [
                    (8.0, 4, 0.35, 1.22, 0.0),
                    (14.5, 6, 0.21, 1.36, 0.36),
                ]

                for (arcIndex, arc) in arcs.enumerated() {
                    for i in 0..<arc.count {
                        let t = Double(i) / Double(arc.count - 1)
                        let theta = arc.a0 + (arc.a1 - arc.a0) * t
                        let px = origin.x + cos(theta) * arc.r
                        let py = origin.y - sin(theta) * arc.r
                        var alpha: Double
                        switch phase {
                        case .processing:
                            if reduceMotion {
                                alpha = arcIndex == 0 ? 0.7 : 0.4
                            } else {
                                let sweep = 0.78 + 0.62 * sin(time * 3.4 - Double(arcIndex) * 0.6)
                                alpha = 0.14 + 0.86 * exp(-pow((theta - sweep) / 0.22, 2))
                            }
                        case .done, .error:
                            alpha = arcIndex == 0 ? 0.92 : 0.4
                        case .listening, .command:
                            let shimmer = reduceMotion ? 0.85 : (0.65 + 0.35 * sin(time * 8.0 + Double(i) * 1.9 + Double(arcIndex)))
                            alpha = min(1, 0.16 + 0.84 * max(0, (level - arc.offset * 0.4) * 1.8) * shimmer)
                        case .idle:
                            alpha = 0.16
                        }
                        let col = (isMemo && arcIndex == 0) ? Color(red: 0.98, green: 0.44, blue: 0.42) : accent
                        let r: CGFloat = 0.85
                        let dotRect = CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)
                        context.fill(Path(ellipseIn: dotRect), with: .color(col.opacity(alpha)))
                    }
                }

                if isLocked && phase.isVoiceReactive {
                    var arcPath = Path()
                    arcPath.addRelativeArc(
                        center: origin,
                        radius: 19.2,
                        startAngle: .radians(-Double.pi / 2 + 0.12),
                        delta: .radians(Double.pi / 2 - 0.24)
                    )
                    context.stroke(arcPath, with: .color(fg.opacity(0.5)), lineWidth: 0.6)
                }
            }
            .frame(width: 22, height: 22)
        }
    }
}

private struct RightRoundedTabShape: Shape {
    var radius: CGFloat

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let r = min(max(0, radius), min(rect.width, rect.height / 2))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addRelativeArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(-90),
            delta: .degrees(90)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addRelativeArc(
            center: CGPoint(x: rect.maxX - r, y: rect.maxY - r),
            radius: r,
            startAngle: .degrees(0),
            delta: .degrees(90)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct QuarterCircleCornerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.width, rect.height)
        let center = CGPoint(x: rect.minX, y: rect.maxY)
        path.move(to: center)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - radius))
        path.addRelativeArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90),
            delta: .degrees(90)
        )
        path.closeSubpath()
        return path
    }
}

private struct QuarterCircleArcBorder: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.width, rect.height)
        let center = CGPoint(x: rect.minX, y: rect.maxY)
        path.addRelativeArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90),
            delta: .degrees(90)
        )
        return path
    }
}
