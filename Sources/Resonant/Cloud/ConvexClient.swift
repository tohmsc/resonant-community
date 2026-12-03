import Foundation
import Observation
import Defaults

struct ReferralInvite: Equatable {
    let code: String
    let url: URL
    let referralCount: Int
    let maxReferrals: Int
    let proConversionCount: Int
    let proRewardDaysPerConversion: Int
    let proBonusUntil: Date?
}

private extension Defaults.Keys {
    static let cachedSubscriptionUserID = Key<String?>("cachedSubscriptionUserID", default: nil, suite: AppDefaults.suite)
    static let cachedSubscriptionTier = Key<String>("cachedSubscriptionTier", default: "free", suite: AppDefaults.suite)
    static let cachedSubscriptionHasCloudAccess = Key<Bool>("cachedSubscriptionHasCloudAccess", default: false, suite: AppDefaults.suite)
    static let cachedSubscriptionIsTrial = Key<Bool>("cachedSubscriptionIsTrial", default: false, suite: AppDefaults.suite)
    static let cachedSubscriptionHasUsedTrial = Key<Bool>("cachedSubscriptionHasUsedTrial", default: false, suite: AppDefaults.suite)
    static let cachedSubscriptionTrialDaysRemaining = Key<Int?>("cachedSubscriptionTrialDaysRemaining", default: nil, suite: AppDefaults.suite)
    static let cachedSubscriptionWeeklyUsageCount = Key<Int>("cachedSubscriptionWeeklyUsageCount", default: 0, suite: AppDefaults.suite)
    static let cachedSubscriptionWeeklyUsageLimit = Key<Int>("cachedSubscriptionWeeklyUsageLimit", default: 5_000, suite: AppDefaults.suite)
    static let cachedSubscriptionWeeklyWordCount = Key<Int>("cachedSubscriptionWeeklyWordCount", default: 0, suite: AppDefaults.suite)
    static let cachedSubscriptionLastSyncedAt = Key<Date?>("cachedSubscriptionLastSyncedAt", default: nil, suite: AppDefaults.suite)
}

/// Convex HTTP client for account state and Groq-backed cloud processing.
///
/// This file owns the transport layer (request/decode/auth retry), the
/// instrumented cloud-text attempt runner, subscription/quota state, and
/// status caching. Domain endpoints live in the ConvexClient+<Domain> files:
/// Dictation, SelectionTransform, Journal, Meetings, WorkspaceSync.
@MainActor
@Observable
final class ConvexClient {
    enum CloudTextModelRoute: String, Sendable {
        case meetingSummary = "meeting_summary"
        case selectionTransformAdvanced = "selection_transform_advanced"
    }

    var subscriptionTier = "free"
    var weeklyUsageCount = 0
    var weeklyUsageLimit = 5_000
    var weeklyWordCount = 0
    var hasCloudAccess = false
    var isTrial = false
    var hasUsedTrial = false
    var trialDaysRemaining: Int?
    var lastStatusSyncError: String?
    var lastSuccessfulStatusSyncAt: Date?
    var isOverQuota: Bool { weeklyUsageCount >= weeklyUsageLimit }
    var quotaWordsUsed: Int { weeklyWordCount }
    var quotaWordsLimit: Int { weeklyUsageLimit }

    let authManager: AuthManager
    let settings = SettingsManager.shared
    let baseURL = AppRuntime.appEnvironment.convexCloudURL()
    private var statusUserID: String?

    /// Local day on which the server last reported DAILY_LIMIT_REACHED for
    /// free usage. Lets `canPerformCloudRequest` short-circuit further
    /// free-tier calls without a network round-trip until the day rolls over.
    private var dailyLimitReachedDayKey: String?

    // Shared session across all Convex requests so TLS/HTTP connections get
    // reused instead of being re-handshaked per call. Per-request timeouts
    // are set via URLRequest.timeoutInterval rather than per-session config.
    let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Tests answer requests here instead of the network.
    @ObservationIgnored var performRequestOverride: (@MainActor (URLRequest) async throws -> (Data, HTTPURLResponse))?
    /// Tests switch workspace cloud sync on here; `nil` follows the build.
    @ObservationIgnored var workspaceCloudSyncEnabledOverride: Bool?

    init(authManager: AuthManager) {
        self.authManager = authManager
    }

