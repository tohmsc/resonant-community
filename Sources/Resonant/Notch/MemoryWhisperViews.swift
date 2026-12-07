import AppKit
import SwiftUI

/// A memory whisper as the liquid drop draws it: the row (`MemoryWhisper`)
/// plus where it is in its short life. The drop hugs whatever is on the row,
/// so every change here is also a change of width.
struct GlassPillWhisper: Equatable {
    var whisper: MemoryWhisper
    /// The muted spoken form has resolved into the written one.
    var isMorphed = true
    /// The pointer is on the row: reversible whispers show Undo.
    var isHovered = false

    init(_ whisper: MemoryWhisper, isMorphed: Bool = true, isHovered: Bool = false) {
        self.whisper = whisper
        self.isMorphed = isMorphed
        self.isHovered = isHovered
    }

    // The scale the pill is built on: 34 · 21 · 13 · 8 · 5.
    static let height: CGFloat = GlassPillMetrics.height
    static let inset: CGFloat = GlassPillMenuContent.wordsInset
    /// A row that ends in a button nests its capsule in the drop's corner.
    static let buttonTrailingInset: CGFloat = (GlassPillMetrics.height - GlassPillMetrics.disc) / 2
    static let symbolWidth: CGFloat = 13
    static let symbolGap: CGFloat = 5
    static let arrowWidth: CGFloat = 9
    static let arrowGap: CGFloat = 5
    static let buttonLeadGap: CGFloat = GlassPillMetrics.gap
    static let buttonGap: CGFloat = 5
    /// 34 + 21, on the 8 step: a single short word.
    static let minWidth: CGFloat = 56
    static let maxWidth: CGFloat = GlassPillMenuContent.wordsMaxWidth
    /// How much of the row either side of the arrow may take.
    static let maxLeadWidth: CGFloat = 89
    static let maxTextWidth: CGFloat = 144

    static let textFont = GlassPillMenuContent.wordsFont
    static let buttonFont = NSFont.systemFont(ofSize: 11, weight: .semibold)

    /// Only the spoken form is out: before the morph.
    var showsLeadOnly: Bool { whisper.morphs && !isMorphed }

    var actions: [MemoryWhisper.Action] {
        showsLeadOnly ? [] : whisper.actions(hovered: isHovered)
    }

    static func textWidth(_ text: String, max: CGFloat) -> CGFloat {
        min(max, GlassPillMenuContent.wordsTextWidth(text))
    }

    static func buttonWidth(_ label: String) -> CGFloat {
        ceil((label as NSString).size(withAttributes: [.font: buttonFont]).width) + 2 * GlassPillMetrics.gap
    }

    /// The row's contents at their natural width, before stepping.
    var naturalWidth: CGFloat {
        if let status = whisper.status {
            return Self.textWidth(status, max: Self.maxTextWidth) + 2 * Self.inset
        }
        var width = Self.inset
        if let lead = whisper.lead {
            width += Self.textWidth(lead, max: Self.maxLeadWidth)
            if !showsLeadOnly {
                width += 2 * Self.arrowGap + Self.arrowWidth
                width += Self.textWidth(whisper.text, max: Self.maxTextWidth)
            }
        } else {
            if whisper.symbol != nil {
                width += Self.symbolWidth + Self.symbolGap
            }
            width += Self.textWidth(whisper.text, max: Self.maxTextWidth)
        }
        let buttons = actions
        if buttons.isEmpty {
            width += Self.inset
        } else {
            width += Self.buttonLeadGap
            width += buttons.map { Self.buttonWidth($0.label) }.reduce(0, +)
            width += CGFloat(buttons.count - 1) * Self.buttonGap
            width += Self.buttonTrailingInset
        }
        return width
    }

    /// One row, as tall as the pill, hugging its contents in steps of 8
    /// (about 56 for a spoken word, 96 once it resolves, 144 with Undo).
    var size: CGSize {
        let step = GlassPillMetrics.gap
        let stepped = ((naturalWidth + 1) / step).rounded(.up) * step
        return CGSize(width: min(Self.maxWidth, max(Self.minWidth, stepped)), height: Self.height)
    }
}

/// How a part of the whisper row arrives or leaves: through a soft blur,
/// the same softness the live words have at the bubble's edge.
private struct GlassPillWhisperResolve: ViewModifier {
    let blur: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .blur(radius: blur)
            .opacity(opacity)
    }
}

extension AnyTransition {
    /// A 2.5 pt blur cross-dissolve (`GlassPillWordsStream.edgeBlur`).
    static var glassPillWhisperResolve: AnyTransition {
        .modifier(
            active: GlassPillWhisperResolve(blur: GlassPillWordsStream.edgeBlur, opacity: 0),
            identity: GlassPillWhisperResolve(blur: 0, opacity: 1)
        )
    }
}

