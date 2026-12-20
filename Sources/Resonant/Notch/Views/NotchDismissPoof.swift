import AppKit
import SwiftUI

/// The notch itself poofing away: a ghost of the open notch's black shape that
/// puffs out slightly, softens into haze, and fades. Nothing is added — at
/// t = 0 every layer sits exactly on the real notch.
struct NotchPoofGhost {
    /// One copy of the notch shape. Layers start stacked and billow apart.
    struct Layer {
        /// How far the copy drifts by the end, in points.
        let drift: CGVector
        /// Extra points added on each side (x) and below (y) as it swells.
        let swell: CGSize
        let blur: CGFloat
        /// Opacity once billowing starts; the core stays solid a beat longer
        /// so the swap with the real notch underneath is never visible.
        let opacity: Double
        let holdsSolid: Bool
    }

    /// Room around the notch footprint for the haze to spread into.
    static let margin = CGSize(width: 56, height: 52)
    static let duration: TimeInterval = 0.5

    let sourceSize: CGSize
    let bottomCornerRadius: CGFloat
    let layers: [Layer]

    var canvasSize: CGSize {
        CGSize(
            width: sourceSize.width + Self.margin.width * 2,
            height: sourceSize.height + Self.margin.height
        )
    }

    init(sourceSize: CGSize, bottomCornerRadius: CGFloat) {
        self.sourceSize = sourceSize
        self.bottomCornerRadius = bottomCornerRadius
        layers = [
            Layer(drift: .zero, swell: CGSize(width: 5, height: 4), blur: 14, opacity: 1, holdsSolid: true),
            Layer(drift: CGVector(dx: -9, dy: 5), swell: CGSize(width: 8, height: 6), blur: 18, opacity: 0.5, holdsSolid: false),
            Layer(drift: CGVector(dx: 9, dy: 5), swell: CGSize(width: 8, height: 6), blur: 18, opacity: 0.5, holdsSolid: false),
            Layer(drift: CGVector(dx: 0, dy: 9), swell: CGSize(width: 6, height: 8), blur: 20, opacity: 0.45, holdsSolid: false),
        ]
    }
}

struct NotchPoofView: View {
    let ghost: NotchPoofGhost
    let startedAt: Date

    /// The shape runs past the top of the window so blurring never thins the
    /// edge that sits flush against the top of the screen.
    private static let topOverhang: CGFloat = 24

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = min(max(timeline.date.timeIntervalSince(startedAt) / NotchPoofGhost.duration, 0), 1)
            ZStack(alignment: .top) {
                ForEach(ghost.layers.indices, id: \.self) { index in
                    layerView(ghost.layers[index], t: t)
                }
            }
            .frame(width: ghost.canvasSize.width, height: ghost.canvasSize.height, alignment: .top)
        }
        .allowsHitTesting(false)
    }

    private func layerView(_ layer: NotchPoofGhost.Layer, t: Double) -> some View {
        let eased = 1 - pow(1 - t, 3)
        let size = ghost.sourceSize
        // Solid for the first beat (covers the real notch ducking out), then
        // the whole thing thins away.
        let hold = layer.holdsSolid ? 0.16 : 0.0
        let fade = t <= hold ? 1 : pow(1 - (t - hold) / (1 - hold), 1.5)

        return NotchShape(
            topCornerRadius: NotchSizes.closedTopCornerRadius,
            bottomCornerRadius: ghost.bottomCornerRadius
        )
        .fill(Color.black)
        .frame(width: size.width, height: size.height + Self.topOverhang)
        .scaleEffect(
            x: 1 + (layer.swell.width * 2 / max(size.width, 1)) * eased,
            y: 1 + (layer.swell.height / max(size.height + Self.topOverhang, 1)) * eased,
            anchor: .top
        )
        .offset(x: layer.drift.dx * eased, y: layer.drift.dy * eased - Self.topOverhang)
        .blur(radius: layer.blur * eased)
        .opacity(layer.opacity * fade)
    }
}

/// Hosts the dismiss poof in its own click-through window. The notch panel
/// snaps back to the hardware-notch footprint when it closes (so it never
/// blocks menu bar clicks), which leaves no room for the haze to spread.
@MainActor
final class NotchPoofWindowController {
    private var window: NSPanel?
    private var hideTask: Task<Void, Never>?

    /// Poofs a notch of `sourceSize` hanging from the top center of `screen`.
    /// The ghost sits right on top of `notchPanel` so it reads as the notch
    /// itself. Returns false when nothing played (Reduce Motion).
    @discardableResult
    func play(sourceSize: CGSize, bottomCornerRadius: CGFloat, on screen: NSScreen, over notchPanel: NSPanel) -> Bool {
        // The poof is pure flourish — Reduce Motion drops it entirely.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }

        let ghost = NotchPoofGhost(sourceSize: sourceSize, bottomCornerRadius: bottomCornerRadius)
        let window = self.window ?? makeWindow()
        self.window = window
        window.level = notchPanel.level
        window.sharingType = notchPanel.sharingType

        let frame = NSRect(
            x: round(screen.frame.midX - ghost.canvasSize.width / 2),
            y: screen.frame.maxY - ghost.canvasSize.height,
            width: ghost.canvasSize.width,
            height: ghost.canvasSize.height
        )
        window.setFrame(frame, display: false)
        let host = NSHostingView(rootView: NotchPoofView(ghost: ghost, startedAt: Date()))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: ghost.canvasSize)
        window.contentView = host
        window.orderFrontRegardless()
        window.order(.above, relativeTo: notchPanel.windowNumber)

        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(NotchPoofGhost.duration + 0.1))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
        return true
    }

    func teardown() {
        hideTask?.cancel()
        hideTask = nil
        window?.close()
        window = nil
    }

    private func hide() {
        window?.orderOut(nil)
        // Drop the hosting view so the TimelineView stops ticking.
        window?.contentView = nil
    }

    private func makeWindow() -> NSPanel {
        let window = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
        return window
    }
}
