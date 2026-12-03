import SwiftUI
import UIKit

// Resonant design system for iOS, shared by `ResonantMobile` and `ResonantKeyboard`.
//
// Mirrors the macOS WebUI tokens in `WebUI/src/styles.css`: monochrome ink on paper in light
// mode, cool slate in dark mode, 1px hairlines instead of shadows, mono tabular numerals, and a
// single colour (`live`) reserved for "recording right now". Ink is the accent: primary buttons
// are ink-filled, selected states are ink, nothing is tinted blue.
//
// Kept dependency-free (SwiftUI + UIKit only) and allocation-light so the keyboard extension
// stays well under its memory ceiling. No images, no fonts, no sparkle/star glyphs.

// MARK: - Colour tokens

enum RColor {
    /// Page canvas. web `--bg`.
    static let bg = dynamic(light: 0xFFFFFF, dark: 0x161A1F)
    /// Cards and grouped surfaces. web `--bg-2`.
    static let bg2 = dynamic(light: 0xFAFAFA, dark: 0x1A1F25)
    /// Wells, inactive chips, tracks. web `--bg-3`.
    static let bg3 = dynamic(light: 0xF4F4F4, dark: 0x22272F)
    /// Lifted surfaces (sheets, key caps in dark). web floating `--bg`.
    static let raised = dynamic(light: 0xFFFFFF, dark: 0x1D2229)

    static let ink = dynamic(light: 0x0A0A0A, dark: 0xF3F5F7)
    static let ink2 = dynamic(light: 0x525252, dark: 0xB6BBC2)
    static let ink3 = dynamic(light: 0x707070, dark: 0x9399A1)

    /// Hairline. web `--line` (7% ink / 8% slate).
    static let line = dynamic(light: 0x000000, lightAlpha: 0.07, dark: 0xC9D2DE, darkAlpha: 0.08)
    /// Stronger hairline for controls. web `--line-2`.
    static let line2 = dynamic(light: 0x000000, lightAlpha: 0.12, dark: 0xC9D2DE, darkAlpha: 0.14)

    /// Ink-filled primary controls and the text on them. web `--fill` / `--on-fill`.
    static let fill = ink
    static let onFill = dynamic(light: 0xFFFFFF, dark: 0x161A1F)

    /// The only colour in the product: recording / listening. web `--live`.
    static let live = Color(uiColor: UIColor(rgb: 0xE5484D))
    /// Red text that clears 4.5:1 on paper and slate. web `--live-text`.
    static let liveText = dynamic(light: 0xC4262B, dark: 0xFF6B6F)

    /// Always-dark studio canvas for Room Mode recording, independent of system appearance.
    static let studio = Color(uiColor: UIColor(rgb: 0x0E1217))
    static let studioRaised = Color(uiColor: UIColor(rgb: 0x1A1F25))
    static let studioInk = Color(uiColor: UIColor(rgb: 0xF3F5F7))
    static let studioInk3 = Color(uiColor: UIColor(rgb: 0x9399A1))
    static let studioLine = Color(uiColor: UIColor(rgb: 0xC9D2DE, alpha: 0.12))

    private static func dynamic(
        light: UInt32,
        lightAlpha: CGFloat = 1,
        dark: UInt32,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(rgb: dark, alpha: darkAlpha)
                : UIColor(rgb: light, alpha: lightAlpha)
        })
    }
}

extension UIColor {
    convenience init(rgb: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: alpha
        )
    }
}

// MARK: - Spacing, radii, sizes (4pt grid, same scale as the web `--s-*`)

enum RSpace {
    static let half: CGFloat = 2
    static let s1: CGFloat = 4
    static let s2: CGFloat = 8
    static let s3: CGFloat = 12
    static let s4: CGFloat = 16
    static let s5: CGFloat = 20
    static let s6: CGFloat = 24
    static let s8: CGFloat = 32
    static let s10: CGFloat = 40
    static let s12: CGFloat = 48
}

