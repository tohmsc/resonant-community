import AppKit
import SwiftUI

/// Custom animatable pill shape that matches the hardware notch curvature.
/// Port of NotchShape from boring-notch-upstream.
struct NotchShape: Shape {

    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topCornerRadius, bottomCornerRadius) }
        set {
            topCornerRadius = newValue.first
            bottomCornerRadius = newValue.second
        }
    }

    init(topCornerRadius: CGFloat = 6, bottomCornerRadius: CGFloat = 14) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
    }

    func path(in rect: CGRect) -> Path {
        let topRadius = max(0, topCornerRadius)
        let bottomRadius = max(0, bottomCornerRadius)

        // Continuous (squircle-style) corners: each corner is a cubic curve
        // with both control points at the corner vertex, which yields zero
        // curvature where the curve meets the straight edges. Arms extend
        // ~1.5× the radius along the edges so curvature ramps in gradually
        // instead of starting abruptly like a circular arc.
        let smoothing: CGFloat = 1.5

        var topArm = topRadius * smoothing
        var bottomArm = bottomRadius * smoothing

        // Keep opposing corners from overlapping on short edges.
        let verticalSpan = topArm + bottomArm
        if verticalSpan > rect.height, verticalSpan > 0 {
            let scale = rect.height / verticalSpan
            topArm *= scale
            bottomArm *= scale
        }
        if (topRadius + bottomArm) * 2 > rect.width {
            bottomArm = max(0, rect.width / 2 - topRadius)
        }

        var path = Path()

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))

        let topLeftVertex = CGPoint(x: rect.minX + topRadius, y: rect.minY)
        path.addCurve(
            to: CGPoint(x: rect.minX + topRadius, y: rect.minY + topArm),
            control1: topLeftVertex,
            control2: topLeftVertex
        )

        path.addLine(to: CGPoint(x: rect.minX + topRadius, y: rect.maxY - bottomArm))

        let bottomLeftVertex = CGPoint(x: rect.minX + topRadius, y: rect.maxY)
        path.addCurve(
            to: CGPoint(x: rect.minX + topRadius + bottomArm, y: rect.maxY),
            control1: bottomLeftVertex,
            control2: bottomLeftVertex
        )

        path.addLine(to: CGPoint(x: rect.maxX - topRadius - bottomArm, y: rect.maxY))

        let bottomRightVertex = CGPoint(x: rect.maxX - topRadius, y: rect.maxY)
        path.addCurve(
            to: CGPoint(x: rect.maxX - topRadius, y: rect.maxY - bottomArm),
            control1: bottomRightVertex,
            control2: bottomRightVertex
        )

        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY + topArm))

        let topRightVertex = CGPoint(x: rect.maxX - topRadius, y: rect.minY)
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control1: topRightVertex,
            control2: topRightVertex
        )

        path.closeSubpath()

        return path
    }
}

// MARK: - Size constants

enum NotchSizes {
    static let fallbackClosedWidth: CGFloat = 185
    static let fallbackClosedHeight: CGFloat = 36
    static let openWidth: CGFloat = 720
    static let openHeight: CGFloat = 192
    static let openExpandedHeight: CGFloat = 217
    static let idleOpenWidth: CGFloat = 480
    static let idleOpenHeight: CGFloat = 140
    static let minimalTextRowHeight: CGFloat = 44
    /// The "Holding FN · MacBook Pro Microphone" line under live dictation text.
    static let recordingMetaLineHeight: CGFloat = 16
    static let closedTopCornerRadius: CGFloat = 6
    static let closedBottomCornerRadius: CGFloat = 14
    static let openTopCornerRadius: CGFloat = 19
    static let openBottomCornerRadius: CGFloat = 24

    static func minimalStripSideWidth(for closedHeight: CGFloat) -> CGFloat {
        max(0, closedHeight - 10)
    }

    static func minimalStripContentWidth(for closedSize: CGSize) -> CGFloat {
        max(
            0,
            closedSize.width + (minimalStripSideWidth(for: closedSize.height) * 2)
        )
    }

    static func minimalStripWidth(for closedSize: CGSize) -> CGFloat {
        closedSize.width + (minimalStripSideWidth(for: closedSize.height) * 2) + 28
    }

    static func minimalStripHorizontalPadding(for closedSize: CGSize) -> CGFloat {
        max(0, (minimalStripWidth(for: closedSize) - minimalStripContentWidth(for: closedSize)) / 2)
    }

    // MARK: Meeting ears

    /// Each "ear" beside the hardware notch while a meeting records with the
    /// notch indicator: room for a dot and "1:04:07" on the left, a mic glyph,
    /// a short mic name and a speaker glyph on the right.
    static let meetingEarWidth: CGFloat = 104
    /// The longest microphone label an ear shows, ellipsis included.
    static let meetingEarMicrophoneLength = 11

    /// The meeting ears never grow below the menu bar, so they can't cover a
    /// call's toolbar, a shared screen or browser tabs.
    static func meetingStripSize(for closedSize: CGSize) -> CGSize {
        CGSize(width: closedSize.width + meetingEarWidth * 2, height: closedSize.height + 1)
    }

