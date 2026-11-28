import Defaults
import Foundation
import Observation

private extension Defaults.Keys {
    static let premiumFeatureUsageDate = Key<String?>("premiumFeatureUsageDate", default: nil, suite: AppDefaults.suite)
    static let premiumFeatureUsageUserID = Key<String?>("premiumFeatureUsageUserID", default: nil, suite: AppDefaults.suite)
    static let premiumFeatureUsageCount = Key<Int>("premiumFeatureUsageCount", default: 0, suite: AppDefaults.suite)
}

enum PremiumFeatureBlockReason: Equatable {
    case signInRequired
    case dailyLimitReached(limit: Int)

    var analyticsValue: String {
        switch self {
        case .signInRequired:
            "sign_in_required"
        case .dailyLimitReached:
            "daily_limit_reached"
        }
    }
}

enum PremiumFeatureAccessDecision: Equatable {
    case unlimited
    case freeUseAvailable(remaining: Int)
    case blocked(PremiumFeatureBlockReason)

    var allowsCloudRequest: Bool {
        switch self {
        case .unlimited, .freeUseAvailable:
            true
        case .blocked:
            false
        }
    }

    var consumesDailyUseOnSuccess: Bool {
        switch self {
        case .freeUseAvailable:
            true
        case .unlimited, .blocked:
            false
        }
    }
}

@MainActor
@Observable
final class PremiumFeatureAccessManager {
    nonisolated static let signedInDailyLimit = 3

    private(set) var usageDateKey = Defaults[.premiumFeatureUsageDate]
    private(set) var usageUserID = Defaults[.premiumFeatureUsageUserID]
    private(set) var usageCount = Defaults[.premiumFeatureUsageCount]
    private(set) var isLoggedIn = false
    private(set) var hasCloudToken = false
    private(set) var hasUnlimitedAccess = false
    private(set) var subscriptionTier = "free"

    var dailyLimit: Int {
        guard isEligibleForDailyUses else { return 0 }
        return Self.signedInDailyLimit
    }

    var remainingUses: Int {
        guard !hasUnlimitedAccess else { return Int.max }
        return max(0, dailyLimit - usageCount)
    }

    var isEligibleForDailyUses: Bool {
        isLoggedIn && hasCloudToken && !hasUnlimitedAccess && subscriptionTier == "free"
    }

    var remainingUsesText: String {
        guard dailyLimit > 0 else { return "0 / 0" }
        return "\(remainingUses.formatted()) / \(dailyLimit.formatted())"
    }

    func refresh(authManager: AuthManager, convexClient: ConvexClient, now: Date = Date()) {
        isLoggedIn = authManager.isLoggedIn
        hasCloudToken = normalized(authManager.cloudAuthToken) != nil
        hasUnlimitedAccess = convexClient.hasCloudAccess
        subscriptionTier = convexClient.subscriptionTier

        let todayKey = CloudUsageDay.key(for: now)
        let currentUserID = normalized(authManager.userId)
        let needsReset = usageDateKey != todayKey || usageUserID != currentUserID

        if needsReset {
            usageDateKey = todayKey
            usageUserID = currentUserID
            usageCount = 0
            persist()
        }
    }

    func decision() -> PremiumFeatureAccessDecision {
        if hasUnlimitedAccess {
            return .unlimited
        }

        guard isLoggedIn, hasCloudToken else {
            return .blocked(.signInRequired)
        }

        let limit = dailyLimit
        guard limit > 0 else {
            return .blocked(.signInRequired)
        }

        guard usageCount < limit else {
            return .blocked(.dailyLimitReached(limit: limit))
        }

        return .freeUseAvailable(remaining: max(0, limit - usageCount))
    }

    @discardableResult
    func recordSuccessfulUse() -> Int? {
        guard isEligibleForDailyUses else { return nil }
        usageCount += 1
        persist()
        return remainingUses
    }

    private func persist() {
        Defaults[.premiumFeatureUsageDate] = usageDateKey
        Defaults[.premiumFeatureUsageUserID] = usageUserID
        Defaults[.premiumFeatureUsageCount] = usageCount
    }

    private func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