enum RRadius {
    static let chip: CGFloat = 12
    static let control: CGFloat = 8
    static let well: CGFloat = 10
    static let card: CGFloat = 14
    static let key: CGFloat = 7
}

enum RSize {
    /// Minimum comfortable thumb target.
    static let touch: CGFloat = 44
    static let control: CGFloat = 44
    static let controlSmall: CGFloat = 32
    static let chip: CGFloat = 24
}

// MARK: - Typography

extension Font {
    /// Uppercase mono label above a group. web `.eyebrow`.
    static let rEyebrow = Font.system(size: 11, weight: .medium, design: .monospaced)
    /// Screen and card titles: tight, confident, not shouty.
    static let rTitle = Font.system(size: 22, weight: .semibold)
    static let rHeadline = Font.system(size: 15, weight: .semibold)
    static let rBody = Font.system(size: 15)
    static let rCallout = Font.system(size: 13)
    static let rCaption = Font.system(size: 12)
    /// Mono numerals for counts, durations and timestamps.
    static let rMono = Font.system(size: 12, weight: .medium, design: .monospaced)
    /// Large tabular timer.
    static func rTimer(_ size: CGFloat) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }
    /// Long-form reading text (summaries, notes, transcripts).
    static let rReading = Font.system(size: 16, weight: .regular, design: .default)
}

struct REyebrow: View {
    let text: String
    var color: Color = RColor.ink3

    init(_ text: String, color: Color = RColor.ink3) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text.uppercased())
            .font(.rEyebrow)
            .tracking(0.6)
            .foregroundStyle(color)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Surfaces

struct RCardModifier: ViewModifier {
    var padding: CGFloat = RSpace.s4
    var fill: Color = RColor.bg2
    var radius: CGFloat = RRadius.card

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(RColor.line, lineWidth: 1)
            )
    }
}

extension View {
    /// Card surface: `bg-2` with a 1px hairline, no shadow. web `.set-card`.
    func rCard(padding: CGFloat = RSpace.s4, fill: Color = RColor.bg2, radius: CGFloat = RRadius.card) -> some View {
        modifier(RCardModifier(padding: padding, fill: fill, radius: radius))
    }

    /// Inset well inside a card: canvas fill with hairline. web `.cal-accts ul`.
    func rWell(padding: CGFloat = RSpace.s3) -> some View {
        modifier(RCardModifier(padding: padding, fill: RColor.bg, radius: RRadius.well))
    }

    /// 1px hairline drawn on the top edge of a row.
    func rHairlineTop(_ show: Bool = true) -> some View {
        overlay(alignment: .top) {
            if show {
                Rectangle().fill(RColor.line).frame(height: 1)
            }
        }
    }
}

// MARK: - Status chip (web `.set-badge` + `.set-dot`)

struct RStatusChip: View {
    enum Tone {
        /// Neutral, inactive: ink-3 dot on bg-3.
        case idle
        /// Healthy / connected: ink dot on canvas with a stronger hairline.
        case on
        /// Recording or listening: live dot.
        case live
        /// Something needs attention: live-text label.
        case alert
    }

    let label: String
    var tone: Tone = .idle
    var showsDot = true
    var pulses = false

    @State private var pulse = false

