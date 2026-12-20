import AppKit
import Observation
import SwiftUI

/// Creates and manages the NSPanel that hosts the notch overlay.
/// Positioned at top-center of the primary display, above all other windows.
@MainActor
final class NotchWindowManager {
    private struct ScreenSnapshot: Sendable {
        let frame: CGRect
        let safeAreaTopInset: CGFloat
        let primaryScreenHeight: CGFloat

        var hasHardwareNotch: Bool {
            safeAreaTopInset > 0
        }
    }

    /// A resolved target screen. Its geometry is read on first use and kept
    /// until the screen cache resolves the target again.
    @MainActor
    private final class TargetScreen {
        let screen: NSScreen
        private(set) lazy var snapshot = ScreenSnapshot(
            frame: screen.frame,
            safeAreaTopInset: screen.safeAreaInsets.top,
            primaryScreenHeight: NSScreen.screens.first?.frame.height ?? screen.frame.height
        )
        private(set) lazy var closedNotchSize = currentClosedNotchSize(screen: screen)

        init(screen: NSScreen) {
            self.screen = screen
        }
    }

    private enum PollingInterval {
        static let hoverOpen: Duration = .milliseconds(80)
        static let hoverIdle: Duration = .milliseconds(150)
        static let hoverRetracted: Duration = .milliseconds(220)
        static let hoverDisabled: Duration = .seconds(1)
        static let fullscreenBackup: Duration = .seconds(30)
    }

    private enum Metrics {
        static let topHoverGateHeight: CGFloat = 64
    }

    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private var panel: NSPanel?
    private var hoverTask: Task<Void, Never>?
    private var hoverTaskGeneration: UInt64 = 0
    private var hoverPollingTask: Task<Void, Never>?
    private var hoverPollingGeneration: UInt64 = 0
    private weak var hoverPollingPanel: NSPanel?
    private var panelShrinkTask: Task<Void, Never>?
    private var fullscreenCheckTask: Task<Void, Never>?
    private var retractionRefreshTask: Task<Void, Never>?
    private var mouseMovedGlobalMonitor: Any?
    private var mouseMovedLocalMonitor: Any?
    private var isHoveringActivationArea = false
    private var lastTransitionTime: ContinuousClock.Instant = .now
    private var isHiddenForMissionControl = false
    private var isSuppressed = false
    /// Nothing can be hovered while the displays sleep, so the poll slows
    /// down and skips its screen work, including through dark wakes.
    private var areScreensAsleep = false
    private var mouseLocationWhenScreensSlept: NSPoint?
    var disableDevelopmentScreenshotModeForTesting = false

    private var usesDevelopmentScreenshotMode: Bool {
        #if DEBUG
        AppEnvironment.current == .development && !disableDevelopmentScreenshotModeForTesting
        #else
        false
        #endif
    }

    /// True when the target screen has a hardware camera notch (safeAreaInsets.top > 0).
    /// On screens without a notch the panel auto-hides when idle.
    private var targetScreenHasNotch = false

    /// True when a non-notch screen has a fullscreen app active.
    /// Disables edge-hover activation (the fullscreen app owns the screen edge).
    private var isFullscreenActive = false

    /// When true the panel is positioned above the visible screen edge (invisible).
    /// It slides down for active states (recording/processing/error) or edge-hover.
    private var isRetracted = false

    /// Last *content* size requested for the panel. The window frame may be
    /// larger (overshoot bleed), so panel.frame.size can't be fed back into
    /// panelFrame without inflating twice.
    private var lastContentSize: CGSize?
    private var lastObservedRetractablePresentation: Bool?
    private var suppressRedundantRetractedResizeOnce = false
    private var retractionAnimationGeneration: UInt64 = 0

    /// Footprint of the most recent session-driven open notch (never hover
    /// home) — the shape the dismiss poof dissolves.
    private var lastSessionContentSize: CGSize?
    private var lastSessionBottomCornerRadius: CGFloat = 8
    private let poofController = NotchPoofWindowController()
    private var poofHideTask: Task<Void, Never>?
    /// Keyed by the pinned display ID; see `NotchScreenCache`.
    private let targetScreenCache: NotchScreenCache<Int?, TargetScreen>
    private var lastPinnedDisplayId: Int?
    private var spaceFollowUpTask: Task<Void, Never>?

    nonisolated static func shouldHideOverlay(
        notchHiddenSetting: Bool,
        isOverlayReadyForPresentation: Bool
    ) -> Bool {
        notchHiddenSetting || !isOverlayReadyForPresentation
    }

    var isPanelVisibleForTesting: Bool {
        panel?.isVisible ?? false
    }
    var panelForTesting: NSPanel? { panel }
    var retractionAnimationGenerationForTesting: UInt64 { retractionAnimationGeneration }

    func applyRetractionCompletionForTesting(generation: UInt64) {
        guard let panel else { return }
        completeRetractionIfCurrent(generation: generation, panel: panel)
    }

