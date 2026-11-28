import Foundation

enum SubscriptionEntitlement: Equatable {
    case free(hasUsedTrial: Bool)
    case trial(daysRemaining: Int?)
    case pro

    init(
        subscriptionTier: String,
        hasCloudAccess: Bool,
        hasUsedTrial: Bool,
        trialDaysRemaining: Int?
    ) {
        switch subscriptionTier {
        case "pro":
            self = .pro
        case "trial":
            self = .trial(daysRemaining: trialDaysRemaining)
        default:
            self = hasCloudAccess
                ? .pro
                : .free(hasUsedTrial: hasUsedTrial)
        }
    }

    var isPro: Bool {
        if case .pro = self { return true }
        return false
    }

    var isTrial: Bool {
        if case .trial = self { return true }
        return false
    }

    var hasUnlimitedAccess: Bool {
        switch self {
        case .trial, .pro: true
        case .free: false
        }
    }

    var hasUsedTrial: Bool {
        switch self {
        case .free(let hasUsedTrial): hasUsedTrial
        case .trial, .pro: true
        }
    }

    var trialDaysRemaining: Int? {
        if case .trial(let daysRemaining) = self {
            return daysRemaining
        }
        return nil
    }

    var rawTier: String {
        switch self {
        case .free: "free"
        case .trial: "trial"
        case .pro: "pro"
        }
    }

    var planLabel: String {
        switch self {
        case .free: "Free"
        case .trial: "Trial"
        case .pro: "Pro"
        }
    }
}

struct DailyFreeUseAllowance: Equatable {
    let limit: Int
    let remaining: Int

    static let unavailable = DailyFreeUseAllowance(limit: 0, remaining: 0)

    var isAvailable: Bool {
        limit > 0
    }

    var remainingText: String {
        "\(remaining.formatted()) / \(limit.formatted()) left today"
    }
}

struct SubscriptionUpgradePopoverPresentation: Equatable {
    let headline: String
    let subhead: String?
    let ctaLabel: String
    let trialBadgeDays: Int?
}

struct SubscriptionAnnouncementPresentation: Equatable {
    let title: String
    let message: String
    let ctaLabel: String
}

struct SubscriptionCallToActionPresentation: Equatable {
    let message: String
    let buttonLabel: String
}

enum BillingPaywallPrimaryAction: Equatable {
    case startTrial
    case checkout
}

struct BillingPaywallPresentation: Equatable {
    let primaryActionLabel: String
    let headerMessage: String
    let footerMessage: String
    let primaryAction: BillingPaywallPrimaryAction

    var showsPlanPicker: Bool {
        primaryAction == .checkout
    }
}

struct BillingSuccessPresentation: Equatable {
    let title: String
    let message: String
}

struct SubscriptionAccessSnapshot: Equatable {
    let isLoggedIn: Bool
    let entitlement: SubscriptionEntitlement
    let dailyFreeUses: DailyFreeUseAllowance

    var hasUnlimitedAccess: Bool {
        entitlement.hasUnlimitedAccess
    }

    var hasDailyFreeAccess: Bool {
        dailyFreeUses.isAvailable
    }

    var isFeatureAvailable: Bool {
        hasUnlimitedAccess || hasDailyFreeAccess
    }

    var hasUsedTrial: Bool {
        entitlement.hasUsedTrial
    }

    var planCardTitle: String {
        switch entitlement {
        case .pro: "Pro"
        case .trial: "Free Trial"
        case .free: "Free Plan"
        }
    }

    var planCardSubtitle: String {
        switch entitlement {
        case .pro:
            "Thanks for supporting us"
        case .trial(let daysRemaining):
            if let daysRemaining, daysRemaining > 0 {
                daysRemaining == 1 ? "1 day left" : "\(daysRemaining) days left"
            } else {
                "Trial active"
            }
        case .free:
            "Unlock Pro"
        }
    }

    var sidebarUpgradePillLabel: String {
        switch entitlement {
        case .trial:
            "Upgrade"
        case .free(let hasUsedTrial):
            hasUsedTrial ? "Upgrade" : "Try free"
        case .pro:
            "Pro"
        }
    }

    var heroStatusLabel: String? {
        switch entitlement {
        case .trial: "Trial active"
        case .pro: "Active"
        case .free: nil
        }
    }

