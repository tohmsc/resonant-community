import AppKit
import SwiftUI

/// A memory whisper as the liquid drop draws it: what it says (`MemoryWhisper`)
/// plus where it is in its short life. Its layout and size are in
/// `GlassPillWhisperLayout.swift`.
struct GlassPillWhisper: Equatable {
    var whisper: MemoryWhisper
    /// The muted spoken form has resolved into the written one.
    var isMorphed = true
    /// The pointer is on the drop: its quiet buttons fill in.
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
    /// 42 characters of an edit on one line. As wide as a drop can be and stay
    /// in the Glass Circle's panel when the circle sits at a screen's edge.
    static let maxWidth: CGFloat = 304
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
