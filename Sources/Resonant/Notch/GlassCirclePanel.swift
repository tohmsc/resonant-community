import AppKit

/// Borderless non-activating panel that allows transparent liquid-glass margins to
/// overhang screen edges without AppKit pushing the visible 34 × 34 circle off-target.
final class GlassCirclePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

final class GlassCircleContainerView: NSView {
    override var isFlipped: Bool { false }
}
