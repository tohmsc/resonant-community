import AppKit

/// What the menu bar status item shows, assigned only where it differs from
/// what the button already shows.
///
/// Every assignment re-renders the item, and AppKit then refreshes the item's
/// menu-bar replicant under a RunningBoard assertion taken over synchronous
/// XPC. Recording-activity changes re-assigned identical values, which
/// blocked the main thread while the system was preparing to sleep
/// (APPLE-IOS-R3).
@MainActor
struct StatusItemAppearance {
    let image: NSImage?
    let title: String
    let toolTip: String

    /// Returns whether anything was assigned.
    @discardableResult
    func apply(to button: NSButton) -> Bool {
        var assigned = false
        if button.image !== image {
            button.image = image
            assigned = true
        }
        if button.title != title {
            button.title = title
            assigned = true
        }
        if button.toolTip != toolTip {
            button.toolTip = toolTip
            assigned = true
        }
        return assigned
    }
}

/// The menu bar icon: Resonant's dot burst, drawn as a vector template so it
/// adapts cleanly to dark, light, and translucent menu bars at every scale.
///
/// Design-engineer geometry & positioning:
/// - Canvas is `16 × 18 pt` so `midX = 8 pt` aligns on exact integer pixels at
///   both 1× and 2×, leaving a subtle `0.5 pt` horizontal margin around the
///   `15 pt` glyph while letting `NSStatusBar`'s variable-length padding govern
///   the rhythm beside Wi-Fi and Control Center.
/// - Idle (`filled: false`) uses the minimal 7-dot 2-ring small burst (`1 + 6`)
///   at `15 pt` diameter across every backing scale, matching `AppIcon.icns` at
///   16/32 px, the Windows tray icons, and the recording cutout.
/// - Recording (`filled: true`) flips to a `15 × 15 pt` rounded squircle badge
///   (`cornerRadius: 3.6 pt`) with the 7-dot small burst knocked out via
///   `.evenOdd` winding, matching solid glyphs without changing status-item width.
/// - Both states center on `(midX, midY)` (`opticalVerticalOffset = 0`) so the
///   glyph shares the vertical center axis of neighboring macOS menu bar icons.
enum StatusItemGlyph {
    struct Ring: Equatable {
        let distance: CGFloat
        let count: Int
        let radius: CGFloat
        let alpha: CGFloat
    }

    static let size = NSSize(width: 16, height: 18)
    static let burstDiameter: CGFloat = 15
    static let tileSide: CGFloat = 15
    static let tileCornerRadius: CGFloat = 3.6
    static let opticalVerticalOffset: CGFloat = 0

    static let idleRings: [Ring] = [
        Ring(distance: 0, count: 1, radius: 0.45, alpha: 1.00),
        Ring(distance: 1.0, count: 6, radius: 0.295, alpha: 0.85),
    ]

    static let tileCutoutRings: [Ring] = [
        Ring(distance: 0, count: 1, radius: 0.46, alpha: 1.00),
        Ring(distance: 1.0, count: 6, radius: 0.30, alpha: 1.00),
    ]

    static func image(filled: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let fit = min(rect.width / size.width, rect.height / size.height)
            let center = NSPoint(x: rect.midX, y: rect.midY - opticalVerticalOffset * fit)

            if filled {
                let side = tileSide * fit
                let tileRect = NSRect(
                    x: center.x - side / 2,
                    y: center.y - side / 2,
                    width: side,
                    height: side
                )
                let path = NSBezierPath(
                    roundedRect: tileRect,
                    xRadius: tileCornerRadius * fit,
                    yRadius: tileCornerRadius * fit
                )
                let maxExtent = tileCutoutRings.map { $0.distance + $0.radius }.max() ?? 1
                let unit = (side * 0.37) / maxExtent
                for ring in tileCutoutRings {
                    for dotRect in dotRects(around: center, unit: unit, ring: ring) {
                        path.appendOval(in: dotRect)
                    }
                }
                path.windingRule = .evenOdd
                NSColor.black.setFill()
                path.fill()
            } else {
                let maxExtent = idleRings.map { $0.distance + $0.radius }.max() ?? 1
                let unit = (burstDiameter * fit / 2) / maxExtent
                for ring in idleRings {
                    NSColor.black.withAlphaComponent(ring.alpha).setFill()
                    for dotRect in dotRects(around: center, unit: unit, ring: ring) {
                        NSBezierPath(ovalIn: dotRect).fill()
                    }
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Resonant"
        return image
    }

    private static func dotRects(around center: NSPoint, unit: CGFloat, ring: Ring) -> [NSRect] {
        let radius = ring.radius * unit
        return (0..<ring.count).map { index in
            let angle = (CGFloat(index) / CGFloat(ring.count)) * .pi * 2 + .pi / 2
            let x = center.x + cos(angle) * ring.distance * unit
            let y = center.y + sin(angle) * ring.distance * unit
            return NSRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
        }
    }
}