    var body: some View {
        HStack(spacing: RSpace.s1 + RSpace.half) {
            if showsDot {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .opacity(pulses && pulse ? 0.35 : 1)
            }
            Text(label)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, RSpace.s2)
        .frame(height: RSize.chip)
        .background(background, in: Capsule())
        .overlay(Capsule().strokeBorder(tone == .on ? RColor.line2 : RColor.line, lineWidth: 1))
        .onAppear {
            guard pulses else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var dotColor: Color {
        switch tone {
        case .idle: return RColor.ink3
        case .on: return RColor.ink
        case .live: return RColor.live
        case .alert: return RColor.liveText
        }
    }

    private var textColor: Color {
        switch tone {
        case .idle: return RColor.ink3
        case .on: return RColor.ink
        case .live: return RColor.ink
        case .alert: return RColor.liveText
        }
    }

    private var background: Color {
        tone == .on || tone == .live ? RColor.bg : RColor.bg3
    }
}

// MARK: - Buttons (web `.btn.p` / `.btn.s` / `.btn.g`)

struct RButtonStyle: ButtonStyle {
    enum Kind {
        /// Ink fill, paper text.
        case primary
        /// Canvas fill with hairline.
        case secondary
        /// Text only; tints on press.
        case ghost
        /// Solid live red (stop / save recording).
        case live
    }

    var kind: Kind = .primary
    var height: CGFloat = RSize.control
    var fullWidth = false

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: height < 40 ? 13 : 15, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, height < 40 ? RSpace.s3 : RSpace.s4)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: height)
            .foregroundStyle(foreground)
            .background(background(pressed: configuration.isPressed), in: shape)
            .overlay(shape.strokeBorder(kind == .secondary ? RColor.line2 : .clear, lineWidth: 1))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: configuration.isPressed)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: height < 40 ? RRadius.control : RRadius.well, style: .continuous)
    }

    private var foreground: Color {
        switch kind {
        case .primary: return RColor.onFill
        case .secondary, .ghost: return RColor.ink
        case .live: return .white
        }
    }

    private func background(pressed: Bool) -> Color {
        switch kind {
        case .primary: return pressed ? RColor.ink2 : RColor.fill
        case .secondary: return pressed ? RColor.bg3 : RColor.bg
        case .ghost: return pressed ? RColor.line2 : .clear
        case .live: return pressed ? RColor.liveText : RColor.live
        }
    }
}

extension ButtonStyle where Self == RButtonStyle {
    static func resonant(_ kind: RButtonStyle.Kind = .primary, height: CGFloat = RSize.control, fullWidth: Bool = false) -> RButtonStyle {
        RButtonStyle(kind: kind, height: height, fullWidth: fullWidth)
    }
}

/// Press feedback for custom tappable surfaces (cards, rows) without restyling them.
struct RPressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.85), value: configuration.isPressed)
    }
}

// MARK: - Haptics

/// Thin wrapper over `UIImpactFeedbackGenerator` / `UINotificationFeedbackGenerator`.
/// Generators are created lazily on first use and reused, so the keyboard extension only pays
/// for the ones it touches. In the keyboard, iOS plays these only with Full Access enabled.
@MainActor
enum RHaptics {
    private static var lightGen: UIImpactFeedbackGenerator?
    private static var mediumGen: UIImpactFeedbackGenerator?
    private static var rigidGen: UIImpactFeedbackGenerator?
    private static var softGen: UIImpactFeedbackGenerator?
    private static var notifyGen: UINotificationFeedbackGenerator?
    private static var selectGen: UISelectionFeedbackGenerator?

    /// Key taps, punctuation, chips.
    static func tap() {
        impact(&lightGen, .light, intensity: 0.7)
    }

    /// Starting something: record, dictate, wake.
    static func start() {
        impact(&mediumGen, .medium, intensity: 0.9)
    }

    /// Stopping or committing: stop recording, release dictation, save.
    static func stop() {
        impact(&rigidGen, .rigid, intensity: 0.85)
    }

    /// Soft acknowledgement: pause/resume, marks, scrub jumps.
    static func soft() {
        impact(&softGen, .soft, intensity: 0.8)
    }

    static func selection() {
        if selectGen == nil { selectGen = UISelectionFeedbackGenerator() }
        selectGen?.selectionChanged()
    }

    static func success() {
        notification(.success)
    }

    static func warning() {
        notification(.warning)
    }

    static func error() {
        notification(.error)
    }

