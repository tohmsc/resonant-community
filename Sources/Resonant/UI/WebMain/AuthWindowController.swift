import AppKit

@MainActor
final class AuthWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private weak var appState: AppState?
    private var webSignIn: WebSignInView?

    private func makeContent(appState: AppState) -> NSView {
        let view = webSignIn ?? WebSignInView(appState: appState)
        webSignIn = view
        view.reload()
        return view.webView
    }

    func show(appState: AppState) {
        self.appState = appState
        if let window {
            window.contentView = makeContent(appState: appState)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            webSignIn?.setVisible(true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 600),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sign in to Resonant"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = makeContent(appState: appState)

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        webSignIn?.setVisible(true)
    }

    func dismiss() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let appState, !appState.authManager.isLoggedIn {
            appState.analyticsManager.capture("auth_abandoned")
            NotificationCenter.default.post(name: .authWindowClosedWhileUnauthenticated, object: nil)
        }
        webSignIn?.setVisible(false)
        webSignIn?.tearDown()
        webSignIn = nil
        window?.delegate = nil
        window?.contentView = nil
        window = nil
    }
}

extension Notification.Name {
    static let authWindowClosedWhileUnauthenticated = Notification.Name("authWindowClosedWhileUnauthenticated")
}

extension Error {
    var userFacingAuthMessage: String {
        let message = localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "Sign-in failed. Please try again." : message
    }
}
