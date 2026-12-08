import AppKit
import Defaults
import WebKit

/// Hosts the WebUI Onboarding flow (`index.html?view=onboarding`).
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private var webView: WKWebView?
    private var bridge: WebUIBridge?
    private var messageProxy: WeakScriptMessageHandlerProxy?
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?

    var isPresented: Bool { window != nil }

    deinit {
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: registeredContentController)
        }
    }

    func show(appState: AppState, initialStep: OnboardingStep = .welcome) {
        let startStep = Self.resolveStartStep(appState: appState, requested: initialStep)
        let analyticsContext = OnboardingAnalytics.SessionContext.resolve(
            onboardingCompleted: appState.settingsManager.onboardingCompleted,
            hadStarted: Defaults[.onboardingHasStarted],
            initialStep: startStep.analyticsKey
        )
        Defaults[.onboardingHasStarted] = true

        if let window, let webView, let bridge {
            bridge.configureOnboarding(
                appState: appState,
                initialStep: startStep,
                analyticsContext: analyticsContext
            )
            WebMainWindow.load(view: "onboarding", into: webView)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            bridge.setVisible(true)
            return
        }

        let bridge = WebUIBridge(appState: appState, surface: .onboarding)
        bridge.configureOnboarding(
            appState: appState,
            initialStep: startStep,
            analyticsContext: analyticsContext
        )
        let proxy = WeakScriptMessageHandlerProxy(target: bridge)

        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WebMainWindowController.windowRadiusUserScript())
        config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)
        #if DEBUG
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        #endif

        let webView = ResonantWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.navigationDelegate = bridge
        bridge.webView = webView

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Welcome to Resonant"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.tabbingMode = .disallowed
        win.isMovableByWindowBackground = true
        win.backgroundColor = .windowBackgroundColor
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = webView

        WebMainWindow.load(view: "onboarding", into: webView)

        self.window = win
        self.webView = webView
        self.bridge = bridge
        self.messageProxy = proxy
        self.registeredContentController = config.userContentController

        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        bridge.setVisible(true)
    }

    func dismiss() {
        let closingWindow = window
        closingWindow?.delegate = nil
        tearDownBridge()
        closingWindow?.contentView = nil
        closingWindow?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let obj = notification.object as? NSWindow, obj !== window { return }
        bridge?.notifyOnboardingAbandonedIfNeeded()
        tearDownBridge()
        window?.delegate = nil
        window?.contentView = nil
        window = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let obj = notification.object as? NSWindow, obj !== window { return }
        guard window?.isVisible == true, window?.occlusionState.contains(.visible) == true else { return }
        bridge?.refreshIfMissedPushWhileHidden()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let obj = notification.object as? NSWindow, obj !== window { return }
        guard window?.isVisible == true, window?.occlusionState.contains(.visible) == true else { return }
        bridge?.refreshIfMissedPushWhileHidden()
    }

    private func tearDownBridge() {
        if let registeredContentController {
            registeredContentController.removeScriptMessageHandler(forName: WebMainWindow.scriptMessageHandlerName, contentWorld: .page)
        }
        registeredContentController = nil
        bridge?.tearDown()
        bridge = nil
        webView = nil
        messageProxy = nil
        window = nil
    }

    /// First-run flows resume from the last step the user reached, so closing
    /// the window never means starting over. Explicit step requests (deep links)
    /// and post-completion reopens always start where asked.
    private static func resolveStartStep(
        appState: AppState,
        requested: OnboardingStep
    ) -> OnboardingStep {
        guard requested == .welcome,
              !appState.settingsManager.onboardingCompleted,
              let resumed = OnboardingStep(analyticsKey: Defaults[.onboardingResumeStep]),
              resumed != .welcome
        else {
            return requested
        }
        return resumed
    }
}
