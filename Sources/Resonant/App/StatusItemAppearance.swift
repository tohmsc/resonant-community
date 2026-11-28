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

/// The menu bar icon: the app icon's rounded diamond, drawn as a vector so it
/// is crisp at every scale and sits in the menu bar like the system's icons.
///
/// - It fills its whole 15pt box (no transparent margin), so the gap to the
///   neighbouring icons is the system's own status item padding.
/// - It is centred as drawn. A diamond is symmetric, so no optical nudge.
/// - 15pt with a 1.6pt stroke matches the size and weight of the system
///   icons beside it (Wi-Fi, Spotlight) and the app icon's proportions.
/// - Recording fills the same outline, so the icon never changes size.
enum StatusItemGlyph {
    static let size = NSSize(width: 15, height: 15)
    static let lineWidth: CGFloat = 1.6
    /// Corner radius on the stroke's centre line; matches the app icon's soft tips.
    static let cornerRadius: CGFloat = 1.6

    static func image(filled: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let path = diamond(in: rect)
            NSColor.black.set()
            if filled { path.fill() }
            path.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Resonant"
        return image
    }

    /// A rounded square turned 45°, sized so its outer edge (stroke included)
    /// touches all four sides of `rect`.
    static func diamond(in rect: NSRect) -> NSBezierPath {
        let half = min(rect.width, rect.height) / 2
        // Outer tip distance from centre = (side/2 − r)·√2 + r + lineWidth/2.
        let sideHalf = (half - cornerRadius - lineWidth / 2) / 2.squareRoot() + cornerRadius
        let square = NSRect(x: -sideHalf, y: -sideHalf, width: sideHalf * 2, height: sideHalf * 2)
        let path = NSBezierPath(roundedRect: square, xRadius: cornerRadius, yRadius: cornerRadius)
        var transform = AffineTransform(rotationByDegrees: 45)
        transform.append(AffineTransform(translationByX: rect.midX, byY: rect.midY))
        path.transform(using: transform)
        path.lineWidth = lineWidth
        path.lineJoinStyle = .round
        return path
    }
}