    private func completeRetractionIfCurrent(generation: UInt64, panel: NSPanel) {
        guard generation == retractionAnimationGeneration,
              isRetracted,
              isRetractableCompactPresentation,
              !isNotchOverlaySuppressed else {
            return
        }
        setPanelMousePassThrough(panel, passThrough: true)
        panel.alphaValue = 0
        panel.orderOut(nil)
    }

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
        self.targetScreenCache = NotchScreenCache(
            invalidatingOn: Self.targetScreenInvalidationTriggers
        ) { pinnedDisplayId in
            TargetScreen(screen: Self.resolveTargetScreen(pinnedDisplayId: pinnedDisplayId))
        }
    }

    // MARK: - Setup

    func setup() {
        targetScreenCache.startObserving()
        lastPinnedDisplayId = appState.settingsManager.pinnedDisplayId
        let target = currentTargetScreen()
        let screen = target.screen
        let overlayMode = appState.settingsManager.overlayMode
        lastContentSize = coordinator.preferredSize(for: overlayMode)
        let panel = makePanel(screen: screen, size: coordinator.preferredSize(for: overlayMode))
        installContent(panel: panel)
        self.panel = panel

        // Retract (hide) when idle on screens without a hardware notch, or
        // when the user has opted to hide the idle notch overlay.
        targetScreenHasNotch = target.snapshot.hasHardwareNotch
        lastObservedRetractablePresentation = isRetractableCompactPresentation
        syncNotchOverlayVisibility(force: true)

        observeCoordinator()
        observeDismissPoof()
        observeOverlayReadiness()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(notchIdleVisibleChanged),
            name: .notchIdleVisibleChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(notchOverlayVisibilityChanged),
            name: .notchHiddenChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(notchOverlayVisibilityChanged),
            name: .dictationIndicatorStyleChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(notchOverlayVisibilityChanged),
            name: .meetingIndicatorStyleChanged,
            object: nil
        )
    }

    /// Returns true when the top notch overlay is not needed: either the user
    /// explicitly hid it, or dictation uses another indicator (Bottom Pill,
    /// Glass Orb, Caret Dot, etc.) and nothing else currently needs the notch
    /// (an active meeting using Top Notch, or Hot Mic).
    nonisolated static func shouldSuppressNotchOverlay(
        notchHidden: Bool,
        dictationIndicatorStyle: DictationIndicatorStyle,
        meetingIndicatorStyle: MeetingIndicatorStyle,
        isMeetingRecording: Bool,
        isHotMicActive: Bool,
        isOverlayReadyForPresentation: Bool = true
    ) -> Bool {
        if shouldHideOverlay(
            notchHiddenSetting: notchHidden,
            isOverlayReadyForPresentation: isOverlayReadyForPresentation
        ) {
            return true
        }
        if dictationIndicatorStyle == .notch {
            return false
        }
        if meetingIndicatorStyle == .notch && isMeetingRecording {
            return false
        }
        if isHotMicActive {
            return false
        }
        return true
    }

    private var isNotchOverlaySuppressed: Bool {
        Self.shouldSuppressNotchOverlay(
            notchHidden: appState.settingsManager.notchHidden,
            dictationIndicatorStyle: appState.settingsManager.dictationIndicatorStyle,
            meetingIndicatorStyle: appState.settingsManager.meetingIndicatorStyle,
            isMeetingRecording: coordinator.isMeetingRecording,
            isHotMicActive: coordinator.isHotMicActive,
            isOverlayReadyForPresentation: appState.isOverlayReadyForPresentation
        )
    }

    private func recordSessionFootprintIfOpen(size: CGSize) {
        if coordinator.isOpen(for: appState.settingsManager.overlayMode),
           !coordinator.showsHome,
           !coordinator.expressionVisible,
           !coordinator.showsLearningPromptInNotch {
            lastSessionContentSize = size
            // Mirrors NotchContentView.bottomCornerRadius(for:).
            let isPanel = coordinator.presentationStyle(for: appState.settingsManager.overlayMode) == .panel
            lastSessionBottomCornerRadius = isPanel ? NotchSizes.openBottomCornerRadius : 8
        }
    }

    func syncNotchOverlayVisibility(force: Bool = false) {
        guard let panel else { return }
        let suppressed = isNotchOverlaySuppressed
        let currentPinnedId = appState.settingsManager.pinnedDisplayId
        if !force && suppressed == isSuppressed {
            if !suppressed && lastPinnedDisplayId != currentPinnedId {
                repositionToTargetScreen()
            }
            return
        }
        lastPinnedDisplayId = currentPinnedId
        isSuppressed = suppressed

        if suppressed {
            retractionAnimationGeneration &+= 1
            cancelHoverTask()
            cancelHoverPollingTask()
            panelShrinkTask?.cancel()
            panelShrinkTask = nil
            fullscreenCheckTask?.cancel()
            fullscreenCheckTask = nil
            retractionRefreshTask?.cancel()
            retractionRefreshTask = nil
            poofHideTask?.cancel()
            poofHideTask = nil
            suppressRedundantRetractedResizeOnce = false
            isHoveringActivationArea = false
            if coordinator.homeVisible {
                coordinator.homeVisible = false
                coordinator.currentTab = .home
            }
            if coordinator.homeHovered {
                coordinator.homeHovered = false
            }
            removeMouseMonitors()
            FloatingTooltipPresenter.shared.hideAll()
            setPanelMousePassThrough(panel, passThrough: true)
            panel.orderOut(nil)
        } else {
            retractionAnimationGeneration &+= 1
            let overlayMode = appState.settingsManager.overlayMode
            let size = coordinator.preferredSize(for: overlayMode)
            let retractable = isRetractableCompactPresentation
            lastContentSize = size
            lastObservedRetractablePresentation = retractable
            recordSessionFootprintIfOpen(size: size)
            let target = currentTargetScreen()
            let screen = target.screen
            targetScreenHasNotch = target.snapshot.hasHardwareNotch
            let shouldRetractWhenIdle = !usesDevelopmentScreenshotMode
                && (!targetScreenHasNotch || !appState.settingsManager.notchIdleVisible)
            isRetracted = shouldRetractWhenIdle

            if shouldRetractWhenIdle && retractable {
                suppressRedundantRetractedResizeOnce = false
                setPanelMousePassThrough(panel, passThrough: true)
                panel.setFrame(retractedFrame(screen: screen, size: size), display: true, animate: false)
                panel.alphaValue = 0
                panel.orderOut(nil)
            } else if shouldRetractWhenIdle {
                suppressRedundantRetractedResizeOnce = true
                setPanelMousePassThrough(panel, passThrough: false)
                panel.alphaValue = 1
                panel.setFrame(retractedFrame(screen: screen, size: size), display: true, animate: false)
                if !isHiddenForMissionControl {
                    IndicatorOverlayWindowSupport.beforeOverlayPresentation?()
                    panel.orderFrontRegardless()
                }
                let normalFrame = panelFrame(screen: screen, size: size)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = NotchMotion.duration
                    ctx.timingFunction = NotchMotion.timingFunction
                    panel.animator().setFrame(normalFrame, display: true)
                }
            } else {
                suppressRedundantRetractedResizeOnce = false
                setPanelMousePassThrough(panel, passThrough: false)
                panel.alphaValue = 1
                panel.setFrame(panelFrame(screen: screen, size: size), display: true, animate: false)
                if !isHiddenForMissionControl {
                    IndicatorOverlayWindowSupport.beforeOverlayPresentation?()
                    panel.orderFrontRegardless()
                }
            }
            installMouseMonitorsIfNeeded()
            if coordinator.homeVisible || coordinator.isOpen(for: overlayMode) {
                startHoverPolling(panel: panel)
            }
            startFullscreenMonitoring()
            scheduleRetractionRefresh()
        }
    }

    func teardown() {
        retractionAnimationGeneration &+= 1
        cancelHoverTask()
        cancelHoverPollingTask()
        panelShrinkTask?.cancel()
        fullscreenCheckTask?.cancel()
        retractionRefreshTask?.cancel()
        spaceFollowUpTask?.cancel()
        spaceFollowUpTask = nil
        poofHideTask?.cancel()
        removeMouseMonitors()
        poofController.teardown()
        FloatingTooltipPresenter.shared.hideAll()
        targetScreenCache.stopObserving()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        isHoveringActivationArea = false
        isRetracted = false
        isFullscreenActive = false
        targetScreenHasNotch = false
        isHiddenForMissionControl = false
        isSuppressed = false
        areScreensAsleep = false
        mouseLocationWhenScreensSlept = nil
        suppressRedundantRetractedResizeOnce = false
        lastPinnedDisplayId = nil
        panel?.close()
        panel = nil
    }

    // MARK: - Panel factory

    private func makePanel(screen: NSScreen, size: CGSize) -> NSPanel {
        let frame = panelFrame(screen: screen, size: size)

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.panelWindowLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.floatingCollectionBehavior
        )
        panel.backgroundColor   = .clear
        panel.isOpaque          = false
        panel.hasShadow         = false
        panel.ignoresMouseEvents = false
        panel.tabbingMode       = .disallowed
        panel.sharingType       = usesDevelopmentScreenshotMode ? .readOnly : .none  // visible to screenshots only in dev debug builds
        return panel
    }

    private func installContent(panel: NSPanel) {
        let content = NotchContentView(coordinator: coordinator)
            .environment(appState)
        let host = FirstMouseHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = panel.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    // MARK: - Frame calculation

    /// Spring-overshoot headroom: expanded states get extra window area so
    /// the SwiftUI morph can bounce past its target without clipping flat at
    /// the window edge. The closed notch hugs the hardware notch exactly so
    /// the window never blocks menu bar clicks.
    private func overshootBleed(for size: CGSize, screen: NSScreen) -> CGSize {
        let closedHeight = closedNotchSize(on: screen).height
        guard size.height > closedHeight + 1 else { return .zero }
        return CGSize(width: 32, height: 24)
    }

    private func windowSize(for size: CGSize, screen: NSScreen) -> CGSize {
        let bleed = overshootBleed(for: size, screen: screen)
        return CGSize(width: size.width + bleed.width, height: size.height + bleed.height)
    }

    private func panelFrame(screen: NSScreen, size: CGSize) -> NSRect {
        let window = windowSize(for: size, screen: screen)
        let screenFrame = screen.frame
        let x = round(screenFrame.midX - window.width / 2)
        let y = screenFrame.maxY - window.height

        return NSRect(origin: CGPoint(x: x, y: y), size: window)
    }

    /// Frame positioned just above the visible screen edge — panel is invisible.
    private func retractedFrame(screen: NSScreen, size: CGSize) -> NSRect {
        let window = windowSize(for: size, screen: screen)
        let screenFrame = screen.frame
        let x = round(screenFrame.midX - window.width / 2)
        return NSRect(origin: CGPoint(x: x, y: screenFrame.maxY), size: window)
    }

    /// The closed notch on its screen, so recovery hints drop out of it.
    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let screen = targetScreen()
        let size = closedNotchSize(on: screen)
        let frame = screen.frame
        let rect = CGRect(
            x: frame.midX - size.width / 2,
            y: frame.maxY - size.height,
            width: size.width,
            height: size.height
        )
        return (rect, .below)
    }

    private func targetScreen() -> NSScreen {
        currentTargetScreen().screen
    }

    private func currentTargetScreen() -> TargetScreen {
        targetScreenCache.value(for: appState.settingsManager.pinnedDisplayId)
    }

    var currentTargetScreenHasHardwareNotch: Bool {
        currentTargetScreen().snapshot.hasHardwareNotch
    }

    static func targetScreenHasHardwareNotch(pinnedDisplayId: Int?) -> Bool {
        resolveTargetScreen(pinnedDisplayId: pinnedDisplayId).safeAreaInsets.top > 0
    }

    private static func resolveTargetScreen(pinnedDisplayId: Int?) -> NSScreen {
        if let pinnedDisplayId {
            let cgId = CGDirectDisplayID(pinnedDisplayId)
            if let pinned = NSScreen.screens.first(where: { $0.displayID == cgId }) {
                return pinned
            }
        }
        return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
    }

    /// Everything that can move `NSScreen.main` or change the target
    /// screen's geometry. `NSScreen.main` follows our key window when there is
    /// one, and otherwise the display with the active space. A key window
    /// dragged to another display stays key, so window screen changes count
    /// too.
    static var targetScreenInvalidationTriggers: [(center: NotificationCenter, name: Notification.Name)] {
        let workspace = NSWorkspace.shared.notificationCenter
        return [
            (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
            (NotificationCenter.default, NSWindow.didBecomeKeyNotification),
            (NotificationCenter.default, NSWindow.didResignKeyNotification),
            (NotificationCenter.default, NSWindow.didChangeScreenNotification),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification),
            (workspace, NSWorkspace.didActivateApplicationNotification),
            (workspace, NSWorkspace.didWakeNotification),
        ]
    }

    /// The closed-notch size on `screen`, measured once per resolved target.
    /// A screen captured before the target was resolved again is measured
    /// directly.
    private func closedNotchSize(on screen: NSScreen) -> CGSize {
        if let target = targetScreenCache.currentValue, target.screen === screen {
            return target.closedNotchSize
        }
        return currentClosedNotchSize(screen: screen)
    }

    // MARK: - Hover detection

    private func installMouseMonitorsIfNeeded() {
        guard !isNotchOverlaySuppressed else { return }
        if mouseMovedGlobalMonitor == nil {
            mouseMovedGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleMouseMovedEvent()
                }
            }
        }
        if mouseMovedLocalMonitor == nil {
            mouseMovedLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleMouseMovedEvent()
                }
                return event
            }
        }
    }

    private func removeMouseMonitors() {
        if let monitor = mouseMovedGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMovedGlobalMonitor = nil
        }
        if let monitor = mouseMovedLocalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMovedLocalMonitor = nil
        }
    }

    private func handleMouseMovedEvent() {
        guard let panel, !isNotchOverlaySuppressed, !isHiddenForMissionControl else { return }
        let mouseLocation = NSEvent.mouseLocation
        if areScreensAsleep {
            guard mouseLocation != mouseLocationWhenScreensSlept else { return }
            areScreensAsleep = false
            mouseLocationWhenScreensSlept = nil
            startFullscreenMonitoring()
        }
        let screen = targetScreen()
        let inTopZone = mouseLocation.y >= screen.frame.maxY - Metrics.topHoverGateHeight
            && targetScreenHoverBounds(screen).contains(mouseLocation)
        let hasActiveHoverState = hoverPollingTask != nil
            || coordinator.homeVisible
            || coordinator.homeHovered
            || isHoveringActivationArea
            || hoverTask != nil
            || coordinator.isOpen(for: appState.settingsManager.overlayMode)
        guard inTopZone || hasActiveHoverState else { return }

        let shouldRevealHome = inTopZone
            && hoverActivationFrame(for: panel, screen: screen).contains(mouseLocation)
        setHomeHoverState(shouldRevealHome)
        if shouldKeepHoverPolling(shouldRevealHome: shouldRevealHome), hoverPollingTask == nil {
            startHoverPolling(panel: panel)
        }
    }

    private func shouldKeepHoverPolling(shouldRevealHome: Bool) -> Bool {
        if isNotchOverlaySuppressed || isHiddenForMissionControl || areScreensAsleep {
            return false
        }
        if shouldRevealHome
            || coordinator.homeVisible
            || coordinator.homeHovered
            || isHoveringActivationArea
            || hoverTask != nil
            || coordinator.isOpen(for: appState.settingsManager.overlayMode) {
            return true
        }
        let screen = targetScreen()
        let mouseLocation = NSEvent.mouseLocation
        return mouseLocation.y >= screen.frame.maxY - Metrics.topHoverGateHeight
            && targetScreenHoverBounds(screen).contains(mouseLocation)
    }

    @discardableResult
    private func evaluateHover(panel: NSPanel) -> Bool {
        let mouseLocation = NSEvent.mouseLocation
        if areScreensAsleep {
            // Moving the pointer wakes the displays, so a missed
            // wake notification can't leave hover switched off.
            guard mouseLocation != mouseLocationWhenScreensSlept else { return false }
            areScreensAsleep = false
            mouseLocationWhenScreensSlept = nil
            startFullscreenMonitoring()
        }
        let screen = targetScreen()
        let shouldRevealHome = targetScreenHoverBounds(screen).contains(mouseLocation)
            && hoverActivationFrame(for: panel, screen: screen).contains(mouseLocation)
        setHomeHoverState(shouldRevealHome)
        return shouldRevealHome
    }

    private func cancelHoverTask() {
        hoverTaskGeneration &+= 1
        hoverTask?.cancel()
        hoverTask = nil
    }

    private func cancelHoverPollingTask() {
        hoverPollingGeneration &+= 1
        hoverPollingTask?.cancel()
        hoverPollingTask = nil
        hoverPollingPanel = nil
    }

    private func startHoverPolling(panel: NSPanel) {
        if hoverPollingTask != nil, hoverPollingPanel === panel {
            return
        }
        cancelHoverPollingTask()
        let generation = hoverPollingGeneration
        hoverPollingPanel = panel
        hoverPollingTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.hoverPollingGeneration == generation {
                    self.hoverPollingTask = nil
                    self.hoverPollingPanel = nil
                }
            }
            while !Task.isCancelled {
                guard let self, let currentPanel = self.panel, currentPanel === panel else { break }
                // NSEvent.mouseLocation (AppKit space) — Quartz events use a
                // flipped Y and can make the Dock edge trigger the notch zone.
                // Target-screen gate: an adjacent display sharing an edge with
                // the target (e.g. a screen physically below a pinned no-notch
                // display) puts its dock at y ≈ 0 in AppKit coords, matching
                // the target's maxY-based activation rect.
                let shouldRevealHome = self.evaluateHover(panel: currentPanel)
                guard self.shouldKeepHoverPolling(shouldRevealHome: shouldRevealHome) else { break }
                let interval = self.hoverPollingInterval()
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func targetScreenHoverBounds(_ screen: NSScreen) -> NSRect {
        var bounds = screen.frame
        // The activation rect intentionally extends above the display edge so
        // hovering the top pixel still counts. NSRect.contains excludes maxY,
        // so the target-screen gate needs the same allowance.
        bounds.size.height += 2
        return bounds
    }

    private func hoverActivationFrame(for panel: NSPanel, screen: NSScreen) -> NSRect {
        if isNotchOverlaySuppressed { return .zero }

        // When retracted and idle, either provide edge-hover or disable entirely.
        if isRetracted && isRetractableCompactPresentation {
            if isFullscreenActive {
                return .zero  // No hover during fullscreen apps
            }
            return edgeActivationRect(screen: screen)
        }

        // While the notch is open or animating open, use a generous frame based on
        // the target (open) size so the mouse doesn't accidentally leave during the
        // panel resize animation, which would cause flickering.
        if coordinator.isOpen(for: appState.settingsManager.overlayMode) {
            let openSize = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
            let openFrame = panelFrame(screen: screen, size: openSize)
            return openFrame.insetBy(dx: -18, dy: -12)
        }

        let closedFrame = panel.frame
        // Inset horizontally so the outer edges of the notch don't trigger on
        // casual mouse passes, and keep the top extension for boundary capture.
        let insetX: CGFloat = 20
        return NSRect(
            x: closedFrame.origin.x + insetX,
            y: closedFrame.origin.y,
            width: closedFrame.width - insetX * 2,
            height: closedFrame.height + 2  // extend past screen top edge — NSRect.contains excludes maxY
        )
    }

    /// Activation zone at the top-center of the screen for edge-hover reveal.
    /// On monitors without a hardware notch the panel retracts completely, so
    /// keep the hidden hover target shaped like the closed notch instead of a
    /// hairline edge strip. That lets the same physical spot reopen it after it
    /// has closed.
    private func edgeActivationRect(screen: NSScreen) -> NSRect {
        let closedSize = closedNotchSize(on: screen)
        let x = round(screen.frame.midX - closedSize.width / 2)
        let height = max(24, min(closedSize.height, 44))
        // Closed-notch-height zone at the very top; extends 2pt past maxY so
        // NSRect.contains captures the boundary pixel.
        return NSRect(x: x, y: screen.frame.maxY - height, width: closedSize.width, height: height + 2)
    }

    private var isRetractableCompactPresentation: Bool {
        coordinator.presentationStyle(for: appState.settingsManager.overlayMode) == .compact
            && !coordinator.showsHome
    }

    private func setHomeHoverState(_ isHovering: Bool) {
        if isNotchOverlaySuppressed {
            if coordinator.homeHovered {
                coordinator.homeHovered = false
            }
            return
        }
        if coordinator.homeHovered != isHovering {
            coordinator.homeHovered = isHovering
        }
        guard isHovering != isHoveringActivationArea else { return }

        // Hysteresis: ignore rapid state flips during animation.
        let now = ContinuousClock.now
        let elapsed = now - lastTransitionTime
        if elapsed < .milliseconds(300) { return }

        isHoveringActivationArea = isHovering
        lastTransitionTime = now
        cancelHoverTask()

        if isHovering {
            guard !coordinator.homeVisible else { return }
            let generation = hoverTaskGeneration
            hoverTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.hoverTaskGeneration == generation {
                        self.hoverTask = nil
                    }
                }
                // Longer dwell when retracted to avoid accidental triggers at screen edge
                let dwell: Duration = self?.isRetracted == true ? .milliseconds(400) : .milliseconds(350)
                try? await Task.sleep(for: dwell)
                guard let self,
                      !Task.isCancelled,
                      !self.isNotchOverlaySuppressed,
                      self.coordinator.homeVisible == false
                else { return }
                // Don't trigger home expansion when the notch is already open
                // (recording, processing, error). The manual resize to idle-open
                // size conflicts with the coordinator's preferred size, creating
                // a panel/content mismatch that causes layout glitches.
                guard self.coordinator.presentationStyle(for: self.appState.settingsManager.overlayMode) == .compact else { return }
                // Haptic fires only when we actually commit to expanding.
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

                if self.isRetracted {
                    // Slide panel down from above the screen edge, then show home.
                    self.retractionAnimationGeneration &+= 1
                    let screen = self.targetScreen()
                    let size = CGSize(width: NotchSizes.idleOpenWidth, height: NotchSizes.idleOpenHeight)
                    self.lastContentSize = size
                    if let panel = self.panel {
                        self.setPanelMousePassThrough(panel, passThrough: false)
                        panel.alphaValue = 1
                        if !self.isHiddenForMissionControl {
                            self.ensureNotchFrontAndOnActiveSpace()
                        }
                        panel.setFrame(self.retractedFrame(screen: screen, size: size), display: true, animate: false)
                        let normalFrame = self.panelFrame(screen: screen, size: size)
                        NSAnimationContext.runAnimationGroup({ ctx in
                            ctx.duration = NotchMotion.duration
                            ctx.timingFunction = NotchMotion.timingFunction
                            panel.animator().setFrame(normalFrame, display: true)
                        }, completionHandler: nil)
                        self.startHoverPolling(panel: panel)
                    }
                    self.coordinator.homeVisible = true
                } else {
                    // Pre-expand the panel BEFORE setting homeVisible so the frame is
                    // already correct when SwiftUI starts animating on the same frame.
                    self.resize(to: CGSize(width: NotchSizes.idleOpenWidth, height: NotchSizes.idleOpenHeight))
                    self.coordinator.homeVisible = true
                    if let panel = self.panel {
                        self.startHoverPolling(panel: panel)
                    }
                }
            }
        } else {
            guard coordinator.homeVisible else { return }
            let generation = hoverTaskGeneration
            hoverTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.hoverTaskGeneration == generation {
                        self.hoverTask = nil
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
                guard let self,
                      !Task.isCancelled,
                      self.coordinator.homeVisible
                else { return }
                self.coordinator.homeVisible = false
                self.coordinator.currentTab = .home
            }
        }
    }

    // MARK: - Screen change

    @objc private func screensChanged() {
        // Defer frame update to the next run-loop tick — this notification fires
        // synchronously inside AppKit's display cycle, and calling setFrame here
        // can trigger a re-entrant layout crash in NSHostingView (SIGABRT).
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !self.isNotchOverlaySuppressed else { return }
            self.retractionAnimationGeneration &+= 1
            let screen = self.targetScreen()
            let size = self.lastContentSize ?? panel.frame.size

            if self.isRetracted && self.isRetractableCompactPresentation {
                self.setPanelMousePassThrough(panel, passThrough: true)
                self.setFrameIfNeeded(panel, self.retractedFrame(screen: screen, size: size), animate: false)
                panel.alphaValue = 0
                panel.orderOut(nil)
            } else {
                self.setPanelMousePassThrough(panel, passThrough: false)
                panel.alphaValue = 1
                self.setFrameIfNeeded(panel, self.panelFrame(screen: screen, size: size), animate: false)
                self.ensureNotchFrontAndOnActiveSpace()
            }
            self.scheduleRetractionRefresh()
            self.startFullscreenMonitoring()
        }
    }

    @objc private func activeSpaceChanged() {
        guard !isNotchOverlaySuppressed else { return }
        ensureNotchFrontAndOnActiveSpace(forceSpaceReattach: true)
        scheduleRetractionRefresh()
        scheduleSpaceTransitionFollowUp()
    }

    func handleActivationPolicyChange() {
        guard let panel, !isNotchOverlaySuppressed, !isHiddenForMissionControl else { return }
        IndicatorOverlayWindowSupport.reassertPanelAfterActivationPolicyChange(panel)
    }

    private func ensureNotchFrontAndOnActiveSpace(forceSpaceReattach: Bool = false) {
        guard let panel, !isNotchOverlaySuppressed, !isHiddenForMissionControl else { return }
        _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            forceSpaceReattach: forceSpaceReattach
        )
    }

    private func scheduleSpaceTransitionFollowUp() {
        spaceFollowUpTask?.cancel()
        spaceFollowUpTask = Task { @MainActor [weak self] in
            for delayMs in IndicatorSpaceRehomeBudget.followUpDelaysMs {
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self,
                      let panel = self.panel,
                      !self.isNotchOverlaySuppressed,
                      !self.isHiddenForMissionControl else { return }
                if !panel.isOnActiveSpace {
                    _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
                        panel,
                        forceSpaceReattach: true
                    )
                }
            }
        }
    }

    @objc private func screensDidSleep() {
        areScreensAsleep = true
        mouseLocationWhenScreensSlept = NSEvent.mouseLocation
        cancelHoverPollingTask()
        fullscreenCheckTask?.cancel()
        fullscreenCheckTask = nil
    }

    @objc private func screensDidWake() {
        guard areScreensAsleep else { return }
        areScreensAsleep = false
        mouseLocationWhenScreensSlept = nil
        guard let panel, !isNotchOverlaySuppressed else { return }
        startFullscreenMonitoring()
        scheduleRetractionRefresh()
        let shouldRevealHome = evaluateHover(panel: panel)
        if shouldKeepHoverPolling(shouldRevealHome: shouldRevealHome) {
            startHoverPolling(panel: panel)
        }
    }

    @objc private func notchIdleVisibleChanged() {
        guard !isNotchOverlaySuppressed else { return }
        // Force re-evaluation — clear cached retraction state so updateRetraction()
        // applies the new setting immediately.
        isRetracted = false
        scheduleRetractionRefresh()
    }

    @objc private func notchOverlayVisibilityChanged() {
        syncNotchOverlayVisibility()
    }

    private func observeOverlayReadiness() {
        guard panel != nil, !appState.isOverlayReadyForPresentation else { return }
        withObservationTracking {
            _ = appState.isOverlayReadyForPresentation
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panel != nil else { return }
                self.syncNotchOverlayVisibility()
                if !self.appState.isOverlayReadyForPresentation {
                    self.observeOverlayReadiness()
                }
            }
        }
    }

    // MARK: - Mission Control hiding

    /// Dock becomes the frontmost app during Mission Control and Launchpad.
    /// Hide the panel so it doesn't overlap the scaled window previews.
    @objc private func appDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let isDock = app.bundleIdentifier == "com.apple.dock"
        updateMissionControlVisibility(isDock: isDock)
        if !isNotchOverlaySuppressed {
            scheduleRetractionRefresh()
        }
    }

    private func updateMissionControlVisibility(isDock: Bool) {
        guard isDock != isHiddenForMissionControl else { return }
        isHiddenForMissionControl = isDock
        guard let panel else { return }

        if isDock {
            FloatingTooltipPresenter.shared.hideAll()
            setPanelMousePassThrough(panel, passThrough: true)
            panel.orderOut(nil)
        } else if !isNotchOverlaySuppressed {
            IndicatorOverlayWindowSupport.beforeOverlayPresentation?()
            setPanelMousePassThrough(panel, passThrough: isRetracted && isRetractableCompactPresentation)
            panel.orderFrontRegardless()
        }
    }

    // MARK: - Retraction (no-notch screens & fullscreen)

    /// Polls retraction state (fullscreen detection on non-notch screens).
    private func startFullscreenMonitoring() {
        fullscreenCheckTask?.cancel()
        fullscreenCheckTask = nil
        guard !isNotchOverlaySuppressed, !areScreensAsleep, shouldMonitorFullscreenState() else { return }
        fullscreenCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshRetractionState()
                try? await Task.sleep(for: PollingInterval.fullscreenBackup)
            }
        }
    }

    private func shouldMonitorFullscreenState() -> Bool {
        !currentTargetScreen().snapshot.hasHardwareNotch
    }

    private func scheduleRetractionRefresh() {
        retractionRefreshTask?.cancel()
        guard !isNotchOverlaySuppressed else { return }
        retractionRefreshTask = Task { [weak self] in
            await self?.refreshRetractionState()
        }
    }

    private func refreshRetractionState() async {
        guard let panel, !isNotchOverlaySuppressed else { return }
        let target = currentTargetScreen()
        let screen = target.screen
        let screenSnapshot = target.snapshot

        let isFullscreenActive = if screenSnapshot.hasHardwareNotch {
            false
        } else {
            await Task.detached(priority: .utility) {
                Self.isFullscreenAppActive(on: screenSnapshot)
            }.value
        }

        guard !Task.isCancelled, self.panel != nil, !self.isNotchOverlaySuppressed else { return }

        targetScreenHasNotch = screenSnapshot.hasHardwareNotch
        self.isFullscreenActive = isFullscreenActive

        // Retract on any screen without a hardware notch, or when the user
        // has chosen to hide the idle notch overlay.
        let shouldRetract = !usesDevelopmentScreenshotMode
            && (!screenSnapshot.hasHardwareNotch || !appState.settingsManager.notchIdleVisible)

        guard shouldRetract != isRetracted else { return }
        isRetracted = shouldRetract

        if shouldRetract {
            // Retract immediately if idle; if active the next resize call will
            // keep the panel visible until the session ends.
            if isRetractableCompactPresentation {
                retractionAnimationGeneration &+= 1
                let generation = retractionAnimationGeneration
                setPanelMousePassThrough(panel, passThrough: true)
                let size = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
                let frame = retractedFrame(screen: screen, size: size)
                guard Self.framesDiffer(panel.frame, frame) else {
                    panel.alphaValue = 0
                    panel.orderOut(nil)
                    return
                }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    panel.animator().setFrame(frame, display: true)
                }, completionHandler: { [weak self, weak panel] in
                    Task { @MainActor [weak self, weak panel] in
                        guard let self, let panel, self.panel === panel else { return }
                        self.completeRetractionIfCurrent(generation: generation, panel: panel)
                    }
                })
            }
        } else {
            // Screen now has a hardware notch — restore normal position.
            retractionAnimationGeneration &+= 1
            setPanelMousePassThrough(panel, passThrough: false)
            panel.alphaValue = 1
            let size = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
            setFrameIfNeeded(panel, panelFrame(screen: screen, size: size), animate: false)
            ensureNotchFrontAndOnActiveSpace()
        }
    }

    private func setPanelMousePassThrough(_ panel: NSPanel, passThrough: Bool) {
        if panel.ignoresMouseEvents != passThrough {
            panel.ignoresMouseEvents = passThrough
        }
    }

    private func setFrameIfNeeded(_ panel: NSPanel, _ frame: CGRect, animate: Bool) {
        guard Self.framesDiffer(panel.frame, frame) else { return }
        panel.setFrame(frame, display: true, animate: animate)
    }

    private static func framesDiffer(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) > 0.5
            || abs(lhs.origin.y - rhs.origin.y) > 0.5
            || abs(lhs.width - rhs.width) > 0.5
            || abs(lhs.height - rhs.height) > 0.5
    }

    /// Returns `true` when a window from another process covers the entire screen,
    /// indicating a fullscreen app is active.
    private nonisolated static func isFullscreenAppActive(on screen: ScreenSnapshot) -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }

        let myPID = ProcessInfo.processInfo.processIdentifier

        // CGWindowListCopyWindowInfo uses top-left origin; convert screen frame.
        let screenRect = CGRect(
            x: screen.frame.origin.x,
            y: screen.primaryScreenHeight - screen.frame.origin.y - screen.frame.height,
            width: screen.frame.width,
            height: screen.frame.height
        )

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != myPID,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }

            let w = bounds["Width"] ?? 0
            let h = bounds["Height"] ?? 0

            if w >= screenRect.width && h >= screenRect.height {
                return true
            }
        }

        return false
    }

    // MARK: - Resize (called by NotchContentView when state changes)

    func resize(to size: CGSize, animated: Bool = true) {
        guard let panel else { return }
        if isNotchOverlaySuppressed { return }
        lastContentSize = size
        recordSessionFootprintIfOpen(size: size)
        panelShrinkTask?.cancel()
        panelShrinkTask = nil
        retractionAnimationGeneration &+= 1

        let screen = targetScreen()
        let normalFrame = panelFrame(screen: screen, size: size)

        // --- Retracted path (no-notch / fullscreen) ---
        // Panel hides above the screen edge when idle and slides down
        // when an active session begins or the home panel is revealed.
        if isRetracted {
            if isRetractableCompactPresentation {
                // Retract: let SwiftUI shrink the content, then slide the panel up.
                panelShrinkTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(420))
                    guard let self,
                          !Task.isCancelled,
                          let panel = self.panel,
                          self.isRetracted,
                          self.isRetractableCompactPresentation,
                          !self.isNotchOverlaySuppressed else { return }
                    self.retractionAnimationGeneration &+= 1
                    let generation = self.retractionAnimationGeneration
                    self.setPanelMousePassThrough(panel, passThrough: true)
                    let hidden = self.retractedFrame(screen: screen, size: size)
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.25
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                        panel.animator().setFrame(hidden, display: true)
                    }, completionHandler: { [weak self, weak panel] in
                        Task { @MainActor [weak self, weak panel] in
                            guard let self, let panel, self.panel === panel else { return }
                            self.completeRetractionIfCurrent(generation: generation, panel: panel)
                        }
                    })
                }
                return
            }

            // Reveal: snap the panel to the correct size above the screen, then
            // animate it sliding down into view.
            setPanelMousePassThrough(panel, passThrough: false)
            let isCurrentlyRetracted = !panel.isVisible || panel.frame.origin.y >= screen.frame.maxY - 1
            if isCurrentlyRetracted {
                panel.alphaValue = 1
                if !isHiddenForMissionControl {
                    ensureNotchFrontAndOnActiveSpace()
                }
                let aboveScreen = retractedFrame(screen: screen, size: size)
                panel.setFrame(aboveScreen, display: true, animate: false)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = NotchMotion.duration
                    ctx.timingFunction = NotchMotion.timingFunction
                    panel.animator().setFrame(normalFrame, display: true)
                }
            } else {
                // Already visible (mid-session size change) — use normal logic.
                panel.alphaValue = 1
                panel.setFrame(normalFrame, display: true, animate: false)
            }
            if coordinator.homeVisible || coordinator.isOpen(for: appState.settingsManager.overlayMode) {
                startHoverPolling(panel: panel)
            }
            return
        }

        // --- Normal (non-retracted) path ---
        setPanelMousePassThrough(panel, passThrough: false)
        panel.alphaValue = 1
        let isExpanding = !panel.isVisible
            || normalFrame.width > panel.frame.width + 1
            || normalFrame.height > panel.frame.height + 1

        if !isHiddenForMissionControl && !panel.isVisible {
            ensureNotchFrontAndOnActiveSpace()
        }
        if coordinator.homeVisible || coordinator.isOpen(for: appState.settingsManager.overlayMode) {
            startHoverPolling(panel: panel)
        }

        let isSmallChange = abs(normalFrame.height - panel.frame.height) < 50
            && abs(normalFrame.width - panel.frame.width) < 50

        if !animated {
            panel.setFrame(normalFrame, display: true, animate: false)
        } else if isSmallChange && isExpanding {
            // Small expansion (e.g. error row appearing): animate the panel frame
            // in sync with SwiftUI. Never animate contractions — even a 1px panel
            // frame shift can produce a visible gap between the screen top and the
            // notch due to CoreAnimation subpixel interpolation.
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NotchMotion.duration
                ctx.timingFunction = NotchMotion.timingFunction
                panel.animator().setFrame(normalFrame, display: true)
            }
        } else if isExpanding {
            // Large expansion: snap panel to target immediately so SwiftUI has room to animate into.
            panel.setFrame(normalFrame, display: true, animate: false)
        } else {
            // Contracting: keep the panel at its current (larger) size while SwiftUI
            // animates the NotchShape shrinking, then snap the panel down after.
            panelShrinkTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(420))
                guard let self, !Task.isCancelled, let panel = self.panel else { return }
                panel.setFrame(normalFrame, display: true, animate: false)
            }
        }
    }

    private func observeCoordinator() {
        withObservationTracking {
            _ = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
            _ = coordinator.isMeetingRecording
            _ = coordinator.isHotMicActive
            _ = coordinator.activeModelTransfer
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panel != nil else { return }
                let wasSuppressed = self.isSuppressed
                self.syncNotchOverlayVisibility()
                if !self.isSuppressed {
                    // `preferredSize` tracks `structuralState` rather than `liveMeter`,
                    // so 20 Hz audio ticks never re-fire this observer. Still guard against
                    // structural updates that leave the target size unchanged.
                    let size = self.coordinator.preferredSize(for: self.appState.settingsManager.overlayMode)
                    let retractable = self.isRetractableCompactPresentation
                    let suppressNoOpRetractedResize = self.suppressRedundantRetractedResizeOnce
                        && size == self.lastContentSize
                        && retractable == self.lastObservedRetractablePresentation
                    self.suppressRedundantRetractedResizeOnce = false
                    if !wasSuppressed && !suppressNoOpRetractedResize && (
                        self.isRetracted
                            || size != self.lastContentSize
                            || retractable != self.lastObservedRetractablePresentation
                    ) {
                        self.resize(to: size)
                    }
                    self.lastObservedRetractablePresentation = retractable
                }
                self.observeCoordinator()
            }
        }
    }

    // MARK: - Dismiss poof

    private func observeDismissPoof() {
        withObservationTracking {
            _ = coordinator.dismissPoofCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panel != nil else { return }
                self.playDismissPoof()
                self.observeDismissPoof()
            }
        }
    }

    /// The session notch that just ended poofs away instead of shrinking.
    private func playDismissPoof() {
        guard let panel,
              !isNotchOverlaySuppressed,
              !isHiddenForMissionControl,
              // A level-up expression or the meeting strip may have reopened
              // the notch in the same tick — nothing disappeared, so no poof.
              !coordinator.isOpen(for: appState.settingsManager.overlayMode)
        else { return }

        let target = currentTargetScreen()
        let screen = target.screen
        let closedSize = target.closedNotchSize
        let sourceSize = lastSessionContentSize
            ?? CGSize(width: NotchSizes.minimalStripWidth(for: closedSize), height: closedSize.height + 1)
        guard poofController.play(
            sourceSize: sourceSize,
            bottomCornerRadius: lastSessionBottomCornerRadius,
            on: screen,
            over: panel
        ) else { return }

        // Where the idle notch hides (no hardware notch / idle hidden), the
        // poof is the exit: drop the panel while the ghost still covers it
        // rather than sliding a closed notch up afterwards.
        guard isRetracted else { return }
        poofHideTask?.cancel()
        poofHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled, let panel = self.panel,
                  self.isRetracted, self.isRetractableCompactPresentation
            else { return }
            self.panelShrinkTask?.cancel()
            self.panelShrinkTask = nil
            self.retractionAnimationGeneration &+= 1
            self.setPanelMousePassThrough(panel, passThrough: true)
            panel.alphaValue = 0
            let size = self.lastContentSize ?? self.coordinator.preferredSize(for: self.appState.settingsManager.overlayMode)
            panel.setFrame(self.retractedFrame(screen: self.targetScreen(), size: size), display: true, animate: false)
            panel.orderOut(nil)
        }
    }

    // MARK: - Display pinning

    /// Move the panel to the pinned display (or back to main if unpinned).
    func repositionToTargetScreen() {
        lastPinnedDisplayId = appState.settingsManager.pinnedDisplayId
        targetScreenCache.invalidate()
        guard let panel, !isNotchOverlaySuppressed else { return }
        retractionAnimationGeneration &+= 1
        let target = currentTargetScreen()
        let screen = target.screen
        let size = coordinator.preferredSize(for: appState.settingsManager.overlayMode)
        let hasNotch = target.snapshot.hasHardwareNotch
        targetScreenHasNotch = hasNotch
        let shouldRetractWhenIdle = !usesDevelopmentScreenshotMode
            && (!hasNotch || !appState.settingsManager.notchIdleVisible)
        isRetracted = shouldRetractWhenIdle

        if shouldRetractWhenIdle && isRetractableCompactPresentation {
            setPanelMousePassThrough(panel, passThrough: true)
            panel.setFrame(retractedFrame(screen: screen, size: size), display: true, animate: false)
            panel.alphaValue = 0
            panel.orderOut(nil)
        } else {
            setPanelMousePassThrough(panel, passThrough: false)
            panel.alphaValue = 1
            panel.setFrame(panelFrame(screen: screen, size: size), display: true, animate: false)
        }
        scheduleRetractionRefresh()
        startFullscreenMonitoring()
        if !(shouldRetractWhenIdle && isRetractableCompactPresentation) {
            ensureNotchFrontAndOnActiveSpace()
        }
        scheduleSpaceTransitionFollowUp()
    }

    private func hoverPollingInterval() -> Duration {
        if isNotchOverlaySuppressed || isHiddenForMissionControl || areScreensAsleep {
            return PollingInterval.hoverDisabled
        }

        if isRetracted {
            if isFullscreenActive && isRetractableCompactPresentation {
                return PollingInterval.hoverDisabled
            }
            return PollingInterval.hoverRetracted
        }

        if coordinator.homeVisible || coordinator.isOpen(for: appState.settingsManager.overlayMode) {
            return PollingInterval.hoverOpen
        }

        return PollingInterval.hoverIdle
    }
}

// MARK: - NSScreen display ID helper

extension NSScreen {
    /// The CoreGraphics display ID for this screen.
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
    }
}
