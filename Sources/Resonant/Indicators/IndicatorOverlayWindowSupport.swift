import AppKit
import CoreGraphics
import Foundation

/// Shared macOS window-level, collection-behavior, and multi-display screen
/// targeting utilities for floating indicator surfaces.
@MainActor
enum IndicatorOverlayWindowSupport {
    nonisolated static var panelWindowLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    }

    nonisolated static var calloutWindowLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
    }

    nonisolated static var floatingCollectionBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
    }

    nonisolated static var transientCollectionBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
    }

    /// Invoked right before any overlay panel is ordered front so the host can
    /// sync its activation policy before WindowServer evaluates full-screen visibility.
    static var beforeOverlayPresentation: (@MainActor () -> Void)?

    private static var isForcingSpaceReattach = false

    /// Runs `body` while `presentFloatingPanel` forces already-visible panels
    /// to order out and back in so they re-attach to the active Space.
    static func withForcedSpaceReattach(_ body: () -> Void) {
        let previous = isForcingSpaceReattach
        isForcingSpaceReattach = true
        defer { isForcingSpaceReattach = previous }
        body()
    }

    /// Configures a floating overlay `NSPanel` for cross-Space and full-screen auxiliary
    /// visibility. Assigns `level` after `isFloatingPanel = true` because AppKit resets
    /// the level to `.floating` when enabling floating-panel behavior.
    static func configureFloatingPanel(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior
    ) {
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = collectionBehavior
        panel.level = level
    }

    /// Presents a floating overlay panel on the active Space without activating the app.
    static func presentFloatingPanel(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior,
        forceSpaceReattach: Bool = false
    ) {
        beforeOverlayPresentation?()
        let shouldReattach = panel.isVisible && (forceSpaceReattach || isForcingSpaceReattach || !panel.isOnActiveSpace)
        if shouldReattach {
            panel.orderOut(nil)
        }
        configureFloatingPanel(panel, level: level, collectionBehavior: collectionBehavior)
        panel.orderFrontRegardless()
    }

    nonisolated static let pointerMoveAndMouseUpEventMask: NSEvent.EventTypeMask = [
        .mouseMoved,
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged,
        .leftMouseUp,
        .rightMouseUp,
        .otherMouseUp,
    ]

    static func eventScreenLocation(_ event: NSEvent, in panel: NSWindow?) -> CGPoint {
        if let window = event.window ?? panel {
            return window.convertPoint(toScreen: event.locationInWindow)
        }
        return event.locationInWindow
    }

    nonisolated static func releasedMouseButtonMask(
        for eventType: NSEvent.EventType,
        buttonNumber: Int = 0
    ) -> Int {
        switch eventType {
        case .leftMouseUp:
            return 1 << 0
        case .rightMouseUp:
            return 1 << 1
        case .otherMouseUp:
            return (buttonNumber >= 0 && buttonNumber < Int.bitWidth) ? (1 << buttonNumber) : 0
        default:
            return 0
        }
    }

    nonisolated static func shouldDeferMouseUpRecheck(
        for eventType: NSEvent.EventType,
        buttonNumber: Int = 0,
        currentPressedButtons: Int
    ) -> Bool {
        let releasedMask = releasedMouseButtonMask(for: eventType, buttonNumber: buttonNumber)
        return releasedMask != 0 && (currentPressedButtons & releasedMask) != 0
    }

    static func recheckDeferredMouseUp(
        isStillWaiting: @MainActor () -> Bool,
        pressedButtons: @MainActor () -> Int,
        onReleased: @MainActor () -> Void
    ) async {
        let delays: [Duration?] = [nil, .milliseconds(20), .milliseconds(40)]
        for delay in delays {
            if let delay {
                try? await Task.sleep(for: delay)
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled, isStillWaiting() else { return }
            if pressedButtons() == 0 {
                onReleased()
                return
            }
        }
    }

    nonisolated static func screenIndex(
        forQuartzWindowBounds cgRect: CGRect,
        primaryScreenMaxY: CGFloat,
        screenFrames: [CGRect]
    ) -> Int? {
        guard !screenFrames.isEmpty, cgRect.width > 0, cgRect.height > 0 else { return nil }
        let cocoaRect = CGRect(
            x: cgRect.minX,
            y: primaryScreenMaxY - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, frame) in screenFrames.enumerated() {
            let intersection = frame.intersection(cocoaRect)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        if let bestIndex {
            return bestIndex
        }
        let midpoint = CGPoint(x: cocoaRect.midX, y: cocoaRect.midY)
        return screenFrames.firstIndex(where: { $0.contains(midpoint) })
    }

    static func frontmostApplicationWindowScreen() -> NSScreen? {
        if NSApp.isActive {
            return NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != "com.apple.dock",
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return nil
        }
        let screens = NSScreen.screens
        guard let primaryMaxY = screens.first?.frame.maxY,
              let windowList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return nil
        }
        let targetPID = Int(frontApp.processIdentifier)
        let frames = screens.map(\.frame)
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int,
                  ownerPID == targetPID else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                  cgRect.width >= 50, cgRect.height >= 50 else { continue }
            if let index = screenIndex(
                forQuartzWindowBounds: cgRect,
                primaryScreenMaxY: primaryMaxY,
                screenFrames: frames
            ) {
                return screens[index]
            }
        }
        return nil
    }

    static func resolveTargetScreen(pinnedDisplayId: Int?, preferPointer: Bool = false) -> NSScreen? {
        if let pinnedDisplayId {
            let cgId = CGDirectDisplayID(pinnedDisplayId)
            if let pinned = NSScreen.screens.first(where: { $0.displayID == cgId }) {
                return pinned
            }
        }
        let mouseLocation = NSEvent.mouseLocation
        let pointerScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
        if preferPointer {
            return pointerScreen ?? frontmostApplicationWindowScreen() ?? NSScreen.main ?? NSScreen.screens.first
        }
        return frontmostApplicationWindowScreen() ?? pointerScreen ?? NSScreen.main ?? NSScreen.screens.first
    }

    static func statusBarItemAnchorRect(for button: NSStatusBarButton?) -> CGRect? {
        guard let button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }
}

