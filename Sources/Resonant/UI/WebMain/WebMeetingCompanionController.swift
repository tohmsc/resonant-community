import AppKit
import WebKit

enum WebMeetingCompanion {
    static let dockYDefaultsKey = "webMeetingCompanionDockY"
}

/// The floating meeting companion, shaped after Granola's meeting widget: a
/// small tab docked to the right edge of the screen that shows live audio,
/// widens on hover and opens your notes on click; a card at the top right when
/// a meeting is detected. Same React page as the main window
/// (`index.html?view=companion`) in a borderless panel.
///
/// Hidden from screen sharing and screenshots (`sharingType = .none`).
///
/// With `MeetingIndicatorStyle.notch` the ears beside the notch carry a
/// recording meeting, so the edge tab steps aside while it records; the
/// "meeting detected" card and the notes panel still show.
///
/// Mode changes and panel geometry come from `WebCompanionModeStateMachine`;
/// this class only applies them to the panel.
@MainActor
final class WebMeetingCompanionController: NSObject, NSWindowDelegate {

    typealias Mode = WebCompanionModeStateMachine.Mode

    nonisolated static var panelWindowLevel: NSWindow.Level {
        IndicatorOverlayWindowSupport.panelWindowLevel
    }

    nonisolated static var panelCollectionBehavior: NSWindow.CollectionBehavior {
        IndicatorOverlayWindowSupport.floatingCollectionBehavior
    }

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var bridge: WebUIBridge?
    private var messageProxy: WeakScriptMessageHandlerProxy?
    private weak var appState: AppState?
    private var modeMachine = WebCompanionModeStateMachine()
    private var isSettingFrame = false
    /// Shown, but ordered out because the notch carries the meeting.
    private var isTabSuppressed = false

    // Set and cleared on the main actor only; the nonisolated `deinit` reads
    // them to cancel a pending snap and unregister the message handler.
    nonisolated(unsafe) private var dragSnapWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?
    nonisolated(unsafe) private var idleTeardownTask: Task<Void, Never>?

    var mode: Mode { modeMachine.mode }
    var isVisible: Bool { panel?.isVisible ?? false }