    /// Whether `sessionID` (captured when some work started) is still the
    /// signed-in session. `nil` (no session then) only matches no session now.
    private func isCurrentSession(_ sessionID: UUID?) -> Bool {
        authManager.activeSessionID == sessionID
    }

    // MARK: - Status

    /// Fetches the signed-in user's plan and usage. The sync belongs to the
    /// session that was current when it started: if that session is signed
    /// out or replaced meanwhile, it stops without touching status, errors
    /// or the newer session.
    func syncStatus() async {
        guard let userID = resolvedUserID else {
            clearInMemoryStatus()
            return
        }
        let requestSessionID = authManager.activeSessionID

        // Attempt a token refresh if no bearer token is available.
        // Subscription status is now guarded server-side, so we need a valid
        // Convex bearer token before fetching quota or usage state.
        if resolvedCloudBearerToken == nil, requestSessionID != nil {
            let outcome = await authManager.refreshSessionOutcome(forSessionID: requestSessionID)
            switch outcome {
            case .superseded:
                return
            case .transientFailure:
                guard isCurrentSession(requestSessionID) else { return }
                if !restoreCachedStatusIfAvailable(for: userID), statusUserID != userID {
                    clearInMemoryStatus(for: userID)
                }
                lastStatusSyncError = Self.transientRefreshErrorMessage
                return
            case .refreshed, .failed:
                break
            }
        }

        if !restoreCachedStatusIfAvailable(for: userID), statusUserID != userID {
            clearInMemoryStatus(for: userID)
        }

        do {
            let limits: QuotaLimits = try await request(
                type: .query,
                path: "usage:getQuotaLimits",
                args: ["userId": userID],
                authorizationMode: .requiredConvexBearer,
                expectedSessionID: requestSessionID
            )

            // Fetch usage stats separately — a failure here must not block subscription
            // status from being applied. If getUsage fails, preserve the last known counts.
            let usage: UsageResponse
            do {
                guard resolvedCloudBearerToken != nil else {
                    throw ConvexError.sessionExpired("No auth token for usage fetch")
                }
                usage = try await request(
                    type: .query,
                    path: "usage:getUsage",
                    args: ["userId": userID],
                    authorizationMode: .requiredConvexBearer,
                    expectedSessionID: requestSessionID
                )
            } catch {
                print("[ConvexClient] Usage sync failed (non-critical): \(error)")
                usage = UsageResponse(
                    dictationCount: weeklyUsageCount,
                    wordCount: weeklyWordCount,
                    limit: weeklyUsageLimit
                )
            }

            // Never apply one user's plan to another.
            guard isCurrentSession(requestSessionID), resolvedUserID == userID else { return }
            applyStatus(limits: limits, usage: usage, userID: userID)
        } catch is CancellationError {
            // The session changed under the sync; the new one syncs itself.
            return
        } catch ConvexError.sessionExpired {
            // Only for this sync's own session: still current, or just signed
            // out by its failed refresh. Never for a session started since.
            guard let requestSessionID,
                  authManager.activeSessionID == requestSessionID || authManager.activeSessionID == nil
            else { return }
            // Session expired and refresh failed. Don't wipe the cached subscription
            // tier — the user is still a subscriber. Surface the sign-in prompt
            // without clearing status so the UI doesn't flash to "free".
            lastStatusSyncError = "Session expired. Sign in again to continue."
            authManager.logoutIfCurrentSession(id: requestSessionID, sessionExpiredMessage: "Your session expired. Sign in again.")
        } catch {
            guard isCurrentSession(requestSessionID) else { return }
            lastStatusSyncError = error.localizedDescription
            SentryManager.shared.cloudProcessingError(path: "usage:syncStatus", error: error)
            print("[ConvexClient] Status sync failed: \(error)")
        }
    }

    /// Starts the card-free trial for the signed-in account and syncs its
    /// status. Throws `CancellationError` if that account is signed out or
    /// replaced before the trial and its status sync are done, so the caller
    /// never reports a result for the account that is current now.
    func startTrial() async throws {
        guard let userID = resolvedUserID, let sessionID = authManager.activeSessionID else {
            throw ConvexError.sessionExpired("Sign in before starting a trial.")
        }

        let _: TrialStartResult = try await request(
            type: .mutation,
            path: "trials:startTrial",
            args: ["userId": userID],
            authorizationMode: .requiredConvexBearer,
            expectedSessionID: sessionID
        )

        // The trial started for this account; a newer one syncs itself.
        guard authManager.activeSessionID == sessionID else { throw CancellationError() }
        await syncStatus()
        // `syncStatus` absorbs a switch during its fetch; the status it would
        // have applied was this account's, not the current one's.
        guard authManager.activeSessionID == sessionID else { throw CancellationError() }
    }

