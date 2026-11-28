import AppKit
import WebKit

enum WebMeetingCompanion {
    static let disabledDefaultsKey = "webMeetingCompanionDisabled"
    static let dockYDefaultsKey = "webMeetingCompanionDockY"

    static var isEnabled: Bool {
        guard !AppDefaults.suite.bool(forKey: disabledDefaultsKey) else { return false }
        // Fall back to the SwiftUI companion if the web bundle is missing.
        return WebMainWindow.bundledIndexURL() != nil || WebMainWindow.devServerURL() != nil
    }
}

/// The floating meeting companion in the new design, shaped after Granola's
/// meeting widget: a small tab docked to the right edge of the screen that
/// shows live audio, widens on hover and opens your notes on click; a card at
/// the top right when a meeting is detected. Same React page as the main
/// window (`index.html?view=companion`) in a borderless panel.
///
/// Hidden from screen sharing and screenshots (`sharingType = .none`), like the
/// notch and the SwiftUI companion it replaces.
///
/// Mode changes and panel geometry come from `WebCompanionModeStateMachine`;
/// this class only applies them to the panel.
@MainActor
final class WebMeetingCompanionController: NSObject, NSWindowDelegate {

    typealias Mode = WebCompanionModeStateMachine.Mode

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var bridge: WebUIBridge?
    private var messageProxy: WeakScriptMessageHandlerProxy?
    private weak var appState: AppState?
    private var modeMachine = WebCompanionModeStateMachine()
    private var isSettingFrame = false

    // Set and cleared on the main actor only; the nonisolated `deinit` reads
    // them to cancel a pending snap and unregister the message handler.
    nonisolated(unsafe) private var dragSnapWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?

    var mode: Mode { modeMachine.mode }
    var isVisible: Bool { panel?.isVisible ?? false }

    deinit {
        dragSnapWorkItem?.cancel()
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: registeredContentController)
        }
    }

    func show(
        appState: AppState,
        mode: Mode,
        onClose: @escaping () -> Void,
        onUserExpandedChoice: ((Bool) -> Void)? = nil
    ) {
        self.appState = appState
        if panel == nil { build(appState: appState, mode: mode) }
        bridge?.onCompanionMode = { [weak self] raw in
            guard let self else { return }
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
            }
        }
        cancelDragSnap()
        modeMachine.applyShow(mode: mode)
        applyFrame(animated: false)
        panel?.orderFrontRegardless()
        bridge?.streamsMeetingLevels = true
        // Starts observers the first time; afterwards refreshes the page and
        // re-reads whether a meeting is recording (for the level stream).
        bridge?.setVisible(true)
        pushMode()
    }

    func setMode(_ mode: Mode, animated: Bool = true) {
        cancelDragSnap()
        modeMachine.applySetMode(mode)
        applyFrame(animated: animated)
        pushMode()
    }

    func close() {
        cancelDragSnap()
        // Drop the host's close/expand callbacks while hidden; `show` installs
        // fresh ones.
        bridge?.onCompanionMode = nil
        modeMachine.applyHide()
        bridge?.setVisible(false)
        panel?.orderOut(nil)
    }

    /// Releases the panel, web view and bridge; the next `show` builds fresh ones.
    func tearDown() {
        cancelDragSnap()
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

    /// Mirrors the host's rule for "close": while a meeting is being captured
    /// the companion docks instead of hiding.
    private var isCapturingMeeting: Bool {
        guard let appState else { return false }
        let phase = appState.meetingCompanionState.phase
        return phase == .recording || phase == .starting || appState.meetingRecorderManager?.isRecording == true
    }

    private func applyFrame(animated: Bool) {
        guard let panel else { return }
        isSettingFrame = true
        panel.setFrame(frame(for: modeMachine.mode, screen: panel.screen ?? NSScreen.main), display: true, animate: animated)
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
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let fraction = WebCompanionModeStateMachine.clampedDockFraction(minY: panel.frame.minY, height: panel.frame.height, visibleFrame: visible)
        AppDefaults.suite.set(fraction, forKey: WebMeetingCompanion.dockYDefaultsKey)
        applyFrame(animated: true)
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
        config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)

        let webView = FirstClickWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = bridge
        bridge.webView = webView

        let panel = CompanionPanel(
            contentRect: frame(for: mode, screen: NSScreen.main),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false // the page draws its own shadow and radius
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.delegate = self
        panel.contentView = webView

        let query = "view=companion&mode=\(mode.rawValue)"
        if let dev = WebMainWindow.devServerURL(),
           var components = URLComponents(url: dev, resolvingAgainstBaseURL: false) {
            components.query = query
            if let url = components.url { webView.load(URLRequest(url: url)) }
        } else if let index = WebMainWindow.bundledIndexURL(),
                  var components = URLComponents(url: index, resolvingAgainstBaseURL: false) {
            components.query = query
            if let url = components.url {
                webView.loadFileURL(url, allowingReadAccessTo: index.deletingLastPathComponent())
            }
        }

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
    final class FirstClickWebView: WKWebView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class CompanionPanel: NSPanel {
        override var canBecomeKey: Bool { true } // typing notes
        override var canBecomeMain: Bool { false }
    }
}