    var upgradePopover: SubscriptionUpgradePopoverPresentation {
        switch entitlement {
        case .trial(let daysRemaining):
            let subhead = daysRemaining == 1 ? "1 day left — upgrade to keep Pro features" : nil
            let badgeDays = (daysRemaining ?? 0) > 1 ? daysRemaining : nil
            return SubscriptionUpgradePopoverPresentation(
                headline: "You're on a free trial of Resonant Pro",
                subhead: subhead,
                ctaLabel: "Upgrade to Pro",
                trialBadgeDays: badgeDays
            )
        case .free(let hasUsedTrial):
            return SubscriptionUpgradePopoverPresentation(
                headline: hasUsedTrial ? "Unlock Resonant Pro" : "Try Resonant Pro free for 7 days",
                subhead: hasUsedTrial ? nil : "No card required",
                ctaLabel: hasUsedTrial ? "Upgrade to Pro" : "Start free 7-day trial",
                trialBadgeDays: nil
            )
        case .pro:
            return SubscriptionUpgradePopoverPresentation(
                headline: "You're on Resonant Pro",
                subhead: nil,
                ctaLabel: "Manage billing",
                trialBadgeDays: nil
            )
        }
    }

    var homeAnnouncement: SubscriptionAnnouncementPresentation {
        switch entitlement {
        case .trial(let daysRemaining):
            let message: String
            if let daysRemaining, daysRemaining > 0 {
                message = daysRemaining == 1
                    ? "Upgrade today to keep unlimited cleanup, summaries, and sharing when your trial ends."
                    : "Upgrade before your trial ends to keep unlimited cleanup, summaries, and sharing."
            } else {
                message = "Upgrade to keep unlimited cleanup, summaries, and sharing as the beta keeps improving."
            }
            return SubscriptionAnnouncementPresentation(
                title: "Beta access is on",
                message: message,
                ctaLabel: "Upgrade"
            )
        case .free(let hasUsedTrial):
            return SubscriptionAnnouncementPresentation(
                title: "Resonant is in beta",
                message: hasUsedTrial
                    ? "Subscribe to keep unlimited cleanup, summaries, and sharing while beta feedback shapes what ships next."
                    : "Start a free Pro trial for unlimited cleanup, summaries, and sharing while we keep tightening the app.",
                ctaLabel: hasUsedTrial ? "Subscribe" : "Start free"
            )
        case .pro:
            return SubscriptionAnnouncementPresentation(
                title: "Resonant Pro",
                message: "Unlimited cleanup, summaries, and sharing are active.",
                ctaLabel: "Manage"
            )
        }
    }

    var proCTA: SubscriptionCallToActionPresentation {
        let usageText = dailyFreeUses.remainingText
        if hasUsedTrial {
            return SubscriptionCallToActionPresentation(
                message: "You have \(usageText). Subscribe to keep cloud cleanup, rewriting, summaries, and more without a daily cap.",
                buttonLabel: "Subscribe to Pro"
            )
        }

        return SubscriptionCallToActionPresentation(
            message: "You have \(usageText). Start a free trial for unlimited cleanup, rewriting, summaries, and sharing.",
            buttonLabel: "Start Free Trial"
        )
    }

    var billingPaywall: BillingPaywallPresentation {
        if hasUsedTrial {
            return BillingPaywallPresentation(
                primaryActionLabel: "Subscribe to Pro",
                headerMessage: "Upgrade for unlimited polished emails, selection transforms, summaries, and Pro workflows.",
                footerMessage: "Secure checkout is handled by Polar in your browser. Apple Pay and cards are shown there when available.",
                primaryAction: .checkout
            )
        }

        return BillingPaywallPresentation(
            primaryActionLabel: "Start free 7-day trial",
            headerMessage: "Try polished emails, selection transforms, summaries, and Pro workflows free for 7 days.",
            footerMessage: "No card required. Your trial starts instantly, right here in the app.",
            primaryAction: .startTrial
        )
    }

    /// Shown when in-app trial activation fails — falls back to the browser
    /// checkout so the user always has a working path to Pro.
    var billingPaywallCheckoutFallback: BillingPaywallPresentation {
        BillingPaywallPresentation(
            primaryActionLabel: "Start 7-day Pro trial",
            headerMessage: "Try polished emails, selection transforms, summaries, and Pro workflows free for 7 days.",
            footerMessage: "Card required. Secure checkout is handled by Polar, and you will not be charged until the trial ends.",
            primaryAction: .checkout
        )
    }