    /// - Parameter expectedSessionID: the account the dictation was recorded
    ///   under; if another (or none) is signed in, nothing is recorded.
    func recordDictationUsage(wordCount: Int, expectedSessionID: UUID? = nil) async {
        if let expectedSessionID, authManager.activeSessionID != expectedSessionID { return }
        guard let userID = resolvedUserID else { return }
        let requestSessionID = expectedSessionID ?? authManager.activeSessionID

        if resolvedCloudBearerToken == nil {
            _ = await authManager.refreshSessionOutcome(forSessionID: requestSessionID)
        }

        guard isCurrentSession(requestSessionID), resolvedCloudBearerToken != nil else { return }

        do {
            let _: UsageRecordResult = try await request(
                type: .mutation,
                path: "usage:recordDictation",
                args: [
                    "userId": userID,
                    "wordCount": max(0, wordCount),
                ],
                authorizationMode: .requiredConvexBearer,
                expectedSessionID: requestSessionID
            )

            // Counted for the user it was recorded for, not a newer one.
            guard isCurrentSession(requestSessionID), resolvedUserID == userID else { return }
            weeklyUsageCount += 1
            weeklyWordCount += max(0, wordCount)
            persistCachedStatus(for: userID)
        } catch is CancellationError {
            return
        } catch ConvexError.sessionExpired {
            guard isCurrentSession(requestSessionID) || authManager.activeSessionID == nil else { return }
            lastStatusSyncError = "Session expired. Sign in again to sync usage."
        } catch {
            SentryManager.shared.cloudProcessingError(path: "usage:recordDictation", error: error)
            print("[ConvexClient] Dictation usage record failed: \(error)")
        }
    }

