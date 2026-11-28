import Foundation

@MainActor
struct BillingCheckoutAnalytics {
    func capturePaywallViewed(
        analyticsManager: any BillingAnalyticsCapturing,
        source: BillingPaywallSource,
        tier: String,
        hasUsedTrial: Bool
    ) {
        analyticsManager.captureBillingEvent("paywall_viewed", properties: [
            "source": source.rawValue,
            "tier": tier,
            "has_used_trial": hasUsedTrial
        ])
    }

    func captureCheckoutStarted(
        analyticsManager: any BillingAnalyticsCapturing,
        plan: BillingCheckoutPlan,
        source: BillingPaywallSource
    ) {
        analyticsManager.captureBillingEvent("checkout_started", properties: [
            "billing_interval": plan.rawValue,
            "source": source.rawValue,
            "return_to_app": true
        ])
    }

    func captureCheckoutOpenFailed(
        analyticsManager: any BillingAnalyticsCapturing,
        plan: BillingCheckoutPlan,
        source: BillingPaywallSource,
        reason: String
    ) {
        analyticsManager.captureBillingEvent("checkout_open_failed", properties: [
            "plan": plan.rawValue,
            "source": source.rawValue,
            "reason": reason
        ])
    }

    func captureCheckoutReturned(
        analyticsManager: any BillingAnalyticsCapturing,
        path: String,
        checkoutID: String?
    ) {
        var properties: [String: Any] = ["path": path]
        if let checkoutID {
            properties["checkout_id"] = checkoutID
        }
        analyticsManager.captureBillingEvent("checkout_returned_to_app", properties: properties)
    }

    func captureSubscriptionSyncSucceeded(
        analyticsManager: any BillingAnalyticsCapturing,
        checkoutID: String?,
        attempt: Int,
        tier: String
    ) {
        var properties: [String: Any] = [
            "attempt": attempt,
            "tier": tier
        ]
        if let checkoutID {
            properties["checkout_id"] = checkoutID
        }
        analyticsManager.captureBillingEvent("subscription_sync_succeeded", properties: properties)
    }

    func captureSubscriptionSyncTimeout(
        analyticsManager: any BillingAnalyticsCapturing,
        checkoutID: String?
    ) {
        var properties: [String: Any] = [:]
        if let checkoutID {
            properties["checkout_id"] = checkoutID
        }
        analyticsManager.captureBillingEvent("subscription_sync_timeout", properties: properties)
    }
}
