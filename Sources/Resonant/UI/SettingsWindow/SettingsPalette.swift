import AppKit
import SwiftUI

enum SettingsPalette {
    static let windowBackground = adaptiveColor(
        light: NSColor(srgbRed: 1.0000, green: 1.0000, blue: 1.0000, alpha: 1),
        dark: NSColor(srgbRed: 0.0392, green: 0.0392, blue: 0.0392, alpha: 1)
    )
    static let sidebarBackground = adaptiveColor(
        light: NSColor(srgbRed: 0.9804, green: 0.9804, blue: 0.9804, alpha: 1),
        dark: NSColor(srgbRed: 0.0667, green: 0.0667, blue: 0.0667, alpha: 1)
    )
    static let modalSidebarBackground = adaptiveColor(
        light: NSColor(srgbRed: 0.9804, green: 0.9804, blue: 0.9804, alpha: 1),
        dark: NSColor(srgbRed: 0.0667, green: 0.0667, blue: 0.0667, alpha: 1)
    )
    static let cardBackground = adaptiveColor(
        light: NSColor(srgbRed: 1.0000, green: 1.0000, blue: 1.0000, alpha: 1),
        dark: NSColor(srgbRed: 0.0588, green: 0.0588, blue: 0.0588, alpha: 1)
    )
    static let border = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.08),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.09)
    )
    /// Monochrome: emphasis is ink (black on light, white on dark), matching
    /// the web UI. The only colour left is semantic (recording red, status).
    static let ink = adaptiveColor(
        light: NSColor(srgbRed: 0.0392, green: 0.0392, blue: 0.0392, alpha: 1),
        dark: NSColor(srgbRed: 0.9804, green: 0.9804, blue: 0.9804, alpha: 1)
    )
    static let accent = ink

    static let modalBorder = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.12),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.13)
    )

    static let elevatedBackground = adaptiveColor(
        light: NSColor(srgbRed: 0.9804, green: 0.9804, blue: 0.9804, alpha: 1),
        dark: NSColor(srgbRed: 0.0784, green: 0.0784, blue: 0.0784, alpha: 1)
    )

    static let mutedCardBackground = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.035),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.06)
    )

    static let accentFill = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.06),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.10)
    )

    static let accentBorder = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.14),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.20)
    )

    static let infoFill = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.04),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.06)
    )

    static let infoBorder = adaptiveColor(
        light: NSColor(calibratedWhite: 0.0, alpha: 0.08),
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.10)
    )

    static let infoText = adaptiveColor(
        light: NSColor(srgbRed: 0.3216, green: 0.3216, blue: 0.3216, alpha: 1),
        dark: NSColor(srgbRed: 0.6392, green: 0.6392, blue: 0.6392, alpha: 1)
    )

    static let destructiveFill = adaptiveColor(
        light: NSColor.systemRed.withAlphaComponent(0.10),
        dark: NSColor.systemRed.withAlphaComponent(0.18)
    )

    static let destructiveBorder = adaptiveColor(
        light: NSColor.systemRed.withAlphaComponent(0.14),
        dark: NSColor.systemRed.withAlphaComponent(0.24)
    )

    static let timelineTrack = adaptiveColor(
        light: NSColor(white: 0.0, alpha: 0.06),
        dark: NSColor(white: 1.0, alpha: 0.08)
    )

    static let warmBackdrop = adaptiveColor(
        light: NSColor(srgbRed: 1.0000, green: 1.0000, blue: 1.0000, alpha: 1),
        dark: NSColor(srgbRed: 0.0392, green: 0.0392, blue: 0.0392, alpha: 1)
    )

    static let shadow = Color.black.opacity(0.05)
    static let subtleShadow = Color.black.opacity(0.025)

    // Semantic accents, shared across feed, journal, and progression surfaces.
    // Prefer these over per-view Color(red:green:blue:) literals.
    static let semanticBlue = Color(red: 0.22, green: 0.52, blue: 0.93)
    static let semanticGreen = Color(red: 0.27, green: 0.67, blue: 0.44)
    static let semanticAmber = Color(red: 0.89, green: 0.59, blue: 0.16)
    static let semanticRed = Color(red: 0.74, green: 0.28, blue: 0.24)

    static var pageGradient: LinearGradient {
        LinearGradient(
            colors: [windowBackground],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var cardGradient: LinearGradient {
        LinearGradient(
            colors: [cardBackground],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func adaptiveColor(light: NSColor, dark: NSColor) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark])
                return (match == .darkAqua || match == .vibrantDark) ? dark : light
            }
        )
    }
}