    /// Warms the Taptic Engine ahead of an expected press (e.g. touch-down on the mic).
    static func prepare() {
        if mediumGen == nil { mediumGen = UIImpactFeedbackGenerator(style: .medium) }
        mediumGen?.prepare()
    }

    private static func impact(
        _ generator: inout UIImpactFeedbackGenerator?,
        _ style: UIImpactFeedbackGenerator.FeedbackStyle,
        intensity: CGFloat
    ) {
        if generator == nil { generator = UIImpactFeedbackGenerator(style: style) }
        generator?.impactOccurred(intensity: intensity)
    }

    private static func notification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        if notifyGen == nil { notifyGen = UINotificationFeedbackGenerator() }
        notifyGen?.notificationOccurred(type)
    }
}

// MARK: - Live level meter

/// Smoothed, symmetric bar meter driven by a single 0…1 `level` (keyboard dictation, record
/// header). Renders in a `Canvas` at display rate only while `isActive`; when idle it draws a
/// calm flat line, so it costs nothing on a resting keyboard.
struct RLiveLevelBars: View {
    var level: Float
    var isActive: Bool
    var barCount: Int = 13
    var color: Color = RColor.ink
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 3
    var minHeight: CGFloat = 3

    @State private var smoother = LevelSmoother()

    var body: some View {
        Group {
            if isActive {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    canvas(time: timeline.date.timeIntervalSinceReferenceDate, active: true)
                }
            } else {
                canvas(time: 0, active: false)
            }
        }
        .accessibilityHidden(true)
    }

    private func canvas(time: TimeInterval, active: Bool) -> some View {
        let target = active ? CGFloat(max(0, min(1, level))) : 0
        let smoothed = active ? smoother.step(toward: target, at: time) : smoother.reset()
        return Canvas { context, size in
            let count = max(1, barCount)
            let totalWidth = CGFloat(count) * barWidth + CGFloat(count - 1) * spacing
            var x = (size.width - totalWidth) / 2
            let mid = CGFloat(count - 1) / 2
            for index in 0..<count {
                // Bell-shaped envelope so the centre bars lead and the edges trail.
                let distance = abs(CGFloat(index) - mid) / max(mid, 1)
                let envelope = 1 - distance * distance * 0.6
                // Gentle per-bar shimmer keeps the shape organic instead of a uniformly scaled block.
                let shimmer = active ? 0.78 + 0.22 * sin(time * (5.2 + Double(index) * 0.37) + Double(index) * 1.3) : 1
                let amplitude = max(0, smoothed * envelope * CGFloat(shimmer))
                let height = max(minHeight, amplitude * size.height)
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: barWidth, height: height)
                context.fill(
                    Path(roundedRect: rect, cornerRadius: barWidth / 2, style: .continuous),
                    with: .color(color.opacity(active ? 1 : 0.35))
                )
                x += barWidth + spacing
            }
        }
    }
}

/// Exponential smoothing that lives outside SwiftUI state so per-frame updates never trigger
/// extra view invalidations.
final class LevelSmoother {
    private var value: CGFloat = 0
    private var lastTime: TimeInterval = 0

    func step(toward target: CGFloat, at time: TimeInterval) -> CGFloat {
        let dt = lastTime == 0 ? 1.0 / 30.0 : min(0.1, max(0, time - lastTime))
        lastTime = time
        // Fast attack, slower release: feels responsive without flicker.
        let rate: CGFloat = target > value ? 18 : 7
        let alpha = 1 - CGFloat(exp(-Double(rate) * dt))
        value += (target - value) * alpha
        return value
    }

    func reset() -> CGFloat {
        value = 0
        lastTime = 0
        return 0
    }
}

// MARK: - Formatting

enum RFormat {
    /// `04:07` or `1:04:07`.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// `4:07` for scrubbers.
    static func shortClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// `42m`, `1h 05m`, `38s`.
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? String(format: "%dh %02dm", h, m) : "\(m)m"
    }
}