    deinit {
        idleTeardownTask?.cancel()
        dragSnapWorkItem?.cancel()
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: registeredContentController)
        }
    }

    func show(
        appState: AppState,
        mode: Mode,
        onClose: @escaping () -> Void,
        onOpenMain: (() -> Void)? = nil,
        onUserExpandedChoice: ((Bool) -> Void)? = nil
    ) {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        self.appState = appState
        if panel == nil { build(appState: appState, mode: mode) }
        bridge?.onCompanionMode = { [weak self] raw in
            guard let self else { return }
            if raw == "open-main" {
                if self.isCapturingMeeting {
                    onUserExpandedChoice?(false)
                    self.setMode(.dock, animated: false)
                }
                onOpenMain?()
                return
            }
            let transition = self.modeMachine.applyClientMode(raw, activeRecording: self.isCapturingMeeting)
            switch transition.kind {
            case .closeToDock, .closeAndHide:
                // The host decides: dock while capturing, otherwise hide.
                onClose()
            case .changeMode:
                if let expanded = transition.userExpandedChoiceDelta {
                    onUserExpandedChoice?(expanded)
                }
                self.setMode(transition.mode, animated: transition.shouldAnimate)
            case .replayCurrentMode:
                self.pushMode()
            }
        }
        cancelDragSnap()
        modeMachine.applyShow(mode: mode)
        applyFrame(animated: false, preferCurrentScreen: false)
        isTabSuppressed = shouldSuppressTab
        if isTabSuppressed {
            panel?.orderOut(nil)
        } else if let panel {
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: Self.panelWindowLevel,
                collectionBehavior: Self.panelCollectionBehavior
            )
        }
        bridge?.streamsMeetingLevels = true
        // Starts observers the first time; afterwards refreshes the page and
        // re-reads whether a meeting is recording (for the level stream).
        // A suppressed tab stays quiet until it is shown.
        bridge?.setVisible(!isTabSuppressed)
        pushMode()
    }

    func setMode(_ mode: Mode, animated: Bool = true) {
        cancelDragSnap()
        modeMachine.applySetMode(mode)
        applyFrame(animated: animated, preferCurrentScreen: true)
        pushMode()
        refreshTabVisibility()
    }

    func repositionForDisplayChange() {
        guard let panel,
              modeMachine.phase == .visible,
              !isTabSuppressed,
              dragSnapWorkItem == nil,
              NSEvent.pressedMouseButtons & 1 == 0
        else { return }
        applyFrame(animated: false, preferCurrentScreen: false)
        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: Self.panelWindowLevel,
            collectionBehavior: Self.panelCollectionBehavior
        )
    }

    /// Orders the edge tab out while the notch carries a recording meeting,
    /// and back in otherwise (style changed, recording stopped, panel opened).
    /// Does nothing while the companion is closed.
    func refreshTabVisibility() {
        guard let panel, modeMachine.phase == .visible else { return }
        let suppress = shouldSuppressTab
        if suppress {
            panel.orderOut(nil)
            if !isTabSuppressed {
                isTabSuppressed = true
                bridge?.setVisible(false)
            }
        } else {
            if isTabSuppressed {
                isTabSuppressed = false
                bridge?.setVisible(true)
                pushMode()
            }
            if !panel.isVisible || !panel.isOnActiveSpace {
                IndicatorOverlayWindowSupport.presentFloatingPanel(
                    panel,
                    level: Self.panelWindowLevel,
                    collectionBehavior: Self.panelCollectionBehavior
                )
            }
        }
    }

    /// The tab (narrow or widened) is the only layout the notch can stand in
    /// for, and only once audio is actually being captured: the same test
    /// `AppState.applyMeetingIndicatorStyle` uses for the ears, so exactly one
    /// of the two is on screen.
    private var shouldSuppressTab: Bool {
        guard modeMachine.mode.isTab, let appState else { return false }
        if appState.hostsMeetingIndicatorInBottomPill {
            let phase = appState.meetingCompanionState.phase
            let activeCapture = !appState.isCancellingMeetingStart && (
                appState.meetingRecorderManager?.isRecording == true
                    || appState.meetingRecorderManager?.isStartingSession == true
            )
            if phase == .starting
                || phase == .recording
                || phase == .error
                || activeCapture {
                return true
            }
        }
        // Hide the tab only while the notch ears are actually up, so the tab
        // returns the moment Stop takes them down (during the write-up too).
        return appState.notchCoordinator.isMeetingRecording
            && !appState.settingsManager.meetingIndicatorStyle.showsEdgeTab(
                notchHidden: appState.settingsManager.notchHidden,
                isCapturing: appState.meetingRecorderManager?.isRecording == true
            )
    }

    func close() {
        cancelDragSnap()
        isTabSuppressed = false
        // Drop the host's close/expand callbacks while hidden; `show` installs
        // fresh ones.
        bridge?.onCompanionMode = nil
        modeMachine.applyHide()
        bridge?.setVisible(false)
        panel?.orderOut(nil)
        scheduleIdleTeardown()
    }

    /// Releases the panel, web view and bridge; the next `show` builds fresh ones.
    func tearDown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        cancelDragSnap()
        isTabSuppressed = false
        modeMachine.applyHide()
        if let registeredContentController {
            registeredContentController.removeScriptMessageHandler(forName: WebMainWindow.scriptMessageHandlerName, contentWorld: .page)
        }
        registeredContentController = nil
        bridge?.tearDown()
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        webView = nil
        bridge = nil
        messageProxy = nil
    }

    func tearDownIfHidden() {
        guard panel?.isVisible != true,
              appState == nil || appState?.meetingCompanionState.phase == .hidden else {
            return
        }
        tearDown()
    }

    private func scheduleIdleTeardown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled, let self else { return }
            self.tearDownIfHidden()
        }
    }

    /// Mirrors the host's rule for "close": while a meeting is being captured
    /// the companion docks instead of hiding.
    private var isCapturingMeeting: Bool {
        guard let appState else { return false }
        let phase = appState.meetingCompanionState.phase
        return phase == .recording
            || phase == .starting
            || appState.meetingRecorderManager?.isRecording == true
            || appState.meetingRecorderManager?.isStartingSession == true
    }

    private var hasConnectedPinnedDisplay: Bool {
        guard let pinnedDisplayId = appState?.settingsManager.pinnedDisplayId else { return false }
        let cgId = CGDirectDisplayID(pinnedDisplayId)
        return NSScreen.screens.contains { $0.displayID == cgId }
    }

    private func resolvedTargetScreen() -> NSScreen? {
        IndicatorOverlayWindowSupport.resolveTargetScreen(pinnedDisplayId: appState?.settingsManager.pinnedDisplayId)
    }

    private func applyFrame(animated: Bool, preferCurrentScreen: Bool = false) {
        guard let panel else { return }
        isSettingFrame = true
        let targetScreen = hasConnectedPinnedDisplay
            ? resolvedTargetScreen()
            : (preferCurrentScreen ? (panel.screen ?? resolvedTargetScreen()) : resolvedTargetScreen())
        panel.setFrame(frame(for: modeMachine.mode, screen: targetScreen), display: true, animate: animated)
        isSettingFrame = false
    }

    private func pushMode() {
        bridge?.push("companion.mode", payload: WebUIBridge.CompanionModePayload(mode: modeMachine.mode.rawValue))
    }

    // MARK: Docking

    /// The tab can be dragged anywhere; when you let go it snaps back to the
    /// right edge at the height you left it, and remembers that height.
    func windowDidMove(_ notification: Notification) {
        snapDockAfterDrag()
    }

    private func snapDockAfterDrag() {
        cancelDragSnap()
        guard !isSettingFrame, let panel, modeMachine.mode.isTab else { return }
        guard NSEvent.pressedMouseButtons & 1 == 0 else {
            // Still dragging: check again shortly, and snap once the button is
            // released. Cancelled by a newer move, a mode change or close.
            let item = DispatchWorkItem { [weak self] in
                // Runs on the main queue.
                MainActor.assumeIsolated {
                    self?.snapDockAfterDrag()
                }
            }
            dragSnapWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
            return
        }
        let visible = (hasConnectedPinnedDisplay ? resolvedTargetScreen() : (panel.screen ?? resolvedTargetScreen()))?.visibleFrame ?? .zero
        let fraction = WebCompanionModeStateMachine.clampedDockFraction(minY: panel.frame.minY, height: panel.frame.height, visibleFrame: visible)
        AppDefaults.suite.set(fraction, forKey: WebMeetingCompanion.dockYDefaultsKey)
        applyFrame(animated: true, preferCurrentScreen: true)
    }

    private func cancelDragSnap() {
        dragSnapWorkItem?.cancel()
        dragSnapWorkItem = nil
    }

    // MARK: Geometry

    private func savedDockFraction() -> Double {
        AppDefaults.suite.object(forKey: WebMeetingCompanion.dockYDefaultsKey) as? Double
            ?? WebCompanionModeStateMachine.defaultDockFraction
    }

    func frame(for mode: Mode, screen: NSScreen?) -> NSRect {
        let visible = (screen ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return frame(for: mode, visibleFrame: visible, dockFraction: nil)
    }

    /// Computes the window frame in screen coordinates (see
    /// `WebCompanionModeStateMachine.frame`); `nil` uses the remembered height.
    func frame(for mode: Mode, visibleFrame visible: NSRect, dockFraction: Double? = nil) -> NSRect {
        WebCompanionModeStateMachine.frame(for: mode, visibleFrame: visible, dockFraction: dockFraction ?? savedDockFraction())
    }

    private func build(appState: AppState, mode: Mode) {
        let bridge = WebUIBridge(appState: appState, surface: .companion)
        // The page may mount after the first mode push; replay the current
        // mode once it is listening.
        bridge.onReady = { [weak self] in self?.pushMode() }
        let proxy = WeakScriptMessageHandlerProxy(target: bridge)
        let config = WKWebViewConfiguration()
        config.processPool = WebMainWindow.sharedProcessPool
        config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)

        let webView = FirstClickWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = bridge
        bridge.webView = webView

        let targetScreen = IndicatorOverlayWindowSupport.resolveTargetScreen(
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId
        )
        let panel = CompanionPanel(
            contentRect: frame(for: mode, screen: targetScreen),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: Self.panelWindowLevel,
            collectionBehavior: Self.panelCollectionBehavior
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false // the page draws its own shadow and radius
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.delegate = self
        panel.contentView = webView

        WebMainWindow.load(
            view: "companion",
            queryItems: [URLQueryItem(name: "mode", value: mode.rawValue)],
            into: webView
        )

        self.panel = panel
        self.webView = webView
        self.bridge = bridge
        self.messageProxy = proxy
        self.registeredContentController = config.userContentController
        bridge.streamsMeetingLevels = true
    }

    /// The companion floats over your meeting app and Resonant is almost never
    /// the active app. A plain WKWebView spends the first click on making the
    /// panel key, so clicking the tab "did nothing" until you clicked again.
    /// Every click here should act straight away.
    final class FirstClickWebView: ResonantWebView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class CompanionPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
}
