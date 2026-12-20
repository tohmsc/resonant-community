import AppKit
import ApplicationServices
import Foundation
import os

enum CaretAnchorTier: String, Equatable, Sendable {
    case caretRange
    case focusedElement
    case pointer
}

struct CaretAnchorResult: Equatable, Sendable {
    let origin: CGPoint
    let tier: CaretAnchorTier
}

struct MicroScreenSnapshot: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let visibleFrame: CGRect
}

/// One Accessibility read for the caret dot or window pip. `element` is the
/// focused element (caret) or window (pip) the read used, kept so the next
/// frame can skip the focus lookup. AXUIElement is a CF type that is safe to
/// pass between threads.
struct MicroTrackedAnchorRead: @unchecked Sendable {
    var element: AXUIElement?
    var caretRect: CGRect?
    var elementRect: CGRect?
    var windowRect: CGRect?
    var didFullResolve: Bool

    init(
        element: AXUIElement? = nil,
        caretRect: CGRect? = nil,
        elementRect: CGRect? = nil,
        windowRect: CGRect? = nil,
        didFullResolve: Bool
    ) {
        self.element = element
        self.caretRect = caretRect
        self.elementRect = elementRect
        self.windowRect = windowRect
        self.didFullResolve = didFullResolve
    }

    /// Nothing usable came back: neither caret, field nor window.
    var isEmpty: Bool {
        caretRect == nil && elementRect == nil && windowRect == nil
    }
}

/// Resolves screen and Accessibility coordinates for the floating dictation
/// indicators (`glassOrb`, `caretDot`, `bezelSlit`, `leftMarginSliver`,
/// `cornerChamfer`, `windowCornerPip`).
@MainActor
enum MicroIndicatorAnchorResolver {
    nonisolated private static let manualAXEnabledPIDs = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
    nonisolated private static let visualDotDiameter: CGFloat = 16

