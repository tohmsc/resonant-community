import XCTest
@testable import Resonant

final class BillingCheckoutPostSignInTests: XCTestCase {
    func testSignedInProShowsSuccess() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .pro,
            dailyFreeUses: .unavailable
        )

        XCTAssertEqual(BillingCheckoutPostSignInAction.resolve(for: snapshot), .showSuccess)
    }

    func testSignedInTrialShowsSuccess() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .trial(daysRemaining: 7),
            dailyFreeUses: .unavailable
        )

        XCTAssertEqual(BillingCheckoutPostSignInAction.resolve(for: snapshot), .showSuccess)
    }

    func testSignedInFreeUserWhoHasNotUsedTrialStartsTrial() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .free(hasUsedTrial: false),
            dailyFreeUses: DailyFreeUseAllowance(limit: 3, remaining: 3)
        )

        XCTAssertEqual(BillingCheckoutPostSignInAction.resolve(for: snapshot), .startTrial)
    }

    func testSignedOutUserShowsOffer() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: false,
            entitlement: .free(hasUsedTrial: false),
            dailyFreeUses: .unavailable
        )

        XCTAssertEqual(BillingCheckoutPostSignInAction.resolve(for: snapshot), .showOffer)
    }

    func testSignedInFreeUserWhoUsedTrialReturnsToOffer() {
        let snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .free(hasUsedTrial: true),
            dailyFreeUses: DailyFreeUseAllowance(limit: 3, remaining: 3)
        )

        XCTAssertEqual(BillingCheckoutPostSignInAction.resolve(for: snapshot), .showOffer)
    }
}
