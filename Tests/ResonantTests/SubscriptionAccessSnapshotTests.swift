import XCTest
@testable import Resonant

final class SubscriptionAccessSnapshotTests: XCTestCase {
    func testTrialEntitlementDrivesTrialPresentation() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .trial(daysRemaining: 2),
            dailyFreeUses: .unavailable
        )

        XCTAssertTrue(snapshot.hasUnlimitedAccess)
        XCTAssertEqual(snapshot.planCardTitle, "Free Trial")
        XCTAssertEqual(snapshot.planCardSubtitle, "2 days left")
        XCTAssertEqual(snapshot.heroStatusLabel, "Trial active")
        XCTAssertEqual(snapshot.upgradePopover.ctaLabel, "Upgrade to Pro")
        XCTAssertEqual(snapshot.upgradePopover.trialBadgeDays, 2)
        XCTAssertEqual(snapshot.homeAnnouncement.ctaLabel, "Upgrade")
    }

    func testFreeUserWhoHasUsedTrialGetsSubscriptionCopy() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .free(hasUsedTrial: true),
            dailyFreeUses: DailyFreeUseAllowance(limit: 3, remaining: 1)
        )

        XCTAssertFalse(snapshot.hasUnlimitedAccess)
        XCTAssertTrue(snapshot.hasDailyFreeAccess)
        XCTAssertEqual(snapshot.sidebarUpgradePillLabel, "Upgrade")
        XCTAssertEqual(snapshot.proCTA.buttonLabel, "Subscribe to Pro")
        XCTAssertTrue(snapshot.proCTA.message.contains("1 / 3 left today"))
        XCTAssertEqual(snapshot.billingPaywall.primaryActionLabel, "Subscribe to Pro")
        XCTAssertEqual(snapshot.billingPaywall.primaryAction, .checkout)
        XCTAssertEqual(
            snapshot.premiumFeatureBlockedMessage(for: .dailyLimitReached(limit: 3)),
            "You've used all 3 free Pro uses for today. Subscribe for unlimited access."
        )
    }

    func testFreeUserWhoHasNotUsedTrialGetsTrialCopy() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .free(hasUsedTrial: false),
            dailyFreeUses: DailyFreeUseAllowance(limit: 3, remaining: 3)
        )

        XCTAssertEqual(snapshot.sidebarUpgradePillLabel, "Try free")
        XCTAssertEqual(snapshot.upgradePopover.headline, "Try Resonant Pro free for 7 days")
        XCTAssertEqual(snapshot.upgradePopover.subhead, "No card required")
        XCTAssertEqual(snapshot.proCTA.buttonLabel, "Start Free Trial")
        XCTAssertEqual(snapshot.billingPaywall.primaryActionLabel, "Start free 7-day trial")
        XCTAssertEqual(snapshot.billingPaywall.primaryAction, .startTrial)
        XCTAssertFalse(snapshot.billingPaywall.showsPlanPicker)
        XCTAssertTrue(snapshot.billingPaywall.footerMessage.contains("No card required"))
        XCTAssertEqual(snapshot.billingPaywallCheckoutFallback.primaryAction, .checkout)
        XCTAssertTrue(snapshot.billingPaywallCheckoutFallback.footerMessage.contains("Card required"))
        XCTAssertEqual(
            snapshot.premiumFeatureBlockedMessage(for: .dailyLimitReached(limit: 3)),
            "You've used all 3 free Pro uses for today. Start a free trial for unlimited access."
        )
    }

    func testEntitlementNormalizesBackendSubscriptionTier() {
        XCTAssertEqual(
            SubscriptionEntitlement(
                subscriptionTier: "trial",
                hasCloudAccess: true,
                hasUsedTrial: false,
                trialDaysRemaining: 1
            ),
            .trial(daysRemaining: 1)
        )

        XCTAssertEqual(
            SubscriptionEntitlement(
                subscriptionTier: "free",
                hasCloudAccess: false,
                hasUsedTrial: true,
                trialDaysRemaining: nil
            ),
            .free(hasUsedTrial: true)
        )
    }
}
