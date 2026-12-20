import AppKit
import os
import WebKit

/// The main window: the React + Base UI interface from `WebUI/`, built to
/// a single `WebUIBundle/index.html` and hosted in a WKWebView.
///
/// Set `RESONANT_WEBUI_DEV_URL=http://localhost:5178` to load the Vite dev server instead.
enum WebMainWindow {
    private static let log = Logger.resonant("WebMainWindow")

    /// The `window.webkit.messageHandlers` name every web surface talks to.
    static let scriptMessageHandlerName = "resonant"
    /// Shared WebKit process pool so all Resonant web surfaces reuse one WebContent backing pool.
    @MainActor static let sharedProcessPool = WKProcessPool()

    static func bundledIndexURL(
        mainBundleResourceURL: URL? = Bundle.main.resourceURL,
        mainBundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL
    ) -> URL? {
        AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: mainBundleResourceURL,
            mainBundleURL: mainBundleURL,
            executableURL: executableURL
        )
    }

    static func devServerURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let raw = environment["RESONANT_WEBUI_DEV_URL"]?.trimmingCharacters(in: .whitespaces),
              let url = URL(string: raw),
              let host = url.host,
              host == "localhost" || host == "127.0.0.1"
        else { return nil }
        return url
    }

    static func url(view: String?, queryItems: [URLQueryItem] = []) -> URL? {
        guard let base = devServerURL() ?? bundledIndexURL() else { return nil }
        return resolvedURL(base: base, view: view, queryItems: queryItems)
    }

    @MainActor
    static func load(view: String? = nil, queryItems: [URLQueryItem] = [], into webView: WKWebView) {
        if let dev = devServerURL(), let url = resolvedURL(base: dev, view: view, queryItems: queryItems) {
            webView.load(URLRequest(url: url))
        } else if let index = bundledIndexURL(), let url = resolvedURL(base: index, view: view, queryItems: queryItems) {
            webView.loadFileURL(url, allowingReadAccessTo: index.deletingLastPathComponent())
        } else {
            let candidates = AppResources.candidateBundleURLs(named: AppResources.appBundleName)
                .map { "\($0.path) [exists=\(FileManager.default.fileExists(atPath: $0.path))]" }
                .joined(separator: ", ")
            let viewLabel = view ?? "main"
            let bundlePath = Bundle.main.bundleURL.path
            log.error("Missing WebUIBundle/index.html for view=\(viewLabel, privacy: .public) mainBundle=\(bundlePath, privacy: .public) candidates=[\(candidates, privacy: .public)]")
            webView.loadHTMLString(
                "<p style='font:13px -apple-system;padding:48px;color:#888'>The web UI bundle is missing. Run <code>npm run build</code> in WebUI/.</p>",
                baseURL: nil
            )
        }
    }

    private static func resolvedURL(base: URL, view: String?, queryItems: [URLQueryItem]) -> URL? {
        var items: [URLQueryItem] = []
        if let view, !view.isEmpty {
            items.append(URLQueryItem(name: "view", value: view))
        }
        items.append(contentsOf: queryItems)
        guard !items.isEmpty else { return base }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.queryItems = items
        return components?.url ?? base
    }

    /// Only the bundled UI (or the exact dev-server origin) may load in our web
    /// views and talk to the bridge. Anything else that ends up in a frame must
    /// not inherit access to meetings, recording controls or sign-in.
    static func isTrustedPage(_ url: URL?, bundledIndex: URL? = bundledIndexURL(), devServer: URL? = devServerURL()) -> Bool {
        guard let url else { return false }
        if url.isFileURL, let index = bundledIndex {
            let root = index.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            return path == index.standardizedFileURL.resolvingSymlinksInPath().path
                || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        if let dev = devServer {
            return url.scheme == dev.scheme && url.host == dev.host && (url.port ?? -1) == (dev.port ?? -1)
        }
        return false
    }
}

@MainActor
final class WebMainWindowController: NSObject, NSWindowDelegate {

    static let windowFrameAutosaveName = "ResonantWebMainWindow"

    private var window: NSWindow?
    private var webView: WKWebView?
    private var bridge: WebUIBridge?
    var hasLiveWebSurfaceForTesting: Bool { webView != nil }
    private var messageProxy: WeakScriptMessageHandlerProxy?
    /// For the nonisolated `deinit`: set and cleared on the main actor only.
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?
    nonisolated(unsafe) private var idleTeardownTask: Task<Void, Never>?