    static func captureScreenSnapshots() -> [MicroScreenSnapshot] {
        NSScreen.screens.map { screen in
            MicroScreenSnapshot(
                displayID: screen.displayID,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
    }

    nonisolated static func resolvePinnedScreen(
        pinnedDisplayId: Int?,
        screens: [MicroScreenSnapshot]
    ) -> MicroScreenSnapshot? {
        guard let pinnedDisplayId else { return nil }
        let cgId = CGDirectDisplayID(pinnedDisplayId)
        return screens.first(where: { $0.displayID == cgId })
    }

    nonisolated static func resolveTargetScreen(
        pinnedDisplayId: Int?,
        screens: [MicroScreenSnapshot],
        mouseLocation: CGPoint,
        preferredDisplayID: CGDirectDisplayID? = nil
    ) -> MicroScreenSnapshot? {
        if let pinned = resolvePinnedScreen(pinnedDisplayId: pinnedDisplayId, screens: screens) {
            return pinned
        }
        if let preferredDisplayID,
           let preferred = screens.first(where: { $0.displayID == preferredDisplayID }) {
            return preferred
        }
        if let hovered = screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return hovered
        }
        return screens.first
    }

    nonisolated static func resolveDropScreen(
        rect: CGRect,
        screens: [MicroScreenSnapshot]
    ) -> MicroScreenSnapshot? {
        guard !screens.isEmpty else { return nil }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let containing = screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        if !rect.isEmpty {
            let bestOverlap = screens
                .map { screen -> (screen: MicroScreenSnapshot, area: CGFloat) in
                    let intersection = screen.frame.intersection(rect)
                    let area = intersection.isNull ? 0 : intersection.width * intersection.height
                    return (screen, area)
                }
                .max { $0.area < $1.area }
            if let bestOverlap, bestOverlap.area > 0 {
                return bestOverlap.screen
            }
        }
        return screens.min {
            BottomDictationPillController.squaredDistance(from: center, to: $0.frame)
                < BottomDictationPillController.squaredDistance(from: center, to: $1.frame)
        }
    }

    nonisolated static func primaryScreenMaxY(from screens: [MicroScreenSnapshot]) -> CGFloat {
        screens.first?.frame.maxY ?? 0
    }

    // MARK: - Pure Coordinate Geometry (Unit-Testable)

    /// Converts a macOS Accessibility rect (origin at top-left of the primary
    /// display, +y downward) to AppKit screen coordinates (+y upward).
    nonisolated static func appKitRect(fromAXRect axRect: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(
            x: axRect.origin.x,
            y: primaryScreenMaxY - axRect.origin.y - axRect.height,
            width: axRect.width,
            height: axRect.height
        )
    }

    /// Rejects degenerate `{0, 0, 0, 0}`, NaN, or oversized whole-pane rects
    /// returned by canvas/custom-rendered apps when querying caret bounds.
    nonisolated static func isPlausibleCaretRect(_ rect: CGRect, screenFrames: [CGRect]) -> Bool {
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.height >= 4,
              rect.height <= 120,
              rect.width >= 0,
              rect.width <= 200 else {
            return false
        }
        if rect.origin == .zero && rect.size.width == 0 && rect.size.height == 0 {
            return false
        }
        guard !screenFrames.isEmpty else { return true }
        let toleranceRect = CGRect(
            x: rect.origin.x,
            y: rect.origin.y,
            width: max(rect.width, 1),
            height: max(rect.height, 1)
        )
        return screenFrames.contains { $0.insetBy(dx: -40, dy: -40).intersects(toleranceRect) }
    }

    nonisolated static func caretDotOrigin(
        caretAppKitRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let insetX = (panelSize.width - visualDotDiameter) / 2
        let gap: CGFloat = 10
        var originX = caretAppKitRect.maxX + gap - insetX
        let rightEdgeOfDot = originX + insetX + visualDotDiameter
        if rightEdgeOfDot > visibleFrame.maxX - 4 {
            // Near right window/screen edge: flip to left of caret.
            originX = caretAppKitRect.minX - gap - visualDotDiameter - insetX
        }
        let originY = caretAppKitRect.midY - panelSize.height / 2
        return clampedOrigin(
            CGPoint(x: round(originX), y: round(originY)),
            panelSize: panelSize,
            within: visibleFrame.insetBy(dx: 4, dy: 4)
        )
    }

    nonisolated static func focusedElementDotOrigin(
        elementAppKitRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let insetX = (panelSize.width - visualDotDiameter) / 2
        let insetY = (panelSize.height - visualDotDiameter) / 2
        let originX = elementAppKitRect.maxX - 6 - visualDotDiameter - insetX
        let originY = elementAppKitRect.minY + 6 - insetY
        return clampedOrigin(
            CGPoint(x: round(originX), y: round(originY)),
            panelSize: panelSize,
            within: visibleFrame.insetBy(dx: 4, dy: 4)
        )
    }

    nonisolated static func pointerDotOrigin(
        mouseLocation: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let insetX = (panelSize.width - visualDotDiameter) / 2
        let insetY = (panelSize.height - visualDotDiameter) / 2
        let originX = mouseLocation.x + 14 - insetX
        let originY = mouseLocation.y - 14 - visualDotDiameter - insetY
        return clampedOrigin(
            CGPoint(x: round(originX), y: round(originY)),
            panelSize: panelSize,
            within: visibleFrame.insetBy(dx: 4, dy: 4)
        )
    }

    nonisolated static func windowCornerPipAnchorPoint(for windowAppKitRect: CGRect) -> CGPoint {
        CGPoint(x: windowAppKitRect.maxX - 24, y: windowAppKitRect.maxY - 22)
    }

    nonisolated static func windowCornerPipOrigin(
        windowAppKitRect: CGRect,
        panelSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let anchor = windowCornerPipAnchorPoint(for: windowAppKitRect)
        let originX = anchor.x - panelSize.width / 2
        let originY = anchor.y - panelSize.height / 2
        return clampedOrigin(
            CGPoint(x: round(originX), y: round(originY)),
            panelSize: panelSize,
            within: visibleFrame.insetBy(dx: 4, dy: 4)
        )
    }

    nonisolated static func windowCornerPipOrigin(
        windowAppKitRect: CGRect,
        panelSize: CGSize,
        screens: [MicroScreenSnapshot]
    ) -> CGPoint? {
        guard !screens.isEmpty else { return nil }
        let anchor = windowCornerPipAnchorPoint(for: windowAppKitRect)
        let targetScreen = screen(forAnchorPoint: anchor, fallbackRect: windowAppKitRect, screens: screens)
        guard let visibleFrame = targetScreen?.visibleFrame else { return nil }
        return windowCornerPipOrigin(
            windowAppKitRect: windowAppKitRect,
            panelSize: panelSize,
            visibleFrame: visibleFrame
        )
    }

    nonisolated static func bezelSlitOrigin(screenFrame: CGRect, panelSize: CGSize) -> CGPoint {
        CGPoint(
            x: round(screenFrame.midX - panelSize.width / 2),
            y: round(screenFrame.minY)
        )
    }

    nonisolated static func leftMarginSliverOrigin(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        panelSize: CGSize
    ) -> CGPoint {
        CGPoint(
            x: round(screenFrame.minX),
            y: round(visibleFrame.midY - panelSize.height / 2)
        )
    }

    nonisolated static func cornerChamferOrigin(screenFrame: CGRect) -> CGPoint {
        CGPoint(x: round(screenFrame.minX), y: round(screenFrame.minY))
    }

    nonisolated static func clampedOrigin(
        _ origin: CGPoint,
        panelSize: CGSize,
        within bounds: CGRect
    ) -> CGPoint {
        let maxX = max(bounds.minX, bounds.maxX - panelSize.width)
        let maxY = max(bounds.minY, bounds.maxY - panelSize.height)
        return CGPoint(
            x: min(max(origin.x, bounds.minX), maxX),
            y: min(max(origin.y, bounds.minY), maxY)
        )
    }

    /// Picks the caret dot's origin from whatever the Accessibility read
    /// produced: the caret itself, else the focused field's corner, else the
    /// pointer. Pure, so the per-frame tracker and the one-shot resolve share it.
    nonisolated static func caretAnchor(
        caretAppKitRect: CGRect?,
        elementAppKitRect: CGRect?,
        pointer: CGPoint,
        panelSize: CGSize,
        screens: [MicroScreenSnapshot],
        fallbackScreen: MicroScreenSnapshot?,
        pinnedScreen: MicroScreenSnapshot? = nil
    ) -> CaretAnchorResult? {
        let screenFrames = screens.map(\.frame)

        if let caretAppKitRect, isPlausibleCaretRect(caretAppKitRect, screenFrames: screenFrames) {
            let anchorPoint = CGPoint(x: caretAppKitRect.midX, y: caretAppKitRect.midY)
            let targetScreen = screen(forAnchorPoint: anchorPoint, fallbackRect: caretAppKitRect, screens: screens)
                ?? (pinnedScreen == nil ? fallbackScreen : nil)
            if let pinnedScreen {
                if targetScreen?.displayID == pinnedScreen.displayID {
                    return CaretAnchorResult(
                        origin: caretDotOrigin(
                            caretAppKitRect: caretAppKitRect,
                            panelSize: panelSize,
                            visibleFrame: pinnedScreen.visibleFrame
                        ),
                        tier: .caretRange
                    )
                }
            } else if let visibleFrame = targetScreen?.visibleFrame {
                return CaretAnchorResult(
                    origin: caretDotOrigin(
                        caretAppKitRect: caretAppKitRect,
                        panelSize: panelSize,
                        visibleFrame: visibleFrame
                    ),
                    tier: .caretRange
                )
            }
        }

        if let elementAppKitRect,
           elementAppKitRect.width >= 20,
           elementAppKitRect.height >= 12,
           elementAppKitRect.origin.x.isFinite,
           elementAppKitRect.origin.y.isFinite,
           screenFrames.contains(where: { $0.intersects(elementAppKitRect) }) {
            let cornerPoint = CGPoint(x: elementAppKitRect.maxX - 14, y: elementAppKitRect.minY + 14)
            let targetScreen = screen(forAnchorPoint: cornerPoint, fallbackRect: elementAppKitRect, screens: screens)
                ?? (pinnedScreen == nil ? fallbackScreen : nil)
            if let pinnedScreen {
                if targetScreen?.displayID == pinnedScreen.displayID {
                    return CaretAnchorResult(
                        origin: focusedElementDotOrigin(
                            elementAppKitRect: elementAppKitRect,
                            panelSize: panelSize,
                            visibleFrame: pinnedScreen.visibleFrame
                        ),
                        tier: .focusedElement
                    )
                }
            } else if let visibleFrame = targetScreen?.visibleFrame {
                return CaretAnchorResult(
                    origin: focusedElementDotOrigin(
                        elementAppKitRect: elementAppKitRect,
                        panelSize: panelSize,
                        visibleFrame: visibleFrame
                    ),
                    tier: .focusedElement
                )
            }
        }

        if let pinnedScreen {
            if pinnedScreen.frame.contains(pointer) {
                return CaretAnchorResult(
                    origin: pointerDotOrigin(
                        mouseLocation: pointer,
                        panelSize: panelSize,
                        visibleFrame: pinnedScreen.visibleFrame
                    ),
                    tier: .pointer
                )
            }
            let visible = pinnedScreen.visibleFrame
            let restOrigin = clampedOrigin(
                CGPoint(x: round(visible.midX - panelSize.width / 2), y: round(visible.minY + 18)),
                panelSize: panelSize,
                within: visible.insetBy(dx: 4, dy: 4)
            )
            return CaretAnchorResult(origin: restOrigin, tier: .pointer)
        }

        let pointerScreen = screens.first(where: { $0.frame.contains(pointer) })
            ?? fallbackScreen
            ?? screens.first
        guard let visibleFrame = pointerScreen?.visibleFrame else { return nil }
        return CaretAnchorResult(
            origin: pointerDotOrigin(mouseLocation: pointer, panelSize: panelSize, visibleFrame: visibleFrame),
            tier: .pointer
        )
    }

    /// The window pip's origin from the focused window's frame, or the
    /// target screen's top-right corner when there is no usable window.
    nonisolated static func resolvedWindowCornerPipOrigin(
        windowAppKitRect: CGRect?,
        panelSize: CGSize,
        screens: [MicroScreenSnapshot],
        fallbackScreen: MicroScreenSnapshot?,
        pinnedScreen: MicroScreenSnapshot? = nil
    ) -> CGPoint? {
        if let windowAppKitRect,
           windowAppKitRect.width >= 160,
           windowAppKitRect.height >= 120,
           screens.contains(where: { $0.frame.intersects(windowAppKitRect) }) {
            if let pinnedScreen {
                let anchor = windowCornerPipAnchorPoint(for: windowAppKitRect)
                if screen(forAnchorPoint: anchor, fallbackRect: windowAppKitRect, screens: screens)?.displayID == pinnedScreen.displayID {
                    return windowCornerPipOrigin(
                        windowAppKitRect: windowAppKitRect,
                        panelSize: panelSize,
                        visibleFrame: pinnedScreen.visibleFrame
                    )
                }
            } else if let origin = windowCornerPipOrigin(
                windowAppKitRect: windowAppKitRect,
                panelSize: panelSize,
                screens: screens
            ) {
                return origin
            }
        }
        guard let visibleFrame = (pinnedScreen ?? fallbackScreen ?? screens.first)?.visibleFrame else { return nil }
        return windowCornerPipOrigin(
            windowAppKitRect: visibleFrame,
            panelSize: panelSize,
            visibleFrame: visibleFrame
        )
    }

    // MARK: - Live AppKit & AX Resolution

    static func resolveFloatingOrigin(
        for style: DictationIndicatorStyle,
        panelSize: CGSize,
        pinnedDisplayId: Int?,
        screens: [MicroScreenSnapshot],
        glassOrbPosition: CGPoint = GlassOrbGeometry.defaultPosition,
        skipAccessibility: Bool = false
    ) -> CGPoint? {
        let mouseLocation = NSEvent.mouseLocation
        let pinnedScreen = resolvePinnedScreen(pinnedDisplayId: pinnedDisplayId, screens: screens)
        let preferredDisplayID = (pinnedScreen == nil)
            ? IndicatorOverlayWindowSupport.frontmostApplicationWindowScreen()?.displayID
            : nil
        let targetScreen = resolveTargetScreen(
            pinnedDisplayId: pinnedDisplayId,
            screens: screens,
            mouseLocation: mouseLocation,
            preferredDisplayID: preferredDisplayID
        )
        switch style {
        case .caretDot where skipAccessibility:
            // No synchronous AX on main: start at the pointer and let the
            // background tracker supply the caret on its first read.
            return caretAnchor(
                caretAppKitRect: nil,
                elementAppKitRect: nil,
                pointer: mouseLocation,
                panelSize: panelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            )?.origin
        case .windowCornerPip where skipAccessibility:
            return resolvedWindowCornerPipOrigin(
                windowAppKitRect: nil,
                panelSize: panelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            )
        case .caretDot:
            return resolveCaretAnchor(
                panelSize: panelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                mouseLocation: mouseLocation,
                pinnedScreen: pinnedScreen
            )?.origin
        case .glassOrb:
            guard let targetScreen else { return nil }
            return GlassOrbGeometry.origin(
                normalized: glassOrbPosition,
                panelSize: panelSize,
                visibleFrame: targetScreen.visibleFrame
            )
        case .bezelSlit:
            guard let targetScreen else { return nil }
            return bezelSlitOrigin(screenFrame: targetScreen.frame, panelSize: panelSize)
        case .leftMarginSliver:
            guard let targetScreen else { return nil }
            return leftMarginSliverOrigin(
                screenFrame: targetScreen.frame,
                visibleFrame: targetScreen.visibleFrame,
                panelSize: panelSize
            )
        case .cornerChamfer:
            guard let targetScreen else { return nil }
            return cornerChamferOrigin(screenFrame: targetScreen.frame)
        case .windowCornerPip:
            return resolveWindowCornerPipOrigin(
                panelSize: panelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            )
        case .notch, .bottomPill, .menuBarGlyph:
            return nil
        }
    }

    static func resolveCaretAnchor(
        panelSize: CGSize,
        screens: [MicroScreenSnapshot],
        fallbackScreen: MicroScreenSnapshot? = nil,
        mouseLocation: CGPoint? = nil,
        pinnedScreen: MicroScreenSnapshot? = nil
    ) -> CaretAnchorResult? {
        let read = readTrackedCaret(
            cachedElement: nil,
            primaryMaxY: primaryScreenMaxY(from: screens)
        )
        return caretAnchor(
            caretAppKitRect: read.caretRect,
            elementAppKitRect: read.elementRect,
            pointer: mouseLocation ?? NSEvent.mouseLocation,
            panelSize: panelSize,
            screens: screens,
            fallbackScreen: fallbackScreen,
            pinnedScreen: pinnedScreen
        )
    }

    static func resolveWindowCornerPipOrigin(
        panelSize: CGSize,
        screens: [MicroScreenSnapshot],
        fallbackScreen: MicroScreenSnapshot?,
        pinnedScreen: MicroScreenSnapshot? = nil
    ) -> CGPoint? {
        let read = readTrackedWindow(
            cachedWindow: nil,
            primaryMaxY: primaryScreenMaxY(from: screens)
        )
        return resolvedWindowCornerPipOrigin(
            windowAppKitRect: read.windowRect,
            panelSize: panelSize,
            screens: screens,
            fallbackScreen: fallbackScreen,
            pinnedScreen: pinnedScreen
        )
    }

    // MARK: - Tracked Reads (safe off the main thread)

    /// Reads the caret (and, failing that, the focused element's frame).
    /// With a cached element only that element is queried (two AX round
    /// trips); without one the focused element is looked up first.
    nonisolated static func readTrackedCaret(
        cachedElement: AXUIElement?,
        primaryMaxY: CGFloat
    ) -> MicroTrackedAnchorRead {
        let isFullResolve = (cachedElement == nil)
        guard AXIsProcessTrusted() else {
            return MicroTrackedAnchorRead(didFullResolve: isFullResolve)
        }
        let systemWide = AXUIElementCreateSystemWide()
        guard var focused = cachedElement ?? focusedUIElement(from: systemWide) else {
            return MicroTrackedAnchorRead(didFullResolve: isFullResolve)
        }

        let caretRect = resolveCaretBounds(
            from: &focused,
            systemWide: systemWide,
            primaryMaxY: primaryMaxY
        )
        // Canvas-drawn apps report `{0,0,0,0}` or whole-pane caret rects;
        // read the field's frame so the dot still has a sensible anchor.
        let caretLooksUsable = caretRect.map { isPlausibleCaretRect($0, screenFrames: []) } ?? false
        var elementRect: CGRect?
        if !caretLooksUsable,
           let origin = AXGeometry.point(focused, kAXPositionAttribute as CFString),
           let size = AXGeometry.size(focused, kAXSizeAttribute as CFString) {
            elementRect = appKitRect(fromAXRect: CGRect(origin: origin, size: size), primaryScreenMaxY: primaryMaxY)
        }
        return MicroTrackedAnchorRead(
            element: focused,
            caretRect: caretRect,
            elementRect: elementRect,
            didFullResolve: isFullResolve
        )
    }

    /// Reads the focused (or main) window's frame of the frontmost app.
    nonisolated static func readTrackedWindow(
        cachedWindow: AXUIElement?,
        primaryMaxY: CGFloat
    ) -> MicroTrackedAnchorRead {
        let isFullResolve = (cachedWindow == nil)
        guard AXIsProcessTrusted() else {
            return MicroTrackedAnchorRead(didFullResolve: isFullResolve)
        }
        guard let window = cachedWindow ?? focusedWindowElement() else {
            return MicroTrackedAnchorRead(didFullResolve: isFullResolve)
        }
        var windowRect: CGRect?
        if let position = AXGeometry.point(window, kAXPositionAttribute as CFString),
           let size = AXGeometry.size(window, kAXSizeAttribute as CFString) {
            windowRect = appKitRect(fromAXRect: CGRect(origin: position, size: size), primaryScreenMaxY: primaryMaxY)
        }
        return MicroTrackedAnchorRead(
            element: window,
            windowRect: windowRect,
            didFullResolve: isFullResolve
        )
    }

    // MARK: - AX Helpers

    nonisolated private static func focusedUIElement(from systemWide: AXUIElement) -> AXUIElement? {
        guard let ref = copyAttribute(systemWide, kAXFocusedUIElementAttribute as CFString),
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    nonisolated private static func focusedWindowElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        guard let appRef = copyAttribute(systemWide, kAXFocusedApplicationAttribute as CFString),
              CFGetTypeID(appRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let appElement = appRef as! AXUIElement
        guard let windowRef = copyAttribute(appElement, kAXFocusedWindowAttribute as CFString)
            ?? copyAttribute(appElement, kAXMainWindowAttribute as CFString),
              CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return (windowRef as! AXUIElement)
    }

    nonisolated private static func resolveCaretBounds(
        from focused: inout AXUIElement,
        systemWide: AXUIElement,
        primaryMaxY: CGFloat
    ) -> CGRect? {
        var rangeRef = copyAttribute(focused, kAXSelectedTextRangeAttribute as CFString)
        if rangeRef == nil {
            if enableManualAXIfNeeded(for: focused) {
                if let refreshed = focusedUIElement(from: systemWide) {
                    focused = refreshed
                }
                rangeRef = copyAttribute(focused, kAXSelectedTextRangeAttribute as CFString)
            }
        }
        guard let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        let rangeAXValue = rangeRef as! AXValue
        guard AXValueGetType(rangeAXValue) == .cfRange else { return nil }

        var boundsRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            focused,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeAXValue,
            &boundsRef
        )
        guard err == .success, let boundsRef, CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = boundsRef as! AXValue
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var axRect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &axRect),
              axRect.origin.x.isFinite,
              axRect.origin.y.isFinite,
              axRect.size.width.isFinite,
              axRect.size.height.isFinite else {
            return nil
        }
        return appKitRect(fromAXRect: axRect, primaryScreenMaxY: primaryMaxY)
    }