/// Shared observer for macOS space switches, app activation, system wake, and
/// display topology changes so individual indicator controllers do not duplicate
/// workspace notification wiring.
@MainActor
final class IndicatorSpaceTransitionObserver {
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultCenterObservers: [NSObjectProtocol] = []
    private var spaceFollowUpTask: Task<Void, Never>?

    func start(
        onTransition: @escaping @MainActor () -> Void,
        onScreenChange: @escaping @MainActor () -> Void
    ) {
        stop()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let spaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                onTransition()
                self.scheduleFollowUp(onTransition: onTransition)
            }
        }

        let appObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onTransition()
            }
        }

        let wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onTransition()
            }
        }

        workspaceObservers = [spaceObserver, appObserver, wakeObserver]

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onScreenChange()
            }
        }
        defaultCenterObservers = [screenToken]
    }

    func stop() {
        spaceFollowUpTask?.cancel()
        spaceFollowUpTask = nil

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            workspaceCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        for token in defaultCenterObservers {
            NotificationCenter.default.removeObserver(token)
        }
        defaultCenterObservers.removeAll()
    }

    private func scheduleFollowUp(onTransition: @escaping @MainActor () -> Void) {
        spaceFollowUpTask?.cancel()
        spaceFollowUpTask = Task { @MainActor [weak self] in
            // macOS fullscreen Space transitions settle ~180–420ms after the notification.
            for delayMs in [180, 240] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, self != nil else { return }
                onTransition()
            }
        }
    }
}

/// Resolves the app's `NSApplication.ActivationPolicy` so overlays can appear over
/// foreign native full-screen Spaces (`.accessory`) while preserving the Dock icon
/// on normal desktop Spaces when `showInDock` is enabled.
enum FullScreenActivationPolicy {
    nonisolated static func desiredPolicy(
        showInDock: Bool,
        isParkedInMenuBar: Bool,
        isAppActive: Bool,
        isFullScreenAppOnTop: Bool
    ) -> NSApplication.ActivationPolicy {
        guard showInDock, !isParkedInMenuBar else {
            return .accessory
        }
        if !isAppActive && isFullScreenAppOnTop {
            return .accessory
        }
        return .regular
    }
}
