import AppKit
import Foundation
import WebKit

private final class WeakBillingMessageHandler: NSObject, WKScriptMessageHandler {
    private let onMessage: @MainActor (WKScriptMessage) -> Void

    init(onMessage: @escaping @MainActor (WKScriptMessage) -> Void) {
        self.onMessage = onMessage
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        Task { @MainActor in
            self.onMessage(message)
        }
    }
}

@MainActor
final class BillingCheckoutWindowController: NSObject, NSWindowDelegate {

    private static let handlerName = "resonantBilling"

    private var window: NSWindow?
    private var webView: WKWebView?
    private var messageHandler: WeakBillingMessageHandler?
    nonisolated(unsafe) private var registeredContentController: WKUserContentController?
    private var actions: BillingCheckoutWindowActions?
    private var latestModel: BillingCheckoutViewModel?

    /// Called when the user closes the window (close button, Cmd-W); not
    /// for `dismiss()`, whose caller already knows.
    var onClose: (@MainActor () -> Void)?

    override init() {
        super.init()
    }

    deinit {
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: Self.handlerName, from: registeredContentController)
        }
    }

    /// The window on screen, if any.
    var presentedWindow: NSWindow? { window }

    func present(model: BillingCheckoutViewModel, actions: BillingCheckoutWindowActions) {
        self.actions = actions
        show(model: model)
    }

    func showBrowserOpened(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showOffer(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showSyncing(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showSuccess(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showPending(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func dismiss() {
        guard let window else { return }
        // Closed by the app: detach first so it never reports as a user close.
        window.delegate = nil
        self.window = nil
        cleanUpWebHost(closing: window)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, (notification.object as? NSWindow) === window else { return }
        window.delegate = nil
        self.window = nil
        cleanUpWebHost(closing: nil)
        onClose?()
    }

    var isPresented: Bool {
        window?.isVisible == true
    }

    private func cleanUpWebHost(closing windowToClose: NSWindow?) {
        if let registeredContentController {
            WebHostTeardown.removeScriptMessageHandler(named: Self.handlerName, from: registeredContentController)
        }
        registeredContentController = nil
        messageHandler = nil
        webView = nil
        windowToClose?.contentView = nil
        windowToClose?.close()
    }

    private func show(model: BillingCheckoutViewModel) {
        guard actions != nil else { return }
        latestModel = model

        if let window {
            pushModel(model)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let handler = WeakBillingMessageHandler { [weak self] message in
            self?.handleScriptMessage(message)
        }
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WebMainWindowController.windowRadiusUserScript())
        if let initialJSON = serializedStateJSON(from: model) {
            let initScript = WKUserScript(
                source: "window.__resonantBillingInitialState = \(initialJSON);",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(initScript)
        }
        config.userContentController.add(handler, name: Self.handlerName)
        #if DEBUG
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        #endif

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Resonant Pro"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.backgroundColor = .windowBackgroundColor
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.delegate = self

        WebMainWindow.load(view: "billing", into: webView)

        self.window = window
        self.webView = webView
        self.messageHandler = handler
        self.registeredContentController = config.userContentController

        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func handleScriptMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, WebMainWindow.isTrustedPage(message.frameInfo.request.url) else {
            return
        }
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else {
            return
        }
        let plan = (body["planId"] as? String).flatMap(BillingCheckoutPlan.init(rawValue:)) ?? .yearly
        let explicitCheckoutID = body["checkoutId"] as? String

        switch action {
        case "ready":
            if let latestModel {
                pushModel(latestModel)
            }
        case "startTrial":
            guard let actions else { return }
            let source = activeOfferSource ?? .proTab
            Task { @MainActor in
                await actions.startTrial(source)
            }
        case "startCheckout":
            guard let actions else { return }
            let source = activeOfferSource ?? .proTab
            _ = actions.startCheckout(plan, source)
        case "signIn":
            guard let actions else { return }
            actions.signIn(activeOfferSource ?? .proTab)
        case "checkAgain":
            guard let actions else { return }
            let checkoutID = explicitCheckoutID ?? activeCheckoutID
            Task { @MainActor in
                await actions.checkAgain(checkoutID)
            }
        case "openBillingPage":
            actions?.openBillingPage()
        case "dismiss":
            actions?.dismiss()
        default:
            break
        }
    }

    private var activeOfferSource: BillingPaywallSource? {
        guard case .offer(let source) = latestModel?.mode else { return nil }
        return source
    }

    private var activeCheckoutID: String? {
        switch latestModel?.mode {
        case .syncing(let id), .pending(let id):
            return id
        default:
            return nil
        }
    }

    private func pushModel(_ model: BillingCheckoutViewModel) {
        guard let webView, let json = serializedStateJSON(from: model) else { return }
        webView.evaluateJavaScript("window.__resonantBilling?.(\(json));")
    }

    private func serializedStateJSON(from model: BillingCheckoutViewModel) -> String? {
        struct PlanDTO: Encodable {
            let id: String
            let title: String
            let priceText: String
            let detailText: String
            let badgeText: String?
        }
        struct PaywallDTO: Encodable {
            let primaryAction: String
            let primaryActionLabel: String
            let headerMessage: String
            let footerMessage: String
        }
        struct SuccessDTO: Encodable {
            let title: String
            let message: String
        }
        struct StateDTO: Encodable {
            let mode: String
            let source: String?
            let checkoutId: String?
            let isLoggedIn: Bool
            let paywall: PaywallDTO
            let success: SuccessDTO
            let plans: [PlanDTO]
        }

        let modeString: String
        var source: String? = nil
        var checkoutId: String? = nil
        switch model.mode {
        case .offer(let s):
            modeString = "offer"
            source = s.rawValue
        case .browserOpened:
            modeString = "browserOpened"
        case .activatingTrial:
            modeString = "activatingTrial"
        case .syncing(let id):
            modeString = "syncing"
            checkoutId = id
        case .success:
            modeString = "success"
        case .pending(let id):
            modeString = "pending"
            checkoutId = id
        }

        let primaryAction: String = switch model.paywall.primaryAction {
        case .startTrial: "startTrial"
        case .checkout: "checkout"
        }

        let dto = StateDTO(
            mode: modeString,
            source: source,
            checkoutId: checkoutId,
            isLoggedIn: model.isLoggedIn,
            paywall: PaywallDTO(
                primaryAction: primaryAction,
                primaryActionLabel: model.paywall.primaryActionLabel,
                headerMessage: model.paywall.headerMessage,
                footerMessage: model.paywall.footerMessage
            ),
            success: SuccessDTO(
                title: model.success.title,
                message: model.success.message
            ),
            plans: BillingCheckoutPlan.allCases.map {
                PlanDTO(
                    id: $0.rawValue,
                    title: $0.title,
                    priceText: $0.priceText,
                    detailText: $0.detailText,
                    badgeText: $0.badgeText
                )
            }
        )
        guard let data = try? JSONEncoder().encode(dto) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
