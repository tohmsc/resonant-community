import Foundation
import WebKit

/// Registered with `WKUserContentController` in place of the real handler.
///
/// The content controller keeps a strong reference to every message handler,
/// and the web view keeps the content controller, so registering a
/// `WebUIBridge` directly ties the bridge (and everything it captures) to the
/// web view's lifetime. The proxy holds the bridge weakly instead. Once the
/// bridge is gone, every request is still answered with an error: WebKit
/// requires each `replyHandler` to be called exactly once.
@MainActor
final class WeakScriptMessageHandlerProxy: NSObject, WKScriptMessageHandlerWithReply {

    static let unavailableMessage = "Bridge unavailable"

    private weak var target: (any WKScriptMessageHandlerWithReply)?

    init(target: any WKScriptMessageHandlerWithReply) {
        self.target = target
        super.init()
    }

    /// Whether the real handler is still alive.
    var hasTarget: Bool { target != nil }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let target else {
            replyHandler(nil, Self.unavailableMessage)
            return
        }
        target.userContentController(userContentController, didReceive: message, replyHandler: replyHandler)
    }
}

/// Carries a value the compiler can't prove `Sendable` across a hop to the
/// main actor. Only used for main-thread-affine objects that are touched on
/// the main actor at the other end.
struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Cleanup that web hosts run from `deinit`, which is nonisolated. Each helper
/// does the work inline when already on the main thread (the usual case) and
/// otherwise hops to the main actor, so no main-actor state is touched from
/// another thread.
enum WebHostTeardown {

    static func removeScriptMessageHandler(named name: String, from controller: WKUserContentController) {
        let box = UncheckedSendableBox(controller)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                box.value.removeScriptMessageHandler(forName: name, contentWorld: .page)
            }
        } else {
            Task { @MainActor in
                box.value.removeScriptMessageHandler(forName: name, contentWorld: .page)
            }
        }
    }

    /// Timers must be invalidated on the run loop thread they were scheduled
    /// on; ours are all on the main run loop.
    static func invalidate(_ timers: [Timer]) {
        guard !timers.isEmpty else { return }
        if Thread.isMainThread {
            timers.forEach { $0.invalidate() }
        } else {
            let box = UncheckedSendableBox(timers)
            DispatchQueue.main.async {
                box.value.forEach { $0.invalidate() }
            }
        }
    }
}
