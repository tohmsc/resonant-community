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

    nonisolated static var activeSpacePullCollectionBehavior: NSWindow.CollectionBehavior {
        [.moveToActiveSpace, .stationary, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
    }

    /// Invoked right before any overlay panel is ordered front so the host can
    /// sync its activation policy before WindowServer evaluates full-screen visibility.
    static var beforeOverlayPresentation: (@MainActor () -> Void)?

    /// Invoked when an off-main multi-display frontmost-window probe resolves a
    /// different screen than the immediate fallback so active indicators can reposition.
    static var onFrontmostWindowScreenResolved: (@MainActor () -> Void)?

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
    /// the level to `.floating` when enabling floating-panel behavior. Only mutates tags
    /// that actually differ to avoid hammering SkyLight window state on live ticks.
    static func configureFloatingPanel(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior
    ) {
        if !panel.isFloatingPanel {
            panel.isFloatingPanel = true
            panel.level = level
        }
        if panel.hidesOnDeactivate {
            panel.hidesOnDeactivate = false
        }
        if panel.collectionBehavior != collectionBehavior {
            panel.collectionBehavior = collectionBehavior
        }
        if panel.level != level {
            panel.level = level
        }
    }

    /// Presents a floating overlay panel on the active Space without activating the app.
    @discardableResult
    static func presentFloatingPanel(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior,
        forceSpaceReattach: Bool = false,
        autoReattachWhenOffActiveSpace: Bool = true
    ) -> Bool {
        beforeOverlayPresentation?()
        let shouldReattach = forceSpaceReattach
            || isForcingSpaceReattach
            || (autoReattachWhenOffActiveSpace && panel.isVisible && !panel.isOnActiveSpace)
        if shouldReattach {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            panel.collectionBehavior = []
            configureFloatingPanel(
                panel,
                level: level,
                collectionBehavior: activeSpacePullCollectionBehavior
            )
            panel.orderFrontRegardless()
            panel.collectionBehavior = collectionBehavior
        } else {
            configureFloatingPanel(panel, level: level, collectionBehavior: collectionBehavior)
            panel.orderFrontRegardless()
        }
        return panel.isOnActiveSpace
    }

    /// Clears and re-applies `collectionBehavior` after `NSApp.setActivationPolicy(...)`
    /// transitions, which can silently bind an existing `CGWindowID` to one Space.
    static func reassertPanelAfterActivationPolicyChange(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior
    ) {
        panel.collectionBehavior = []
        configureFloatingPanel(panel, level: level, collectionBehavior: collectionBehavior)
        if panel.isVisible {
            panel.orderOut(nil)
            panel.collectionBehavior = activeSpacePullCollectionBehavior
            panel.level = level
            panel.orderFrontRegardless()
            panel.collectionBehavior = collectionBehavior
        }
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
        if screens.count <= 1 {
            return screens.first
        }
        guard let displayID = FullScreenFrontmostProbeCoordinator.shared.nonBlockingFrontmostWindowDisplayID(
            forFrontmostApp: FullScreenFrontmostApp(
                processIdentifier: frontApp.processIdentifier,
                bundleIdentifier: frontApp.bundleIdentifier
            ),
            screens: FullScreenFrontmostDetector.captureScreens(from: screens),
            onDisplayResolved: {
                onFrontmostWindowScreenResolved?()
            }
        ) else {
            return nil
        }
        return screens.first(where: { $0.displayID == displayID })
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

    static func ensureVisiblePanelOnActiveSpace(
        _ panel: NSPanel,
        level: NSWindow.Level = panelWindowLevel,
        collectionBehavior: NSWindow.CollectionBehavior = floatingCollectionBehavior,
        observer: IndicatorSpaceTransitionObserver,
        recreatePanel: (() -> Void)? = nil,
        retryAction: @escaping @MainActor () -> Void
    ) {
        driveSpaceRecovery(
            present: { forceReattach in
                presentFloatingPanel(
                    panel,
                    level: level,
                    collectionBehavior: collectionBehavior,
                    forceSpaceReattach: forceReattach,
                    autoReattachWhenOffActiveSpace: false
                )
            },
            observer: observer,
            recreatePanel: recreatePanel ?? {
                _ = presentFloatingPanel(
                    panel,
                    level: level,
                    collectionBehavior: collectionBehavior,
                    forceSpaceReattach: true,
                    autoReattachWhenOffActiveSpace: false
                )
            },
            retryAction: retryAction
        )
    }

    static func driveSpaceRecovery(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        present: (_ forceReattach: Bool) -> Bool,
        observer: IndicatorSpaceTransitionObserver,
        recreatePanel: () -> Void,
        retryAction: @escaping @MainActor () -> Void
    ) {
        guard !observer.isDrivingSpaceRecovery else { return }
        observer.isDrivingSpaceRecovery = true
        defer { observer.isDrivingSpaceRecovery = false }

        if present(false) {
            _ = observer.rehomeBudget.decide(now: now(), isOnActiveSpace: true)
            observer.cancelBudgetRetry()
            return
        }
        let attemptTime = now()
        let action = observer.rehomeBudget.decide(now: attemptTime, isOnActiveSpace: false)
        switch action {
        case .none:
            if let delay = observer.rehomeBudget.nextRetryDelay(now: attemptTime) {
                observer.scheduleBudgetRetry(after: delay, action: retryAction)
            }
        case .rehome:
            if present(true) {
                _ = observer.rehomeBudget.decide(now: now(), isOnActiveSpace: true)
                observer.cancelBudgetRetry()
            } else if let delay = observer.rehomeBudget.nextRetryDelay(now: now()) {
                observer.scheduleBudgetRetry(after: delay, action: retryAction)
            }
        case .recreatePanel:
            observer.cancelBudgetRetry()
            recreatePanel()
        }
    }
}

/// Bounded re-home and Tier-2 panel recreation budget for floating indicators
/// whose `CGWindowID` macOS has pinned to another Space.
struct IndicatorSpaceRehomeBudget: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        case rehome
        case recreatePanel
    }

    static let maxRehomeAttempts = 3
    static let retrySpacings: [TimeInterval] = [0.15, 0.35, 0.75]
    static let followUpDelaysMs: [Int] = [180, 380, 780]

    private(set) var rehomeAttempts = 0
    private(set) var didRecreatePanel = false
    private var lastAttemptTime: TimeInterval?

    mutating func reset() {
        rehomeAttempts = 0
        didRecreatePanel = false
        lastAttemptTime = nil
    }

    func nextRetryDelay(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval? {
        guard rehomeAttempts > 0, !didRecreatePanel else { return nil }
        let spacing: TimeInterval = if rehomeAttempts < Self.maxRehomeAttempts {
            Self.retrySpacings[min(rehomeAttempts - 1, Self.retrySpacings.count - 1)]
        } else {
            Self.retrySpacings.last ?? 0.75
        }
        guard let lastAttemptTime else { return 0 }
        return max(0, spacing - (now - lastAttemptTime))
    }

    mutating func decide(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isOnActiveSpace: Bool
    ) -> Action {
        if isOnActiveSpace {
            reset()
            return .none
        }

        if rehomeAttempts < Self.maxRehomeAttempts {
            if let lastAttemptTime {
                let spacing = Self.retrySpacings[min(rehomeAttempts - 1, Self.retrySpacings.count - 1)]
                guard now - lastAttemptTime >= spacing else {
                    return .none
                }
            }
            rehomeAttempts += 1
            lastAttemptTime = now
            return .rehome
        }

        guard !didRecreatePanel else {
            return .none
        }
        if let lastAttemptTime {
            let spacing = Self.retrySpacings.last ?? 0.75
            guard now - lastAttemptTime >= spacing else {
                return .none
            }
        }
        didRecreatePanel = true
        lastAttemptTime = now
        return .recreatePanel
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
    private var budgetRetryTask: Task<Void, Never>?
    var rehomeBudget = IndicatorSpaceRehomeBudget()
    fileprivate var isDrivingSpaceRecovery = false
    private(set) var startCount = 0

    func start(
        onTransition: @escaping @MainActor () -> Void,
        onScreenChange: @escaping @MainActor () -> Void
    ) {
        stop()
        startCount &+= 1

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
        budgetRetryTask?.cancel()
        budgetRetryTask = nil
        rehomeBudget.reset()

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

    func resetRehomeBudget() {
        rehomeBudget.reset()
        cancelBudgetRetry()
    }

    func cancelBudgetRetry() {
        budgetRetryTask?.cancel()
        budgetRetryTask = nil
    }

    func scheduleBudgetRetry(
        after delay: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) {
        guard budgetRetryTask == nil else { return }
        let sleepMs = max(1, Int64(((delay + 0.02) * 1_000).rounded()))
        budgetRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(sleepMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.budgetRetryTask = nil
            action()
        }
    }

    private func scheduleFollowUp(onTransition: @escaping @MainActor () -> Void) {
        spaceFollowUpTask?.cancel()
        spaceFollowUpTask = Task { @MainActor [weak self] in
            // Progress through all Space re-home attempts and final panel recreation.
            for delayMs in IndicatorSpaceRehomeBudget.followUpDelaysMs {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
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