    /// Chromium/Electron apps expose their AX tree only once asked; ask each
    /// app once. Lock-protected so tracked reads can run off the main thread.
    @discardableResult
    nonisolated private static func enableManualAXIfNeeded(for element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return false }
        let isFirstAttempt = manualAXEnabledPIDs.withLock { pids -> Bool in
            guard !pids.contains(pid) else { return false }
            if pids.count >= 64 {
                pids.removeAll()
            }
            pids.insert(pid)
            return true
        }
        guard isFirstAttempt else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        let status = AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        return status == .success
    }

    nonisolated private static func copyAttribute(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        return value
    }

    nonisolated static func screen(
        forAnchorPoint anchorPoint: CGPoint,
        fallbackRect: CGRect,
        screens: [MicroScreenSnapshot]
    ) -> MicroScreenSnapshot? {
        if let containingAnchor = screens.first(where: { $0.frame.contains(anchorPoint) }) {
            return containingAnchor
        }
        let probe = CGRect(
            x: fallbackRect.origin.x,
            y: fallbackRect.origin.y,
            width: max(fallbackRect.width, 1),
            height: max(fallbackRect.height, 1)
        )
        if let hit = screens.first(where: { $0.frame.intersects(probe) }) {
            return hit
        }
        return screens.min { lhs, rhs in
            squaredDistance(from: anchorPoint, to: lhs.frame) < squaredDistance(from: anchorPoint, to: rhs.frame)
        }
    }

    nonisolated private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }
}