    /// The width each ear's content gets inside the minimal strip's side padding.
    static func meetingEarContentWidth(for closedSize: CGSize) -> CGFloat {
        let inner = meetingStripSize(for: closedSize).width - minimalStripHorizontalPadding(for: closedSize) * 2
        return max(0, (inner - closedSize.width) / 2)
    }
}

enum NotchMotion {
    // Island-style physics: opening bounces with visible overshoot, closing
    // settles critically damped. Width leads and height trails slightly so
    // the morph reads as a stretch, not a uniform scale.
    //
    // The bouncing overlay appears on every dictation, so Reduce Motion swaps
    // every spring for a short fade-style ease with no overshoot.
    private static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static var openAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.15)
            : .spring(response: 0.38, dampingFraction: 0.72, blendDuration: 0)
    }

    static var openWidthAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.15)
            : .spring(response: 0.36, dampingFraction: 0.72, blendDuration: 0)
    }

    static var openHeightAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.15)
            : .spring(response: 0.42, dampingFraction: 0.78, blendDuration: 0)
    }

    static var closeAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.15)
            : .spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)
    }

    /// Poof dismissal: the dissolving ghost covers the notch, so the real
    /// shape just gets out of the way quickly instead of visibly shrinking.
    static var poofCollapseAnimation: Animation {
        reduceMotion ? closeAnimation : .easeOut(duration: 0.12)
    }

    /// Default animation used for content transitions (uses the open spring).
    static var animation: Animation {
        openAnimation
    }

    /// CAMediaTimingFunction approximation for NSAnimationContext panel resizing.
    static var timingFunction: CAMediaTimingFunction {
        reduceMotion
            ? CAMediaTimingFunction(name: .easeOut)
            : CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)  // spring-like overshoot
    }

    /// Duration hint for NSAnimationContext (springs are time-independent but
    /// CoreAnimation needs an explicit duration).
    static var duration: Double { reduceMotion ? 0.15 : 0.42 }
}

// MARK: - Content transitions

private struct NotchBlurModifier: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        content.blur(radius: radius)
    }
}

extension AnyTransition {
    /// Island-style content swap: outgoing content blurs away while the
    /// incoming content scales in — never a hard swap.
    static var notchContentSwap: AnyTransition {
        .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.94))
                .combined(with: .modifier(
                    active: NotchBlurModifier(radius: 6),
                    identity: NotchBlurModifier(radius: 0)
                )),
            removal: .opacity
                .combined(with: .modifier(
                    active: NotchBlurModifier(radius: 10),
                    identity: NotchBlurModifier(radius: 0)
                ))
        )
    }
}

/// The closed-notch size on the screen `NSScreen.main` points at, measured
/// once per screen change instead of on every read.
///
/// `NSScreen.main` and the notch insets are window-server round trips. The
/// notch view reads this size several times per body evaluation and the
/// coordinator twice per `preferredSize`, both of which run about 20 times a
/// second while audio levels arrive. A busy window server then blocked the
/// main thread inside the notch body (APPLE-IOS-12J).
@MainActor
final class MainScreenClosedNotchSize {
    static var shared = MainScreenClosedNotchSize()

    private let cache: NotchScreenCache<Bool, CGSize>
    private var isObserving = false

    /// The defaults measure `NSScreen.main` and watch everything that can
    /// move it or change its geometry.
    init(
        invalidatingOn triggers: [NotchScreenCache<Bool, CGSize>.Trigger]? = nil,
        measure: (@MainActor () -> CGSize)? = nil
    ) {
        let measure = measure ?? {
            currentClosedNotchSize(screen: NSScreen.main ?? NSScreen.screens.first)
        }
        cache = NotchScreenCache(
            invalidatingOn: triggers ?? NotchWindowManager.targetScreenInvalidationTriggers
        ) { _ in measure() }
    }

    var value: CGSize {
        if !isObserving {
            // Observers start with the first read, so a value is never kept
            // without something watching for the change that outdates it.
            cache.startObserving()
            isObserving = true
        }
        return cache.value(for: true)
    }
}

/// The closed-notch size on the main screen. Cached; see
/// `MainScreenClosedNotchSize`.
@MainActor
func currentClosedNotchSize() -> CGSize {
    MainScreenClosedNotchSize.shared.value
}

/// Measures the closed notch on `screen`. Every call asks the window server.
@MainActor
func currentClosedNotchSize(screen: NSScreen?) -> CGSize {
    guard let screen else {
        return CGSize(width: NotchSizes.fallbackClosedWidth, height: NotchSizes.fallbackClosedHeight)
    }

    var notchWidth = NotchSizes.fallbackClosedWidth
    var notchHeight = NotchSizes.fallbackClosedHeight

    if let topLeftPadding = screen.auxiliaryTopLeftArea?.width,
       let topRightPadding = screen.auxiliaryTopRightArea?.width {
        notchWidth = max(
            NotchSizes.fallbackClosedWidth,
            screen.frame.width - topLeftPadding - topRightPadding
        )
    }

    if screen.safeAreaInsets.top > 0 {
        notchHeight = screen.safeAreaInsets.top
    } else {
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        notchHeight = max(NotchSizes.fallbackClosedHeight, menuBarHeight)
    }

    return CGSize(width: notchWidth, height: notchHeight)
}
