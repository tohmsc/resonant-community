import Foundation

enum BillingCheckoutPlan: String, CaseIterable, Identifiable {
    case yearly
    case monthly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .yearly: "Yearly"
        case .monthly: "Monthly"
        }
    }

    var priceText: String {
        switch self {
        case .yearly: "$8/mo"
        case .monthly: "$11/mo"
        }
    }

    var detailText: String {
        switch self {
        case .yearly: "$96 billed yearly"
        case .monthly: "Billed monthly"
        }
    }

    var badgeText: String? {
        switch self {
        case .yearly: "Save 27%"
        case .monthly: nil
        }
    }
}

enum BillingPaywallSource: String, Identifiable {
    case sidebarPlanCard = "sidebar_plan_card"
    case proTab = "pro_tab"
    case accountTab = "account_tab"
    case homeBetaBar = "home_beta_bar"
    case enjoymentPrompt = "enjoyment_prompt"
    case onboarding = "onboarding"
    case premiumLimit = "premium_limit"

    var id: String { rawValue }
}

enum BillingCheckoutViewMode: Equatable {
    case offer(source: BillingPaywallSource)
    case browserOpened
    case activatingTrial
    case syncing(checkoutID: String?)
    case success
    case pending(checkoutID: String?)
}

struct BillingCheckoutViewModel: Equatable {
    let mode: BillingCheckoutViewMode
    let isLoggedIn: Bool
    let paywall: BillingPaywallPresentation
    let success: BillingSuccessPresentation
}

enum BillingCheckoutPostSignInAction: Equatable {
    case startTrial
    case showSuccess
    case showOffer

    static func resolve(for snapshot: SubscriptionAccessSnapshot) -> BillingCheckoutPostSignInAction {
        guard snapshot.isLoggedIn else {
            return .showOffer
        }

        if snapshot.hasUnlimitedAccess {
            return .showSuccess
        }

        // A signed-in user who has never trialed gets the trial immediately —
        // no offer screen, no card, no browser round-trip.
        if !snapshot.hasUsedTrial {
            return .startTrial
        }

        return .showOffer
    }
}

struct BillingCheckoutWindowActions {
    let startCheckout: @MainActor (BillingCheckoutPlan, BillingPaywallSource) -> Bool
    let startTrial: @MainActor (BillingPaywallSource) async -> Void
    let checkAgain: @MainActor (String?) async -> Void
    let signIn: @MainActor (BillingPaywallSource) -> Void
    let openBillingPage: @MainActor () -> Void
    let dismiss: @MainActor () -> Void
}