    /// The signed-in account's referral invite (created if missing).
    /// - Parameter expectedSessionID: the session it is for; `nil` means the
    ///   one signed in now. Throws `CancellationError` if that session ends
    ///   before the invite is ready, so it never shows under another account.
    func fetchReferralInvite(expectedSessionID: UUID? = nil) async throws -> ReferralInvite {
        guard let requestSessionID = expectedSessionID ?? authManager.activeSessionID else {
            throw ConvexError.sessionExpired("Sign in again.")
        }
        guard authManager.activeSessionID == requestSessionID else { throw CancellationError() }
        if resolvedCloudBearerToken == nil {
            let outcome = await authManager.refreshSessionOutcome(forSessionID: requestSessionID)
            if outcome == .superseded || authManager.activeSessionID != requestSessionID {
                throw CancellationError()
            }
            if outcome == .transientFailure {
                throw ConvexError.httpError(Self.transientRefreshErrorMessage)
            }
        }

        // All three calls for one account.
        var stats: ReferralStatsResponse? = try await request(
            type: .query,
            path: "referrals:getReferralStats",
            args: [:],
            authorizationMode: .requiredConvexBearer,
            expectedSessionID: requestSessionID
        )

        if stats?.referralCode?.trimmedNilIfEmpty == nil {
            let _: ConvexEmptyResponse? = try await request(
                type: .mutation,
                path: "referrals:ensureReferralCode",
                args: [:],
                authorizationMode: .requiredConvexBearer,
                expectedSessionID: requestSessionID
            )
            stats = try await request(
                type: .query,
                path: "referrals:getReferralStats",
                args: [:],
                authorizationMode: .requiredConvexBearer,
                expectedSessionID: requestSessionID
            )
        }

        guard let stats,
              let code = stats.referralCode?.trimmedNilIfEmpty,
              let url = Self.referralInviteURL(code: code) else {
            throw ConvexError.serverError("Could not create an invite link.")
        }

        return ReferralInvite(
            code: code,
            url: url,
            referralCount: stats.referralCount,
            maxReferrals: stats.maxReferrals,
            proConversionCount: stats.proConversionCount,
            proRewardDaysPerConversion: stats.proRewardDaysPerConversion,
            proBonusUntil: stats.proBonusUntil.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
    }

    // MARK: - Quota gating

    /// Whether the server has reported the free daily limit as exhausted for
    /// the current local day.
    var isDailyFreeUsageExhausted: Bool {
        dailyLimitReachedDayKey == CloudUsageDay.key()
    }

    func noteDailyLimitReached() {
        dailyLimitReachedDayKey = CloudUsageDay.key()
    }

    func canPerformCloudRequest(allowFreeUsage: Bool) -> Bool {
        guard resolvedCloudBearerToken != nil else { return false }
        if hasCloudAccess { return true }
        guard allowFreeUsage else { return false }
        // Don't burn a network round-trip when the server already told us
        // today's free quota is gone.
        return !isDailyFreeUsageExhausted
    }

    // MARK: - Cloud text attempt runner

    /// Runs one cloud-text action with Sentry start/end breadcrumbs and
    /// daily-limit tracking. All cloud text endpoints (cleanup, repair,
    /// transform, memo, meeting summary) go through here.
    /// - Parameter expectedSessionID: the session a multi-step operation
    ///   belongs to; the attempt throws `CancellationError` if it has ended.
    func runCloudTextAttempt(_ attempt: CloudTextAttempt, expectedSessionID: UUID? = nil) async throws -> CloudTextResponse {
        let label = attempt.resolvedSentryLabel
        let startedAt = Date()
        SentryManager.shared.cloudProcessingStart(path: label)
        do {
            let response: CloudTextResponse = try await request(
                type: .action,
                path: attempt.path,
                args: attempt.args,
                authorizationMode: .requiredConvexBearer,
                timeoutMs: attempt.timeoutMs,
                expectedSessionID: expectedSessionID
            )
            SentryManager.shared.cloudProcessingEnd(
                path: label,
                durationMs: response.durationMs ?? Self.millisecondsSince(startedAt)
            )
            return response
        } catch {
            if CloudErrorClassifier.isDailyLimit(String(describing: error)) {
                noteDailyLimitReached()
            }
            throw error
        }
    }

    nonisolated static func millisecondsSince(_ date: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(date) * 1000))
    }

    // MARK: - Request helpers

    /// Sends one Convex request, refreshing the session once on an auth
    /// failure. The request belongs to the session it was issued for
    /// (`expectedSessionID`, or whichever is current when it starts): if that
    /// session is signed out or replaced before the request is done, it
    /// throws `CancellationError` and never refreshes, retries with, or
    /// expires a newer session.
    func request<T: Decodable>(
        type: RequestType,
        path: String,
        args: [String: Any],
        authorizationMode: AuthorizationMode = .requiredConvexBearer,
        timeoutMs: Int? = nil,
        expectedSessionID: UUID? = nil
    ) async throws -> T {
        if let expectedSessionID, authManager.activeSessionID != expectedSessionID {
            // Issued for a session that is already gone: don't send its
            // request with a newer session's token.
            throw CancellationError()
        }
        let issuingSessionID = expectedSessionID ?? authManager.activeSessionID
        let requestBody = try JSONSerialization.data(withJSONObject: [
            "path": path,
            "args": args
        ])

        let bearerToken: String?
        switch authorizationMode {
        case .none:
            bearerToken = nil
        case .requiredConvexBearer:
            guard let token = resolvedCloudBearerToken else {
                throw ConvexError.sessionExpired("Cloud access requires signing in again.")
            }
            bearerToken = token
        }
        let initialResponse = try await performRequest(
            type: type,
            requestBody: requestBody,
            bearerToken: bearerToken,
            timeoutMs: timeoutMs,
            authorizationMode: authorizationMode,
            issuingSessionID: issuingSessionID
        )

        if case .requiredConvexBearer = authorizationMode {
            // The session changed while the request was out: whatever came
            // back (even a 200) belongs to the old account. Don't decode it,
            // and never refresh or expire the newer session for it.
            try verifyIssuingSessionStillCurrent(issuingSessionID)

            switch Self.authorizationFailureDisposition(
                statusCode: initialResponse.response.statusCode,
                responseBody: initialResponse.data
            ) {
            case .sessionExpired:
                guard let issuingSessionID else {
                    // No session to refresh.
                    throw ConvexError.sessionExpired("Your session expired. Sign in again.")
                }
                switch await authManager.refreshSessionOutcome(forSessionID: issuingSessionID) {
                case .superseded:
                    throw CancellationError()
                case .transientFailure:
                    // Session is still valid; refresh failed because of a transient
                    // network/server issue. Do not report sessionExpired (which logs out).
                    throw ConvexError.httpError(Self.transientRefreshErrorMessage)
                case .failed:
                    // Propagate to caller — syncStatus preserves cached tier, cloud
                    // processing calls will handle logout only where appropriate.
                    throw ConvexError.sessionExpired("Your session expired. Sign in again.")
                case .refreshed:
                    break
                }
                guard authManager.activeSessionID == issuingSessionID,
                      let refreshedBearerToken = resolvedCloudBearerToken else {
                    throw CancellationError()
                }

                let retryResponse = try await performRequest(
                    type: type,
                    requestBody: requestBody,
                    bearerToken: refreshedBearerToken,
                    timeoutMs: timeoutMs,
                    authorizationMode: authorizationMode,
                    issuingSessionID: issuingSessionID
                )
                try verifyIssuingSessionStillCurrent(issuingSessionID)

                switch Self.authorizationFailureDisposition(
                    statusCode: retryResponse.response.statusCode,
                    responseBody: retryResponse.data
                ) {
                case .sessionExpired:
                    // Refresh just succeeded and minted a brand-new refresh token that has
                    // never been rejected. Treat a single post-refresh 401/auth error as
                    // transient so callers like `syncStatus()` do not wipe the freshly
                    // rotated session; if the session truly died, the next refresh returns
                    // `.missingTokens` and signs out definitively.
                    throw ConvexError.httpError(Self.transientRefreshErrorMessage)
                case .none:
                    return try decodeResponse(data: retryResponse.data, response: retryResponse.response)
                }
            case .none:
                break
            }
        }

        return try decodeResponse(data: initialResponse.data, response: initialResponse.response)
    }

    /// Throws `CancellationError` if the session a request was issued for has
    /// been signed out or replaced since. A request issued with no session
    /// has nothing to lose.
    private func verifyIssuingSessionStillCurrent(_ issuingSessionID: UUID?) throws {
        guard let issuingSessionID else { return }
        guard authManager.activeSessionID == issuingSessionID else { throw CancellationError() }
    }

    /// Sends one attempt of a request. A transport error (a timeout, a lost
    /// connection) that arrives after the issuing session ended belongs to
    /// the old account: it becomes `CancellationError`, so it never reaches
    /// the newer session's UI or Sentry.
    private func performRequest(
        type: RequestType,
        requestBody: Data,
        bearerToken: String?,
        timeoutMs: Int?,
        authorizationMode: AuthorizationMode,
        issuingSessionID: UUID?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        do {
            return try await performRequest(
                type: type,
                requestBody: requestBody,
                bearerToken: bearerToken,
                timeoutMs: timeoutMs
            )
        } catch {
            if case .requiredConvexBearer = authorizationMode {
                try verifyIssuingSessionStillCurrent(issuingSessionID)
            }
            throw error
        }
    }

    private func performRequest(
        type: RequestType,
        requestBody: Data,
        bearerToken: String?,
        timeoutMs: Int?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: baseURL.appending(path: "api/\(type.rawValue)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if let timeoutMs {
            request.timeoutInterval = TimeInterval(timeoutMs) / 1000
        }
        request.httpBody = requestBody

        let data: Data
        let response: URLResponse
        if let performRequestOverride {
            let answer = try await performRequestOverride(request)
            data = answer.0
            response = answer.1
        } else {
            let answer = try await session.data(for: request)
            data = answer.0
            response = answer.1
        }

        guard let http = response as? HTTPURLResponse else {
            throw ConvexError.httpError("Invalid Convex response")
        }

        return (data, http)
    }

    private func decodeResponse<T: Decodable>(
        data: Data,
        response: HTTPURLResponse
    ) throws -> T {
        guard (200...299).contains(response.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "Unknown Convex error"
            throw ConvexError.httpError(message)
        }

        let json = try JSONSerialization.jsonObject(with: data)
        if let dictionary = json as? [String: Any],
           dictionary["status"] as? String == "error" {
            throw ConvexError.serverError(dictionary["errorMessage"] as? String ?? "Unknown Convex error")
        }

        let value = (json as? [String: Any])?["value"] ?? json
        let encoded = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        return try JSONDecoder().decode(T.self, from: encoded)
    }

    nonisolated static func convexBearerToken(from rawToken: String?) -> String? {
        guard let token = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }

        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else {
            return nil
        }

        return token
    }

    nonisolated static func shouldInvalidateSession(statusCode: Int, responseBody: Data) -> Bool {
        authorizationFailureDisposition(statusCode: statusCode, responseBody: responseBody) == .sessionExpired
    }

    private nonisolated static func authorizationFailureDisposition(
        statusCode: Int,
        responseBody: Data
    ) -> AuthorizationFailureDisposition {
        let details = authFailureDetails(from: responseBody)

        // Convex returns HTTP 200 with error payload for auth failures (e.g. expired token,
        // OIDC verification failure) so we must check the body content regardless of status code.
        if details.contains(where: { detail in
            detail.contains("authentication required")
                || detail.contains("authenticated account not found")
                || detail.contains("oidc")
                || detail.contains("could not verify")
        }) {
            return .sessionExpired
        }

        guard [400, 401, 403].contains(statusCode) else { return .none }

        if details.contains(where: { detail in
            detail.contains("token expired")
                || detail.contains("jwt expired")
                || detail.contains("expired token")
        }) {
            return .sessionExpired
        }

        if details.contains(where: { detail in
            detail.contains("invalidauthheader")
                || detail.contains("could not parse jwt")
                || (detail.contains("jwt") && detail.contains("invalid"))
        }) {
            return .sessionExpired
        }

        if statusCode == 401,
           details.contains(where: { detail in
               detail.contains("unauthorized")
                   || detail.contains("authentication")
                   || detail.contains("sign in")
           }) {
            return .sessionExpired
        }

        return .none
    }

    static let transientRefreshErrorMessage = "Could not refresh session right now. Please try again."

    /// The locally-stored Convex user ID, obtained from the auth callback URL at sign-in.
    var resolvedUserID: String? {
        authManager.userId?.trimmedNilIfEmpty
    }

    var resolvedCloudBearerToken: String? {
        Self.convexBearerToken(from: authManager.cloudAuthToken)
    }

    private nonisolated static func referralInviteURL(code: String) -> URL? {
        var components = URLComponents(string: "https://www.onresonant.com/")
        components?.queryItems = [URLQueryItem(name: "ref", value: code)]
        return components?.url
    }

    private func applyStatus(limits: QuotaLimits, usage: UsageResponse, userID: String) {
        isTrial = limits.isTrial
        hasUsedTrial = limits.hasUsedTrial == true || limits.isTrial
        trialDaysRemaining = limits.isTrial ? limits.trialDaysRemaining : nil
        hasCloudAccess = limits.isSubscribed || limits.isTrial
        if limits.isSubscribed {
            subscriptionTier = "pro"
        } else if limits.isTrial {
            subscriptionTier = "trial"
        } else {
            subscriptionTier = "free"
        }
        weeklyUsageCount = usage.dictationCount
        weeklyUsageLimit = usage.limit
        weeklyWordCount = usage.wordCount
        lastStatusSyncError = nil
        lastSuccessfulStatusSyncAt = Date()
        statusUserID = userID

        if hasCloudAccess && !settings.cloudProcessingEnabled {
            settings.cloudProcessingEnabled = true
        }

        persistCachedStatus(for: userID)
    }

    /// Applies the last persisted entitlements without touching the network.
    func restoreCachedStatusForLaunch(fallbackUserID: String? = nil) {
        guard let userID = resolvedUserID ?? fallbackUserID?.trimmedNilIfEmpty else {
            clearInMemoryStatus()
            return
        }
        if !restoreCachedStatusIfAvailable(for: userID), statusUserID != userID {
            clearInMemoryStatus(for: userID)
        }
    }

    @discardableResult
    private func restoreCachedStatusIfAvailable(for userID: String) -> Bool {
        guard Defaults[.cachedSubscriptionUserID] == userID else { return false }

        subscriptionTier = Defaults[.cachedSubscriptionTier]
        hasCloudAccess = Defaults[.cachedSubscriptionHasCloudAccess]
        isTrial = Defaults[.cachedSubscriptionIsTrial]
        hasUsedTrial = Defaults[.cachedSubscriptionHasUsedTrial]
        trialDaysRemaining = Defaults[.cachedSubscriptionTrialDaysRemaining]
        weeklyUsageCount = Defaults[.cachedSubscriptionWeeklyUsageCount]
        weeklyUsageLimit = Defaults[.cachedSubscriptionWeeklyUsageLimit]
        weeklyWordCount = Defaults[.cachedSubscriptionWeeklyWordCount]
        lastSuccessfulStatusSyncAt = Defaults[.cachedSubscriptionLastSyncedAt]
        statusUserID = userID
        return true
    }

    private func persistCachedStatus(for userID: String) {
        Defaults[.cachedSubscriptionUserID] = userID
        Defaults[.cachedSubscriptionTier] = subscriptionTier
        Defaults[.cachedSubscriptionHasCloudAccess] = hasCloudAccess
        Defaults[.cachedSubscriptionIsTrial] = isTrial
        Defaults[.cachedSubscriptionHasUsedTrial] = hasUsedTrial
        Defaults[.cachedSubscriptionTrialDaysRemaining] = trialDaysRemaining
        Defaults[.cachedSubscriptionWeeklyUsageCount] = weeklyUsageCount
        Defaults[.cachedSubscriptionWeeklyUsageLimit] = weeklyUsageLimit
        Defaults[.cachedSubscriptionWeeklyWordCount] = weeklyWordCount
        Defaults[.cachedSubscriptionLastSyncedAt] = lastSuccessfulStatusSyncAt
    }

    private func clearInMemoryStatus(for userID: String? = nil) {
        subscriptionTier = "free"
        weeklyUsageCount = 0
        weeklyUsageLimit = 5_000
        weeklyWordCount = 0
        hasCloudAccess = false
        isTrial = false
        hasUsedTrial = false
        trialDaysRemaining = nil
        lastStatusSyncError = nil
        lastSuccessfulStatusSyncAt = nil
        statusUserID = userID
    }

    private nonisolated static func authFailureDetails(from responseBody: Data) -> [String] {
        guard !responseBody.isEmpty else { return [] }

        var details: [String] = []
        if let responseText = String(data: responseBody, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !responseText.isEmpty {
            details.append(responseText.lowercased())
        }

        if let json = try? JSONSerialization.jsonObject(with: responseBody) as? [String: Any] {
            for key in ["code", "message", "error", "errorMessage"] {
                if let value = json[key] as? String {
                    details.append(value.lowercased())
                }
            }
        }

        return details
    }

    // MARK: - Shared args + analytics property builders

    func cloudContextArgs(
        userID: String,
        windowTitle: String,
        dictionaryTerms: [String],
        appKey: String,
        recentTexts: [String],
        styleHint: String? = nil
    ) -> [String: Any] {
        var args: [String: Any] = [
            "userId": userID,
            "language": currentLanguageCode
        ]

        if !windowTitle.isEmpty {
            args["windowTitle"] = windowTitle
        }
        if !dictionaryTerms.isEmpty {
            args["dictionaryTerms"] = Array(dictionaryTerms.prefix(50))
        }
        if appKey != "other" {
            args["appKey"] = appKey
        }
        if !recentTexts.isEmpty {
            args["recentTexts"] = Array(recentTexts.prefix(5))
        }
        if let styleHint = styleHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !styleHint.isEmpty {
            args["styleHint"] = String(styleHint.prefix(500))
        }

        return args
    }

    func cloudProcessingUsedProperties(
        path: String,
        appKey: String?,
        clientDurationMs: Int,
        serverDurationMs: Int?,
        fallbackReason: String? = nil,
        selectionTransformRoute: CloudProcessingSupport.SelectionTransformRouting? = nil,
        modelRoute: CloudTextModelRoute? = nil
    ) -> [String: Any] {
        var props: [String: Any] = [
            "path": path,
            "duration_ms_client": clientDurationMs
        ]
        if let appKey { props["app_key"] = appKey }
        if let serverDurationMs { props["duration_ms_server"] = serverDurationMs }
        if let fallbackReason { props["fallback_reason"] = fallbackReason }
        if let selectionTransformRoute {
            props["selection_transform_route"] = selectionTransformRoute.route.rawValue
            props["selection_transform_route_reason"] = selectionTransformRoute.reason
        }
        if let modelRoute { props["model_route"] = modelRoute.rawValue }
        return props
    }

    func cloudProcessingFailedProperties(
        path: String,
        appKey: String?,
        clientDurationMs: Int,
        error: Error?,
        fallbackReason: String?,
        sanitizerRejectReason: String? = nil,
        selectionTransformRoute: CloudProcessingSupport.SelectionTransformRouting? = nil,
        modelRoute: CloudTextModelRoute? = nil
    ) -> [String: Any] {
        var props: [String: Any] = [
            "path": path,
            "duration_ms_client": clientDurationMs
        ]
        if let appKey { props["app_key"] = appKey }
        if let error {
            props.merge(AnalyticsEventSanitizer.errorProperties(for: error)) { _, newValue in newValue }
        }
        if let fallbackReason { props["fallback_reason"] = fallbackReason }
        if let sanitizerRejectReason { props["sanitizer_reject_reason"] = sanitizerRejectReason }
        if let selectionTransformRoute {
            props["selection_transform_route"] = selectionTransformRoute.route.rawValue
            props["selection_transform_route_reason"] = selectionTransformRoute.reason
        }
        if let modelRoute { props["model_route"] = modelRoute.rawValue }
        return props
    }

    private var currentLanguageCode: String {
        Locale.preferredLanguages.first?
            .split(separator: "-")
            .first
            .map(String.init) ?? "en"
    }
}

