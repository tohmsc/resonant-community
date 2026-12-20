import AppKit
import WebKit

/// Hosts the web sign-in screen (`index.html?view=auth`) for AuthWindowController.
@MainActor
final class WebSignInView {
    let webView: WKWebView
    private let bridge: WebUIBridge
    private let messageProxy: WeakScriptMessageHandlerProxy
    /// For the nonisolated `deinit`: set on the main actor in `init`, cleared by `tearDown()`.
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?

    init(appState: AppState) {
        let bridge = WebUIBridge(appState: appState, surface: .auth)
        let proxy = WeakScriptMessageHandlerProxy(target: bridge)
        let config = WKWebViewConfiguration()
        config.processPool = WebMainWindow.sharedProcessPool
        config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)
        let webView = ResonantWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = bridge
        bridge.webView = webView

        self.bridge = bridge
        self.messageProxy = proxy
        self.webView = webView
        self.registeredContentController = config.userContentController
    }

    deinit {
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: registeredContentController)
        }
    }

    /// The sign-in window was shown or closed. While shown, closing the window
    /// mid-attempt cancels the attempt.
    func setVisible(_ visible: Bool) {
        bridge.setVisible(visible)
    }

    /// Ends the bridge for good (cancels any attempt) and unregisters it.
    func tearDown() {
        if let registeredContentController {
            registeredContentController.removeScriptMessageHandler(forName: WebMainWindow.scriptMessageHandlerName, contentWorld: .page)
        }
        registeredContentController = nil
        bridge.tearDown()
    }

    /// Start fresh each time the window opens (no half-typed code from last time).
    func reload() {
        WebMainWindow.load(view: "auth", into: webView)
    }
}
