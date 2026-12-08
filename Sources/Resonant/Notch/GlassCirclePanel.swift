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
    var onPointerMoved: ((TimeInterval) -> Void)?

    private var trackingArea: NSTrackingArea?

    func refreshTrackingArea() {
        rebuildTrackingArea()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        rebuildTrackingArea()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuildTrackingArea()
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerMoved?(event.timestamp)
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMoved?(event.timestamp)
    }

    override func mouseExited(with event: NSEvent) {
        onPointerMoved?(event.timestamp)
    }

    private func rebuildTrackingArea() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard let window, window.isVisible else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }
}
