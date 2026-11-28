import AppKit
import Foundation

/// What the checkout flow needs from the app: `AppState` in the app, a stub
/// in tests.
@MainActor
protocol BillingCheckoutHost: AnyObject {
    var authManager: AuthManager { get }
    var convexClient: ConvexClient { get }
    var subscriptionAccess: any SubscriptionAccessing { get }
    var billingAnalytics: any BillingAnalyticsCapturing { get }
    func refreshPremiumFeatureAccess()
    func initiateLogin(source: String)
}

/// Where checkout events go: `AnalyticsManager` in the app.
@MainActor
protocol BillingAnalyticsCapturing: AnyObject {
    func captureBillingEvent(_ event: String, properties: [String: Any])
    /// Attribution carried into the checkout URL.
    func marketingAttributionQueryItems() -> [URLQueryItem]
}

/// The checkout window: `BillingCheckoutWindowController` in the app, a
/// recorder in tests (so they never put up AppKit UI).
@MainActor
protocol BillingCheckoutPresenting: AnyObject {
    var isPresented: Bool { get }
    /// Called when the user closes the window themselves (not for `dismiss()`).
    var onClose: (@MainActor () -> Void)? { get set }
    func present(model: BillingCheckoutViewModel, actions: BillingCheckoutWindowActions)
    func showBrowserOpened(model: BillingCheckoutViewModel)
    func showOffer(model: BillingCheckoutViewModel)
    func showSyncing(model: BillingCheckoutViewModel)
    func showSuccess(model: BillingCheckoutViewModel)
    func showPending(model: BillingCheckoutViewModel)
    func dismiss()
    /// Brings the app to the front for a checkout step.
    func activateApp()
}

extension AnalyticsManager: BillingAnalyticsCapturing {
    func captureBillingEvent(_ event: String, properties: [String: Any]) {
        capture(event, properties: properties)
    }
}

extension AppState: BillingCheckoutHost {
    var billingAnalytics: any BillingAnalyticsCapturing { analyticsManager }
}

extension BillingCheckoutWindowController: BillingCheckoutPresenting {
    func activateApp() {
        NSApp.activate()
    }
}