// MARK: - Transport types

extension ConvexClient {
    enum RequestType: String {
        case query
        case mutation
        case action
    }

    enum AuthorizationMode {
        case none
        case requiredConvexBearer
    }

    private enum AuthorizationFailureDisposition {
        case none
        case sessionExpired
    }

    struct UsageResponse: Decodable {
        let dictationCount: Int
        let wordCount: Int
        let limit: Int
    }

    struct UsageRecordResult: Decodable {
        let success: Bool
        let weekId: String
        let date: String
    }

    struct QuotaLimits: Decodable {
        let isTrial: Bool
        let isSubscribed: Bool
        let subscriptionTier: String?
        let hasUsedTrial: Bool?
        let trialDaysRemaining: Int?
    }

    struct TrialStartResult: Decodable, Equatable {
        let success: Bool
        let reason: String?
        let trialStartedAt: Double?
        let trialEndsAt: Double?
    }

    struct ReferralStatsResponse: Decodable {
        let referralCode: String?
        let referralCount: Int
        let maxReferrals: Int
        let proConversionCount: Int
        let proRewardDaysPerConversion: Int
        let proBonusUntil: Double?

        enum CodingKeys: String, CodingKey {
            case referralCode
            case referralCount
            case maxReferrals
            case proConversionCount
            case proRewardDaysPerConversion
            case proBonusUntil
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            referralCode = try container.decodeIfPresent(String.self, forKey: .referralCode)
            referralCount = try container.decodeIfPresent(Int.self, forKey: .referralCount) ?? 0
            maxReferrals = try container.decodeIfPresent(Int.self, forKey: .maxReferrals) ?? 0
            proConversionCount = try container.decodeIfPresent(Int.self, forKey: .proConversionCount) ?? 0
            proRewardDaysPerConversion = try container.decodeIfPresent(Int.self, forKey: .proRewardDaysPerConversion) ?? 7
            proBonusUntil = try container.decodeIfPresent(Double.self, forKey: .proBonusUntil)
        }
    }

    struct ConvexEmptyResponse: Decodable {
        init(from decoder: Decoder) throws {}
    }

    struct CloudTextResponse: Decodable {
        let text: String
        let durationMs: Int?
        /// Selection transforms on current servers: "edit", "replace", or
        /// "unclear". Absent from older servers and other endpoints.
        var intent: String? = nil
        /// Selection transforms: the rewrite hit the output limit; text is empty.
        var truncated: Bool? = nil
    }
}

enum ConvexError: LocalizedError {
    case httpError(String)
    case serverError(String)
    case sessionExpired(String)
    /// The signed-in account changed while the work ran; it stopped without
    /// sending anything for the new account. Not a failure of the new account.
    case accountChanged

    var errorDescription: String? {
        switch self {
        case .httpError(let message), .serverError(let message), .sessionExpired(let message):
            return message
        case .accountChanged:
            return "Stopped because the signed-in account changed."
        }
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