    var billingSuccess: BillingSuccessPresentation {
        switch entitlement {
        case .trial(let daysRemaining):
            let message: String
            if let daysRemaining, daysRemaining > 0 {
                message = "You have \(daysRemaining) day\(daysRemaining == 1 ? "" : "s") to try the full Pro workflow."
            } else {
                message = "The full Pro workflow is ready to try."
            }
            return BillingSuccessPresentation(
                title: "Your Pro trial is live",
                message: message
            )
        case .pro:
            return BillingSuccessPresentation(
                title: "You're signed in with Resonant Pro",
                message: "Your unlimited Pro features are active on this Mac."
            )
        case .free:
            return BillingSuccessPresentation(
                title: "You're signed in",
                message: "Your Resonant account is ready."
            )
        }
    }

    func premiumFeatureBlockedMessage(for reason: PremiumFeatureBlockReason) -> String {
        switch reason {
        case .signInRequired:
            "Sign in to unlock \(PremiumFeatureAccessManager.signedInDailyLimit) free Pro uses per day."
        case .dailyLimitReached(let limit):
            hasUsedTrial
                ? "You've used all \(limit) free Pro uses for today. Subscribe for unlimited access."
                : "You've used all \(limit) free Pro uses for today. Start a free trial for unlimited access."
        }
    }
}

enum SubscriptionTrialCopy {
    static let signedOutProTitle = "Get Pro. New users get a 7-day trial."
    static let onboardingSignInFootnote = "7 days free, no card required. Sign in to link the trial to your account."
    static let accountTrialFooter = "New users get a free 7-day Pro trial with unlimited cleanup, rewriting, summaries, and sharing. No card required."
}

@MainActor
protocol SubscriptionAccessing: AnyObject {
    var snapshot: SubscriptionAccessSnapshot { get }

    func refresh()
    func decision(for feature: ProFeature) -> PremiumFeatureAccessDecision
    @discardableResult
    func recordSuccessfulUse(feature: ProFeature, source: String) -> Int?
}

@MainActor
final class SubscriptionAccessModule: SubscriptionAccessing {
    private let authManager: AuthManager
    private let convexClient: ConvexClient
    private let premiumFeatureAccessManager: PremiumFeatureAccessManager
    private let analyticsManager: AnalyticsManager

    init(
        authManager: AuthManager,
        convexClient: ConvexClient,
        premiumFeatureAccessManager: PremiumFeatureAccessManager,
        analyticsManager: AnalyticsManager
    ) {
        self.authManager = authManager
        self.convexClient = convexClient
        self.premiumFeatureAccessManager = premiumFeatureAccessManager
        self.analyticsManager = analyticsManager
    }

    var snapshot: SubscriptionAccessSnapshot {
        SubscriptionAccessSnapshot(
            isLoggedIn: authManager.isLoggedIn,
            entitlement: SubscriptionEntitlement(
                subscriptionTier: convexClient.subscriptionTier,
                hasCloudAccess: convexClient.hasCloudAccess,
                hasUsedTrial: convexClient.hasUsedTrial,
                trialDaysRemaining: convexClient.trialDaysRemaining
            ),
            dailyFreeUses: DailyFreeUseAllowance(
                limit: premiumFeatureAccessManager.dailyLimit,
                remaining: premiumFeatureAccessManager.remainingUses
            )
        )
    }

    func refresh() {
        premiumFeatureAccessManager.refresh(authManager: authManager, convexClient: convexClient)
    }

    func decision(for feature: ProFeature) -> PremiumFeatureAccessDecision {
        refresh()
        return premiumFeatureAccessManager.decision()
    }

    @discardableResult
    func recordSuccessfulUse(feature: ProFeature, source: String) -> Int? {
        refresh()
        guard let remainingUses = premiumFeatureAccessManager.recordSuccessfulUse() else {
            return nil
        }

        analyticsManager.capture("premium_free_use_consumed", properties: [
            "daily_limit": premiumFeatureAccessManager.dailyLimit,
            "feature": feature.id,
            "remaining_uses": remainingUses,
            "source": source
        ])
        return remainingUses
    }
}