/// The inside of a memory whisper's drop: `spoken → written`, or one short
/// message, with its actions inline. One line, monochrome, no badge, no
/// countdown, no close button.
struct GlassPillWhisperRow: View {
    let whisper: GlassPillWhisper
    var onAction: (MemoryWhisper.Action) -> Void = { _ in }

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The morph and the reveal of Undo ride the drop's own resize
    /// (`GlassPillMotion.slideAcross`, 0.19 s).
    static let resolveAnimation = Animation.easeOut(duration: 0.19)
    static let calmAnimation = Animation.easeOut(duration: 0.12)

    private var resolve: AnyTransition {
        reduceMotion ? .opacity : .glassPillWhisperResolve
    }

    var body: some View {
        let row = whisper.whisper
        let buttons = whisper.actions
        let size = whisper.size
        HStack(spacing: 0) {
            if let status = row.status {
                Text(status)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.detail)
                    .lineLimit(1)
                    .transition(resolve)
            } else {
                if let lead = row.lead {
                    Text(lead)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.detail)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: GlassPillWhisper.maxLeadWidth)
                    if !whisper.showsLeadOnly {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(palette.hint)
                            .frame(width: GlassPillWhisper.arrowWidth)
                            .padding(.horizontal, GlassPillWhisper.arrowGap)
                            .transition(resolve)
                            .accessibilityHidden(true)
                        message(row.text)
                            .transition(resolve)
                    }
                } else {
                    if let symbol = row.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.symbol)
                            .frame(width: GlassPillWhisper.symbolWidth)
                            .padding(.trailing, GlassPillWhisper.symbolGap)
                            .accessibilityHidden(true)
                    }
                    message(row.text)
                }
                ForEach(Array(buttons.enumerated()), id: \.element) { index, action in
                    GlassPillFixButton(label: action.label) { onAction(action) }
                        .padding(.leading, index == 0 ? GlassPillWhisper.buttonLeadGap : GlassPillWhisper.buttonGap)
                        .transition(resolve)
                }
            }
        }
        .padding(.leading, GlassPillWhisper.inset)
        .padding(.trailing, buttons.isEmpty ? GlassPillWhisper.inset : GlassPillWhisper.buttonTrailingInset)
        .frame(width: size.width, height: size.height)
        .animation(reduceMotion ? Self.calmAnimation : Self.resolveAnimation, value: whisper)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.plainText)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: GlassPillWhisper.maxTextWidth)
    }
}

/// Resonant's `1 + 6` mark in the disc while a whisper is out. When the
/// whisper is absorbed the mark answers with one beat
/// (`GlassPillProcessingMark.absorptionPulse`); under Reduce Motion it
/// holds still.
struct GlassPillWhisperMark: View {
    /// When the beat starts. Nil: at rest.
    var pulseStartsAt: Date?
    /// A fixed beat (snapshots and previews).
    var fixedPulse: GlassPillProcessingMark.AbsorptionPulse? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Group {
            if let fixedPulse {
                Self.draw(pulse: fixedPulse, ink: palette.ink)
            } else if let pulseStartsAt, !reduceMotion {
                TimelineView(.animation) { context in
                    Self.draw(
                        pulse: GlassPillProcessingMark.absorptionPulse(
                            elapsed: context.date.timeIntervalSince(pulseStartsAt),
                            reduceMotion: false
                        ),
                        ink: palette.ink
                    )
                }
            } else {
                Self.draw(pulse: nil, ink: palette.ink)
            }
        }
        .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
        .accessibilityHidden(true)
    }

    static func draw(pulse: GlassPillProcessingMark.AbsorptionPulse?, ink: Color) -> some View {
        Canvas { graphics, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            if let pulse, pulse.haloAlpha > 0.002 {
                let radius = pulse.haloRadius
                let ring = Path(ellipseIn: CGRect(
                    x: mid.x - radius,
                    y: mid.y - radius,
                    width: 2 * radius,
                    height: 2 * radius
                ))
                graphics.stroke(
                    ring,
                    with: .color(ink.opacity(pulse.haloAlpha)),
                    lineWidth: GlassPillProcessingMark.absorptionHaloWidth
                )
            }
            for dot in GlassPillProcessingMark.absorptionDots(pulse) where dot.opacity > 0.002 {
                let rect = CGRect(
                    x: mid.x + dot.centre.x - dot.radius,
                    y: mid.y + dot.centre.y - dot.radius,
                    width: 2 * dot.radius,
                    height: 2 * dot.radius
                )
                graphics.fill(Path(ellipseIn: rect), with: .color(ink.opacity(dot.opacity)))
            }
        }
    }
}