    deinit {
        idleTeardownTask?.cancel()
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: registeredContentController)
        }
    }

    func show(appState: AppState, route: WebNavigationRoute? = nil, activate: Bool = true) {
        cancelIdleTeardown()
        if let window {
            if activate {
                window.makeKeyAndOrderFront(nil)
                NSApp.activate()
            } else {
                window.orderFront(nil)
            }
            // Restarts observers after a close; only refreshes if already open.
            bridge?.setVisible(true)
            if let route {
                bridge?.navigate(to: route)
            }
            return
        }

        let bridge = WebUIBridge(appState: appState, surface: .main)
        if let route {
            bridge.navigate(to: route)
        }
        let proxy = WeakScriptMessageHandlerProxy(target: bridge)

        let config = WKWebViewConfiguration()
        config.processPool = WebMainWindow.sharedProcessPool
        config.userContentController.addUserScript(Self.windowRadiusUserScript())
        config.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)
        #if DEBUG
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        #endif

        let webView = ResonantWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground") // no white flash in dark mode
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.navigationDelegate = bridge
        bridge.webView = webView

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760), // mid-size and centred by default; the layout adapts down to minSize
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Resonant"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        // An empty unified toolbar gives the standard 52pt title bar: traffic
        // lights centred 26pt from the top (x 19…79). The page's title strip is
        // 52px tall so its controls share that centre line. Clicks still reach
        // the web view there (checked with hitTest); dragging goes through
        // window.drag.
        win.toolbar = NSToolbar(identifier: "ResonantWebMain")
        win.toolbarStyle = .unified
        win.titlebarSeparatorStyle = .none
        win.tabbingMode = .disallowed
        win.contentMinSize = CGSize(width: 390, height: 560)
        win.backgroundColor = .windowBackgroundColor
        win.center()
        win.setFrameAutosaveName(Self.windowFrameAutosaveName)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = webView

        WebMainWindow.load(into: webView)

        self.window = win
        self.webView = webView
        self.bridge = bridge
        self.messageProxy = proxy
        self.registeredContentController = config.userContentController

        if activate {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate()
        } else {
            win.orderFront(nil)
        }
        bridge.setVisible(true)
    }

    func miniaturize() {
        window?.miniaturize(nil)
    }

    func close() {
        window?.close()
    }

    /// Releases the window, web view and bridge; the next `show` builds fresh ones.
    func tearDown() {
        cancelIdleTeardown()
        if let registeredContentController {
            registeredContentController.removeScriptMessageHandler(forName: WebMainWindow.scriptMessageHandlerName, contentWorld: .page)
        }
        registeredContentController = nil
        bridge?.tearDown()
        window?.delegate = nil
        window?.close()
        window?.contentView = nil
        window = nil
        webView = nil
        bridge = nil
        messageProxy = nil
    }

    func tearDownIfHidden() {
        // Only tear down an explicitly closed window; minimized or occluded windows
        // may still hold unsaved in-memory editor drafts (e.g. meeting notes).
        guard let window = self.window, !window.isVisible, !window.isMiniaturized else { return }
        tearDown()
    }

    private func scheduleIdleTeardown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled, let self else { return }
            guard let window = self.window, !window.isVisible, !window.isMiniaturized else { return }
            self.tearDown()
        }
    }

    private func cancelIdleTeardown() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        bridge?.setVisible(false, cancelAuxiliaryCapture: true)
        scheduleIdleTeardown()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        bridge?.setVisible(false, cancelAuxiliaryCapture: false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        cancelIdleTeardown()
        let visible = window?.occlusionState.contains(.visible) ?? true
        bridge?.setVisible(visible, cancelAuxiliaryCapture: false)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === self.window else { return }
        let visible = win.isVisible && !win.isMiniaturized && win.occlusionState.contains(.visible)
        bridge?.setVisible(visible, cancelAuxiliaryCapture: false)
        if visible {
            cancelIdleTeardown()
            bridge?.refreshIfMissedPushWhileHidden()
        } else if !win.isVisible && !win.isMiniaturized {
            scheduleIdleTeardown()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard window?.isVisible == true, window?.occlusionState.contains(.visible) == true else { return }
        bridge?.refreshIfMissedPushWhileHidden()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateWindowCornerRadius(0)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        updateWindowCornerRadius(Self.windowCornerRadiusPx)
    }

    // MARK: Window chrome

    static var windowCornerRadiusPx: Int {
        if #available(macOS 26.0, *) {
            return 26
        }
        return 10
    }

    static func windowRadiusScriptSource(radiusPx: Int) -> String {
        "document.documentElement.style.setProperty('--win-radius', '\(radiusPx)px');"
    }

    /// Injects `--win-radius` before the page paints so floating surfaces and
    /// bottom-corner cards match the native macOS window border concentrically.
    static func windowRadiusUserScript() -> WKUserScript {
        WKUserScript(
            source: windowRadiusScriptSource(radiusPx: windowCornerRadiusPx),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    private func updateWindowCornerRadius(_ radiusPx: Int) {
        webView?.evaluateJavaScript(Self.windowRadiusScriptSource(radiusPx: radiusPx))
    }
}
