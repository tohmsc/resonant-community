import Foundation
import AppKit
import AuthenticationServices
import CoreServices
import Observation

/// A browser sign-in session the auth manager can start and cancel.
/// `ASWebAuthenticationSession` in the app; tests use stubs so no system
/// dialog opens.
@MainActor
protocol AuthSessionControlling: AnyObject {
    func start() -> Bool
    func cancel()
}

extension ASWebAuthenticationSession: AuthSessionControlling {}

@MainActor
@Observable
final class AuthManager {

    /// Makes the browser session for one sign-in attempt: the auth URL, the
    /// callback scheme, and the completion (called on the main actor).
    typealias AuthSessionFactory = @MainActor (
        URL,
        String,
        @escaping @MainActor (URL?, (any Error)?) -> Void
    ) -> any AuthSessionControlling

    enum OAuthProvider: String, CaseIterable, Identifiable {
        case google
        case github
        case apple

        var id: String { rawValue }

        var title: String {
            switch self {
            case .google:
                "Continue with Google"
            case .github:
                "Continue with GitHub"
            case .apple:
                "Continue with Apple"
            }
        }
    }

    enum EmailSignInResult: Equatable {
        case signedIn
        case needsEmailVerification
    }

    nonisolated static let callbackHost = "auth-callback"
    nonisolated static let nativeOAuthCallbackHost = "auth"
    nonisolated static let nativeOAuthCallbackPath = "/callback"
    nonisolated static let authCompletionHandoffPath = "/complete"
    /// The pending state must outlive a real browser sign-in: account picker,
    /// password entry, and 2FA routinely take minutes, and the state check
    /// happens only after the callback returns. The state is single-use and
    /// cleared on completion, so ten minutes adds no replay exposure.
    nonisolated static let pendingAuthStateRetentionWindow: TimeInterval = 600
    private nonisolated static let stateQueryItemName = "state"
    private nonisolated static let redirectQueryItemName = "redirect"
    private nonisolated static let websiteTokenQueryItemName = "token"
    private nonisolated static let cloudTokenQueryItemNames = ["convexToken", "cloudToken", "cloudAuthToken"]
    private nonisolated static let pendingAuthStateDefaultsKey = "pendingDesktopAuthState"
    private nonisolated static let pendingAuthInitiatedAtDefaultsKey = "pendingDesktopAuthStartedAt"

    nonisolated static var preferredCallbackScheme: String {
        preferredCallbackScheme(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? AppRuntime.bundleIdentifier,
            infoDictionary: Bundle.main.infoDictionary
        )
    }

    private nonisolated static func packagedURLScheme(from infoDictionary: [String: Any]?) -> String? {
        guard let urlTypes = infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] else {
            return nil
        }
        for entry in urlTypes {
            guard let schemes = entry["CFBundleURLSchemes"] as? [String] else { continue }
            for raw in schemes {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    nonisolated static func preferredCallbackScheme(
        bundleIdentifier: String?,
        infoDictionary: [String: Any]? = nil
    ) -> String {
        let normalizedBundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
            || normalizedBundleID == "org.resonant.community"
            || normalizedBundleID == "org.resonant.community.dev" {
            if let packagedScheme = packagedURLScheme(from: infoDictionary) {
                return packagedScheme
            }
            if normalizedBundleID?.hasSuffix(".dev") == true {
                return "resonant-community-dev"
            }
            return "resonant-community"
        }
        if normalizedBundleID == "com.resonance.resonant.dev" || normalizedBundleID?.hasSuffix(".dev") == true {
            return "resonantmac-dev"
        }
        return "resonantmac"
    }

    private struct PendingAuthSession {
        let state: String
        let initiatedAt: Date
    }

    private enum OAuthFlowError: Equatable, LocalizedError {
        case authenticationSessionDidNotStart
        case missingCallbackURL
        case invalidCallbackURL
        case missingAuthorizationCode(String?)
        case authorizationFailed(String)

        var errorDescription: String? {
            switch self {
            case .authenticationSessionDidNotStart:
                return "Could not start browser sign-in."
            case .missingCallbackURL:
                return "The browser did not return an auth callback."
            case .invalidCallbackURL:
                return "The browser returned an invalid auth callback."
            case .missingAuthorizationCode(let message):
                return message ?? "The auth callback did not include an authorization code."
            case .authorizationFailed(let message):
                return message
            }
        }
    }

    nonisolated static func isAppScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        let knownSchemes = Set([
            "resonantmac",
            "resonant",
            "resonantmac-dev",
            "resonant-dev",
            "resonant-community",
            "resonant-community-dev",
            preferredCallbackScheme.lowercased(),
        ])
        return knownSchemes.contains(scheme)
    }

    nonisolated static var preferredCallbackURL: String {
        "\(preferredCallbackScheme)://\(callbackHost)"
    }

    nonisolated static var nativeOAuthCallbackScheme: String {
        preferredCallbackScheme
    }

    nonisolated static var nativeOAuthCallbackURL: URL {
        nativeOAuthCallbackURL(bundleIdentifier: Bundle.main.bundleIdentifier ?? AppRuntime.bundleIdentifier)
    }

    nonisolated static var authCompletionHandoffURL: URL {
        authCompletionHandoffURL(bundleIdentifier: Bundle.main.bundleIdentifier ?? AppRuntime.bundleIdentifier)
    }

    nonisolated static func nativeOAuthCallbackURL(bundleIdentifier: String?) -> URL {
        let scheme = preferredCallbackScheme(bundleIdentifier: bundleIdentifier)
        return URL(string: "\(scheme)://\(nativeOAuthCallbackHost)\(nativeOAuthCallbackPath)")!
    }

    nonisolated static func nativeOAuthCallbackURL(state: String, bundleIdentifier: String?) -> URL {
        var components = URLComponents(
            url: nativeOAuthCallbackURL(bundleIdentifier: bundleIdentifier),
            resolvingAgainstBaseURL: false
        )!
        var queryItems = components.queryItems ?? []
        queryItems.append(URLQueryItem(name: stateQueryItemName, value: state))
        components.queryItems = queryItems
        return components.url!
    }

    nonisolated static func authCompletionHandoffURL(bundleIdentifier: String?) -> URL {
        let scheme = preferredCallbackScheme(bundleIdentifier: bundleIdentifier)
        return URL(string: "\(scheme)://\(nativeOAuthCallbackHost)\(authCompletionHandoffPath)")!
    }

    nonisolated static func registerPreferredURLSchemeHandler() {
        guard AppRuntime.hasValidMainBundle else { return }

        let bundleURL = Bundle.main.bundleURL as CFURL
        let bundleIdentifier = (Bundle.main.bundleIdentifier ?? AppRuntime.bundleIdentifier) as CFString
        LSRegisterURL(bundleURL, true)

        let schemesToRegister = Set([preferredCallbackScheme])
        if #available(macOS 12.0, *) {
            for scheme in schemesToRegister {
                NSWorkspace.shared.setDefaultApplication(
                    at: Bundle.main.bundleURL,
                    toOpenURLsWithScheme: scheme
                ) { error in
                    if let error {
                        NSLog("Failed to register %@ URL handler: %@", scheme, error.localizedDescription)
                    }
                }
            }
        } else {
            for scheme in schemesToRegister {
                let status = LSSetDefaultHandlerForURLScheme(scheme as CFString, bundleIdentifier)
                if status != noErr {
                    NSLog("Failed to register %@ URL handler (status %d)", scheme, status)
                }
            }
        }
    }

    nonisolated static func loginURL(
        authBaseURL: String,
        state: String,
        redirect: String = preferredCallbackURL
    ) -> URL? {
        guard var components = URLComponents(string: "\(authBaseURL)/auth/app-login") else {
            return nil
        }
        var queryItems = components.queryItems ?? []
        queryItems.append(URLQueryItem(name: stateQueryItemName, value: state))
        queryItems.append(URLQueryItem(name: redirectQueryItemName, value: redirect))
        components.queryItems = queryItems
        return components.url
    }

    nonisolated static func isValidCallbackURL(_ url: URL, expectedState: String) -> Bool {
        guard isAppScheme(url),
              url.host == callbackHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              queryItemValue(named: stateQueryItemName, in: components) == expectedState
        else {
            return false
        }

        return true
    }

    nonisolated static func isAuthCompletionHandoffURL(_ url: URL) -> Bool {
        url.scheme == nativeOAuthCallbackScheme
            && url.host == nativeOAuthCallbackHost
            && url.path == authCompletionHandoffPath
    }

    nonisolated static func extractedCloudAuthToken(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        for key in cloudTokenQueryItemNames {
            let candidate = queryItemValue(named: key, in: components)
            if let bearer = ConvexClient.convexBearerToken(from: candidate) {
                return bearer
            }
        }

        let websiteToken = queryItemValue(named: websiteTokenQueryItemName, in: components)
        return ConvexClient.convexBearerToken(from: websiteToken)
    }

    nonisolated static func cloudTokenIssuer(from token: String?) -> String? {
        guard let payload = cloudTokenPayload(from: token) else {
            return nil
        }

        return (payload["iss"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
    }

    nonisolated static func cloudTokenSubjectUserID(from token: String?) -> String? {
        guard let payload = cloudTokenPayload(from: token),
              let subject = (payload["sub"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty else {
            return nil
        }

        return subject
            .split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }?
            .nilIfEmpty
    }

    private nonisolated static func cloudTokenPayload(from token: String?) -> [String: Any]? {
        decodeJWTJSONSegment(at: 1, in: token)
    }

    private nonisolated static func cloudTokenHeader(from token: String?) -> [String: Any]? {
        decodeJWTJSONSegment(at: 0, in: token)
    }

    private nonisolated static func decodeJWTJSONSegment(at segmentIndex: Int, in token: String?) -> [String: Any]? {
        guard let token = ConvexClient.convexBearerToken(from: token) else {
            return nil
        }

        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.indices.contains(segmentIndex) else { return nil }

        var segment = String(parts[segmentIndex])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let paddingCount = (4 - segment.count % 4) % 4
        if paddingCount > 0 {
            segment += String(repeating: "=", count: paddingCount)
        }

        guard let segmentData = Data(base64Encoded: segment),
              let jsonObject = try? JSONSerialization.jsonObject(with: segmentData) as? [String: Any] else {
            return nil
        }

        return jsonObject
    }

    nonisolated static func isCloudTokenCompatible(
        _ token: String?,
        expectedConvexCloudURL: URL
    ) -> Bool {
        guard let issuer = cloudTokenIssuer(from: token),
              let issuerURL = URL(string: issuer),
              let issuerHost = issuerURL.host?.lowercased(),
              let expectedHost = expectedConvexCloudURL.host?
                .replacingOccurrences(of: ".convex.cloud", with: ".convex.site")
                .lowercased() else {
            return true
        }

        return issuerHost == expectedHost
    }

    private nonisolated static func queryItemValue(named name: String, in components: URLComponents) -> String? {
        components.queryItems?
            .first(where: { $0.name == name })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
    }

    private nonisolated static func generateAuthState() -> String {
        UUID().uuidString.lowercased()
    }

    private nonisolated static func isNativeOAuthCallbackURL(_ url: URL) -> Bool {
        url.scheme == nativeOAuthCallbackScheme
            && url.host == nativeOAuthCallbackHost
            && url.path == nativeOAuthCallbackPath
    }

    var isLoggedIn = false
    var userEmail: String?
    var userDisplayName: String?
    var userAvatarURL: String?
    var userId: String?
    var authToken: String?
    var cloudAuthToken: String?
    var refreshToken: String?
    var sessionExpiredMessage: String?

    private let settings = SettingsManager.shared
    private let authBaseURL = AppRuntime.appEnvironment.authBaseURL().absoluteString
    private let remoteClient = ConvexAuthRemoteClient()
    /// The browser session of the newest sign-in attempt. An older attempt
    /// only clears or cancels it if it is still its own session.
    private(set) var authSession: (any AuthSessionControlling)?
    private var pendingAuthSession: PendingAuthSession?
    private var loopbackRedirectServer: LoopbackRedirectServer?
    private var refreshTask: Task<RefreshOutcome, Never>?
    /// Which refresh owns `refreshTask`, so a stale one never clears a newer one's.
    private var activeRefreshID: UUID?
    /// Bumped by every session start, logout, legacy callback and token
    /// refresh. A refresh only commits (or logs out) if the session it
    /// started from is still current.
    private(set) var sessionGeneration: UInt64 = 0
    /// The signed-in session: set when one starts (sign-in, callback, or
    /// restored at launch), kept across token refreshes, cleared on logout.
    /// Non-nil exactly while `isLoggedIn`. Work bound to a session (a refresh,
    /// a cloud request) never affects a different one.
    private(set) var activeSessionID: UUID?
    /// The user `activeSessionID` belongs to, so a resume for another user
    /// never inherits it.
    private var activeSessionUserID: String?
    /// Whether the stored sign-in state has been applied here: a resume read
    /// it from an answered Keychain (signed in or out), or a sign-in,
    /// sign-out or account switch replaced it. False until then, so callers
    /// never read "no session yet" as "signed out".
    private(set) var hasResolvedPersistedSession = false
    /// The newest interactive sign-in attempt (OAuth, email, legacy browser).
    /// An attempt that is no longer the newest stops at its next step.
    private(set) var activeInteractiveAttemptID: UUID?
    /// Tests substitute stub sessions.
    @ObservationIgnored var makeAuthSession: AuthSessionFactory = AuthManager.makeSystemAuthSession
    /// Tests answer refreshes and user lookups here instead of the network.
    @ObservationIgnored var refreshSessionOverride: (@MainActor (String) async throws -> ConvexAuthTokens)?
    @ObservationIgnored var currentUserOverride: (@MainActor (String) async throws -> ConvexAuthUser)?
    /// Tests answer the email sign-in steps here instead of the network.
    @ObservationIgnored var signInWithPasswordOverride: (@MainActor (_ email: String, _ password: String) async throws -> ConvexPasswordSignInResult)?
    @ObservationIgnored var sendSignInCodeOverride: (@MainActor (_ email: String) async throws -> Void)?
    @ObservationIgnored var resendEmailVerificationCodeOverride: (@MainActor (_ email: String) async throws -> Void)?
    @ObservationIgnored var verifyEmailCodeOverride: (@MainActor (_ email: String, _ code: String) async throws -> ConvexAuthTokens)?
    @ObservationIgnored var verifySignInCodeOverride: (@MainActor (_ email: String, _ code: String) async throws -> ConvexAuthTokens)?
    /// Called synchronously whenever the signed-in session changes (sign-in,
    /// sign-out, account switch), after `activeSessionID` is updated, so work
    /// bound to the previous session can stop at once.
    @ObservationIgnored var onActiveSessionChanged: ((_ previousSessionID: UUID?, _ currentSessionID: UUID?) -> Void)?

    /// A token refresh is in flight.
    var hasActiveRefresh: Bool { refreshTask != nil }

    /// What a refresh did for the session that asked for it.
    enum RefreshOutcome: Equatable, Sendable {
        /// New tokens for the same session.
        case refreshed
        /// Refresh could not complete because of a transient transport/server
        /// error; the existing session and refresh token were preserved so a
        /// later attempt can recover.
        case transientFailure
        /// The session was definitively rejected (or had no refresh token) and
        /// could not be refreshed.
        case failed
        /// The session was signed out or replaced before the refresh finished;
        /// nothing was done to the session that is current now.
        case superseded
    }

    /// Whether a token-refresh failure proves the stored refresh token is no
    /// longer valid and the session should be signed out.
    ///
    /// Convex Auth receives `refreshToken` in the `auth:signIn` action body
    /// (with no `Authorization` header) and signals invalid/revoked tokens via
    /// HTTP 200 `{ value: { tokens: null } }` (`.missingTokens`) or an explicit
    /// Convex auth/parse server error. Transport errors (`URLError`, including
    /// proxy/platform `.userAuthenticationRequired`) and non-2xx HTTP responses
    /// (proxy/WAF 401/403, 429, 5xx) do not prove Convex rejected the refresh
    /// token, so they return `false` to preserve the session until recovery.
    nonisolated static func shouldInvalidateSession(afterRefreshError error: Error) -> Bool {
        if error is CancellationError {
            return false
        }

        if error is URLError {
            return false
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return false
        }

        if let remoteError = error as? ConvexAuthRemoteError {
            switch remoteError {
            case .missingTokens, .invalidRefreshToken:
                return true
            case .httpError, .missingCurrentUser, .invalidCredentials, .invalidVerificationCode, .invalidRedirectURL, .missingOAuthRedirect:
                return false
            case .serverError(let message):
                return isRefreshRejectionMessage(message)
            }
        }

        if case ConvexError.sessionExpired = error {
            return true
        }

        return false
    }

    /// Whether a failure in the post-rotation `users:getCurrentUser` lookup
    /// proves the account itself is gone rather than a transient/intermediary
    /// failure. Because `performRefresh` already rotated the server-side
    /// refresh token, only definitive missing-account responses sign out here.
    nonisolated static func shouldInvalidateSession(afterPostRefreshUserLookupError error: Error) -> Bool {
        if let remoteError = error as? ConvexAuthRemoteError {
            switch remoteError {
            case .missingCurrentUser:
                return true
            case .serverError(let message):
                let lower = message.lowercased()
                return lower.contains("authenticated account not found")
                    || lower.contains("user not found")
                    || lower.contains("account not found")
            default:
                return false
            }
        }
        return false
    }

    /// Matches only explicit refresh-token / session / account rejections from
    /// Convex `auth:signIn`. Generic JWT/auth-header infrastructure errors
    /// (`InvalidAuthHeader`, `Could not parse JWT`, `Unauthorized`, etc.) are
    /// deliberately excluded because `refreshSession` sends no `Authorization`
    /// header or access JWT.
    private nonisolated static func isRefreshRejectionMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let directMatches = [
            "invalid refresh token",
            "can't parse refresh token",
            "cannot parse refresh token",
            "malformed refresh token",
            "invalid session",
            "session expired",
            "session revoked",
            "revoked session",
            "session not found",
            "expired session",
            "authenticated account not found",
            "invalidsecret",
            "invalid credentials",
            "invalid account",
            "user not found",
            "account not found",
        ]
        if directMatches.contains(where: { lower.contains($0) }) {
            return true
        }
        if lower.contains("refresh token"),
           ["invalid", "expired", "revoked", "reused", "not found", "parse"].contains(where: { lower.contains($0) }) {
            return true
        }
        return false
    }

    // MARK: - Resume session

    func resume() async {
        await settings.hydratePersistedAuthStateIfNeeded()
        guard settings.hasAuthoritativeAuthHydration else {
            NSLog("AuthManager.resume deferring identity clear while Keychain auth state is unreadable")
            userId = settings.userId
            userEmail = settings.userEmail
            userDisplayName = settings.userDisplayName
            authToken = nil
            cloudAuthToken = nil
            refreshToken = nil
            isLoggedIn = false
            // The Keychain has not answered: nothing is resolved yet.
            hasResolvedPersistedSession = false
            endRestoredSessionForResume()
            return
        }
        userId    = settings.userId
        userEmail = settings.userEmail
        userDisplayName = settings.userDisplayName
        userAvatarURL = settings.userAvatarURL
        authToken = settings.authToken
        cloudAuthToken = settings.cloudAuthToken
        refreshToken = settings.refreshToken

        let hasPersistedCredentials =
            authToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil
            || cloudAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil
            || refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil

        guard hasPersistedCredentials else {
            if userId != nil || userEmail != nil || userDisplayName != nil || userAvatarURL != nil {
                NSLog("AuthManager.resume clearing stale identity without persisted credentials")
                userId = nil
                userEmail = nil
                userDisplayName = nil
                userAvatarURL = nil
                settings.userId = nil
                settings.userEmail = nil
                settings.userDisplayName = nil
                settings.userAvatarURL = nil
            }
            isLoggedIn = false
            clearPersistedSessionID()
            endRestoredSessionForResume()
            hasResolvedPersistedSession = true
            return
        }

        let expectedCloudURL = AppRuntime.appEnvironment.convexCloudURL()
        if let cloudAuthToken = cloudAuthToken,
           !Self.isCloudTokenCompatible(cloudAuthToken, expectedConvexCloudURL: expectedCloudURL) {
            NSLog(
                "AuthManager.resume clearing auth session for environment mismatch issuer=%@ expectedHost=%@",
                Self.cloudTokenIssuer(from: cloudAuthToken) ?? "unknown",
                expectedCloudURL.host ?? "unknown"
            )
            logout(
                sessionExpiredMessage: AppRuntime.appEnvironment == .development
                    ? "The saved session belongs to production. Sign in again to use the development app."
                    : "The saved session belongs to a different environment. Sign in again."
            )
            return
        }

        isLoggedIn = userId != nil
        // A restored session keeps its identity: the one it already had, or
        // the one persisted for this user before relaunch (so work queued
        // for it, like meeting webhooks, still belongs to it).
        if isLoggedIn, let restoredUserID = userId {
            // Only this user's own session carries over; another user's
            // in-memory session never does.
            let reusableInMemorySessionID = activeSessionUserID == restoredUserID ? activeSessionID : nil
            let restoredSessionID = reusableInMemorySessionID ?? persistedSessionID(for: restoredUserID) ?? UUID()
            if activeSessionID != nil, activeSessionID != restoredSessionID {
                retireInFlightRefreshForSessionChange()
            }
            persistSessionID(restoredSessionID, for: restoredUserID)
            setActiveSessionID(restoredSessionID, userID: restoredUserID)
            hasResolvedPersistedSession = true
        } else {
            clearPersistedSessionID()
            endRestoredSessionForResume()
            hasResolvedPersistedSession = true
        }
    }

    /// A resume found no signed-in user: the in-memory session (if any) ends,
    /// and a refresh still in flight for it can no longer commit.
    private func endRestoredSessionForResume() {
        if activeSessionID != nil {
            retireInFlightRefreshForSessionChange()
        }
        setActiveSessionID(nil, userID: nil)
    }

    /// Advances the generation and drops the refresh in flight, so nothing
    /// started for the previous session lands on the next one.
    private func retireInFlightRefreshForSessionChange() {
        sessionGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        activeRefreshID = nil
    }

    // MARK: - Persisted session identity

    nonisolated static let persistedSessionIDDefaultsKey = "authActiveSessionID"
    nonisolated static let persistedSessionUserIDDefaultsKey = "authActiveSessionUserID"

    /// The session ID persisted for `userID`, if the stored one is that user's.
    private func persistedSessionID(for userID: String) -> UUID? {
        let defaults = AppDefaults.suite
        guard defaults.string(forKey: Self.persistedSessionUserIDDefaultsKey) == userID,
              let raw = defaults.string(forKey: Self.persistedSessionIDDefaultsKey) else { return nil }
        return UUID(uuidString: raw)
    }

    private func persistSessionID(_ sessionID: UUID, for userID: String) {
        let defaults = AppDefaults.suite
        defaults.set(sessionID.uuidString, forKey: Self.persistedSessionIDDefaultsKey)
        defaults.set(userID, forKey: Self.persistedSessionUserIDDefaultsKey)
    }

    private func clearPersistedSessionID() {
        let defaults = AppDefaults.suite
        defaults.removeObject(forKey: Self.persistedSessionIDDefaultsKey)
        defaults.removeObject(forKey: Self.persistedSessionUserIDDefaultsKey)
    }

    // MARK: - Interactive attempts

    /// Starts a new interactive sign-in attempt; any older one stops at its
    /// next step. Throws if the calling task is already cancelled.
    func beginInteractiveAuthAttempt() throws -> UUID {
        try Task.checkCancellation()
        // A pending state left by an older attempt (e.g. a legacy browser
        // sign-in) must not let its late callback sign in over this one.
        clearPendingAuthState()
        let id = UUID()
        activeInteractiveAttemptID = id
        return id
    }

    /// Throws `CancellationError` if the task was cancelled or `id` is no
    /// longer the newest attempt.
    func verifyInteractiveAttemptCurrent(_ id: UUID) throws {
        try Task.checkCancellation()
        guard activeInteractiveAttemptID == id else { throw CancellationError() }
    }

    /// Every change of `activeSessionID` goes through here, so
    /// `onActiveSessionChanged` hears about each one.
    private func setActiveSessionID(_ newSessionID: UUID?, userID: String?) {
        let previousSessionID = activeSessionID
        activeSessionID = newSessionID
        activeSessionUserID = newSessionID != nil ? userID : nil
        if previousSessionID != newSessionID {
            onActiveSessionChanged?(previousSessionID, newSessionID)
        }
    }

    private func endInteractiveAttempt(_ id: UUID) {
        if activeInteractiveAttemptID == id {
            activeInteractiveAttemptID = nil
        }
    }

    /// Runs one remote step of attempt `id`. If the attempt was superseded
    /// (a newer attempt, or sign-out) or cancelled while the step was out,
    /// the step's error belongs to a flow that is over: it throws
    /// `CancellationError` instead, so a stale "Invalid password" never
    /// reaches the UI. Call it before the attempt is ended.
    private func performAttemptStep<T>(_ id: UUID, _ step: () async throws -> T) async throws -> T {
        do {
            return try await step()
        } catch {
            try verifyInteractiveAttemptCurrent(id)
            throw error
        }
    }

    // MARK: - Native Convex Auth

    func signInWithOAuth(provider: OAuthProvider) async throws {
        // One attempt from start to finish, across the loopback fallback.
        let attemptID = try beginInteractiveAuthAttempt()
        sessionExpiredMessage = nil

        do {
            try await signInWithOAuthUsingAuthenticationSession(provider: provider, attemptID: attemptID)
        } catch is CancellationError {
            endInteractiveAttempt(attemptID)
            throw CancellationError()
        } catch {
            do {
                // A superseded or cancelled attempt never opens a second browser.
                try verifyInteractiveAttemptCurrent(attemptID)
                guard Self.shouldAttemptLoopbackOAuthFallback(after: error) else {
                    throw error
                }

                NSLog("Native OAuth callback failed before completion, falling back to loopback: %@", error.localizedDescription)
                try await signInWithOAuthUsingLoopback(provider: provider, attemptID: attemptID)
            } catch {
                endInteractiveAttempt(attemptID)
                throw error
            }
        }
    }

    private func signInWithOAuthUsingAuthenticationSession(provider: OAuthProvider, attemptID: UUID) async throws {
        let remoteClient = self.remoteClient
        try await signInWithOAuthUsingAuthenticationSession(
            provider: provider,
            attemptID: attemptID,
            startOAuthSignIn: { providerName, redirectTo in
                try await remoteClient.startOAuthSignIn(provider: providerName, redirectTo: redirectTo)
            },
            completeOAuthSignIn: { code, verifier in
                try await remoteClient.completeOAuthSignIn(code: code, verifier: verifier)
            },
            currentUser: { bearerToken in
                try await remoteClient.currentUser(bearerToken: bearerToken)
            }
        )
    }

    /// One native OAuth attempt. Its pending state and browser session are
    /// its own: when it fails or is cancelled it only clears the pending state
    /// if that is still its `state`, and only cancels or clears its own
    /// session, so an abandoned attempt never breaks a newer one. It checks
    /// it is still the newest attempt before every step that writes state
    /// (pending state, browser session, credentials). Internal so tests can
    /// supply the network calls.
    ///
    /// - Parameter attemptID: the attempt this runs for, owned by the caller
    ///   (`signInWithOAuth`, so the loopback fallback continues it). `nil`
    ///   starts and owns a new attempt.
    func signInWithOAuthUsingAuthenticationSession(
        provider: OAuthProvider,
        attemptID existingAttemptID: UUID? = nil,
        startOAuthSignIn: @MainActor (_ provider: String, _ redirectTo: String) async throws -> ConvexOAuthStart,
        completeOAuthSignIn: @MainActor (_ code: String, _ verifier: String) async throws -> ConvexAuthTokens,
        currentUser: @MainActor (String) async throws -> ConvexAuthUser
    ) async throws {
        let attemptID = try existingAttemptID ?? beginInteractiveAuthAttempt()
        try verifyInteractiveAttemptCurrent(attemptID)
        let state = Self.generateAuthState()
        storePendingAuthState(state)

        do {
            let oauthStart = try await startOAuthSignIn(
                provider.rawValue,
                Self.nativeOAuthCallbackURL(
                    state: state,
                    bundleIdentifier: Bundle.main.bundleIdentifier ?? AppRuntime.bundleIdentifier
                ).absoluteString
            )
            try verifyInteractiveAttemptCurrent(attemptID)
            let callbackURL = try await waitForAuthenticationSessionCallback(
                authURL: oauthStart.redirectURL,
                attemptID: attemptID
            )
            try verifyInteractiveAttemptCurrent(attemptID)
            guard let expectedState = activePendingAuthState(), expectedState == state else {
                throw OAuthFlowError.invalidCallbackURL
            }
            let code = try Self.authorizationCode(
                fromNativeOAuthCallbackURL: callbackURL,
                expectedState: expectedState
            )
            let tokens = try await completeOAuthSignIn(code, oauthStart.verifier)
            try verifyInteractiveAttemptCurrent(attemptID)
            try await applyAuthenticatedSession(
                tokens,
                expectedInteractiveAttemptID: attemptID,
                currentUser: currentUser
            )
        } catch {
            // Superseded or cancelled meanwhile: the outcome is that, not this
            // attempt's stale error (and the caller must not fall back to the
            // loopback for it). Checked before the attempt is ended.
            let isStillCurrent = (try? verifyInteractiveAttemptCurrent(attemptID)) != nil
            if existingAttemptID == nil {
                endInteractiveAttempt(attemptID)
            }
            clearPendingAuthState(ifMatching: state)
            guard isStillCurrent else { throw CancellationError() }
            throw error
        }
    }

    private func signInWithOAuthUsingLoopback(provider: OAuthProvider, attemptID: UUID) async throws {
        let state = Self.generateAuthState()
        try verifyInteractiveAttemptCurrent(attemptID)
        let loopbackRedirectServer = LoopbackRedirectServer()
        self.loopbackRedirectServer = loopbackRedirectServer
        defer {
            loopbackRedirectServer.cancel()
            if self.loopbackRedirectServer === loopbackRedirectServer {
                self.loopbackRedirectServer = nil
            }
        }

        // Superseded or cancelled at any step: the outcome is
        // `CancellationError`, never a stale error from this attempt.
        try await performAttemptStep(attemptID) {
            // Cancelling while the listener starts ends the wait now.
            let callbackURL = try await withTaskCancellationHandler {
                try await loopbackRedirectServer.start(expectedState: state)
            } onCancel: {
                Task { @MainActor in loopbackRedirectServer.cancel() }
            }
            try verifyInteractiveAttemptCurrent(attemptID)
            let oauthStart = try await remoteClient.startOAuthSignIn(
                provider: provider.rawValue,
                redirectTo: callbackURL.absoluteString
            )

            try verifyInteractiveAttemptCurrent(attemptID)
            guard NSWorkspace.shared.open(oauthStart.redirectURL) else {
                throw ConvexAuthRemoteError.invalidRedirectURL
            }

            // Cancelling the sign-in (Cancel, or closing the window) must end the
            // wait now, not at the 180-second timeout.
            try verifyInteractiveAttemptCurrent(attemptID)
            let browserCallbackURL = try await withTaskCancellationHandler {
                try await loopbackRedirectServer.waitForCallback()
            } onCancel: {
                Task { @MainActor in loopbackRedirectServer.cancel() }
            }
            try Task.checkCancellation()
            guard let components = URLComponents(url: browserCallbackURL, resolvingAgainstBaseURL: false) else {
                throw LoopbackRedirectServer.ServerError.missingAuthorizationCode(nil)
            }
            let errorDescription = Self.queryItemValue(named: "error_description", in: components)
            if let authError = Self.queryItemValue(named: "error", in: components) {
                throw OAuthFlowError.authorizationFailed(errorDescription ?? authError)
            }
            guard let code = Self.queryItemValue(named: "code", in: components) else {
                throw LoopbackRedirectServer.ServerError.missingAuthorizationCode(errorDescription)
            }

            let tokens = try await remoteClient.completeOAuthSignIn(code: code, verifier: oauthStart.verifier)
            // Don't commit credentials for a sign-in the user cancelled or replaced.
            try verifyInteractiveAttemptCurrent(attemptID)
            try await applyAuthenticatedSession(tokens, expectedInteractiveAttemptID: attemptID)
        }
    }

    /// One attempt's browser session and how to end its wait.
    @MainActor
    private final class AuthSessionAttempt {
        var session: (any AuthSessionControlling)?
        /// Resumes the attempt's wait with `CancellationError` (no-op once resumed).
        var finishCancelled: (@MainActor () -> Void)?
    }

    private func waitForAuthenticationSessionCallback(authURL: URL, attemptID: UUID) async throws -> URL {
        let attempt = AuthSessionAttempt()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var didResume = false

                @MainActor
                func resume(_ result: Result<URL, Error>) {
                    guard !didResume else { return }
                    didResume = true
                    // Only this attempt's session; a newer attempt may own `authSession` now.
                    clearAuthSession(ifIdenticalTo: attempt.session)
                    attempt.session = nil
                    attempt.finishCancelled = nil
                    continuation.resume(with: result)
                }

                // Cancelled or superseded before the browser opened: create
                // no session and don't touch `authSession`.
                do {
                    try verifyInteractiveAttemptCurrent(attemptID)
                } catch {
                    resume(.failure(error))
                    return
                }

                let session = makeAuthSession(authURL, Self.nativeOAuthCallbackScheme) { callbackURL, error in
                    if let error {
                        let nsError = error as NSError
                        if nsError.domain == ASWebAuthenticationSessionError.errorDomain,
                           nsError.code == ASWebAuthenticationSessionError.Code.canceledLogin.rawValue {
                            resume(.failure(CancellationError()))
                        } else {
                            resume(.failure(error))
                        }
                        return
                    }

                    guard let callbackURL else {
                        resume(.failure(OAuthFlowError.missingCallbackURL))
                        return
                    }

                    resume(.success(callbackURL))
                }

                attempt.session = session
                attempt.finishCancelled = { resume(.failure(CancellationError())) }
                authSession = session

                guard session.start() else {
                    resume(.failure(OAuthFlowError.authenticationSessionDidNotStart))
                    return
                }
            }
        } onCancel: {
            Task { @MainActor in
                // Cancel this attempt's session only, then end its wait even if
                // the session never reports back.
                attempt.session?.cancel()
                attempt.finishCancelled?()
            }
        }
    }

    /// The system browser session for an attempt.
    static func makeSystemAuthSession(
        url: URL,
        callbackScheme: String,
        completion: @escaping @MainActor (URL?, (any Error)?) -> Void
    ) -> any AuthSessionControlling {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callbackURL, error in
            Task { @MainActor in completion(callbackURL, error) }
        }
        session.presentationContextProvider = WebAuthContextProvider.shared
        session.prefersEphemeralWebBrowserSession = false
        return session
    }

    /// Clears `authSession` only if it is still `session`.
    private func clearAuthSession(ifIdenticalTo session: (any AuthSessionControlling)?) {
        guard let session, let current = authSession, current === session else { return }
        authSession = nil
    }

    private nonisolated static func authorizationCode(
        fromNativeOAuthCallbackURL url: URL,
        expectedState: String
    ) throws -> String {
        guard isNativeOAuthCallbackURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              queryItemValue(named: stateQueryItemName, in: components) == expectedState else {
            throw OAuthFlowError.invalidCallbackURL
        }

        let errorDescription = queryItemValue(named: "error_description", in: components)
        if let authError = queryItemValue(named: "error", in: components) {
            throw OAuthFlowError.authorizationFailed(errorDescription ?? authError)
        }

        guard let code = queryItemValue(named: "code", in: components) else {
            throw OAuthFlowError.missingAuthorizationCode(errorDescription)
        }

        return code
    }

    private nonisolated static func shouldAttemptLoopbackOAuthFallback(after error: Error) -> Bool {
        if let oauthError = error as? OAuthFlowError {
            return oauthError == .authenticationSessionDidNotStart
        }

        if let remoteError = error as? ConvexAuthRemoteError {
            switch remoteError {
            case .serverError(let message), .httpError(let message, _):
                return message.localizedCaseInsensitiveContains("redirect")
            case .invalidRedirectURL, .missingOAuthRedirect:
                return true
            default:
                return false
            }
        }

        return false
    }

    // Each email step is its own interactive attempt: superseded (by another
    // attempt or logout) or cancelled while waiting on the server, it throws
    // `CancellationError` rather than report a result for a flow that is over.

    func signInWithEmail(email: String, password: String) async throws -> EmailSignInResult {
        let attemptID = try beginInteractiveAuthAttempt()
        defer { endInteractiveAttempt(attemptID) }
        sessionExpiredMessage = nil
        let result: ConvexPasswordSignInResult = try await performAttemptStep(attemptID) {
            if let signInWithPasswordOverride {
                return try await signInWithPasswordOverride(email, password)
            }
            return try await remoteClient.signInWithPassword(email: email, password: password)
        }

        switch result {
        case .signedIn(let tokens):
            try await applyAuthenticatedSession(tokens, expectedInteractiveAttemptID: attemptID)
            return .signedIn
        case .needsEmailVerification:
            try verifyInteractiveAttemptCurrent(attemptID)
            return .needsEmailVerification
        }
    }

    func verifyEmailCode(email: String, code: String) async throws {
        let attemptID = try beginInteractiveAuthAttempt()
        defer { endInteractiveAttempt(attemptID) }
        sessionExpiredMessage = nil
        let tokens = try await performAttemptStep(attemptID) {
            if let verifyEmailCodeOverride {
                return try await verifyEmailCodeOverride(email, code)
            }
            return try await remoteClient.verifyEmailCode(email: email, code: code)
        }
        try await applyAuthenticatedSession(tokens, expectedInteractiveAttemptID: attemptID)
    }

    func resendEmailVerificationCode(email: String) async throws {
        let attemptID = try beginInteractiveAuthAttempt()
        defer { endInteractiveAttempt(attemptID) }
        try await performAttemptStep(attemptID) {
            if let resendEmailVerificationCodeOverride {
                try await resendEmailVerificationCodeOverride(email)
            } else {
                try await remoteClient.resendEmailVerificationCode(email: email)
            }
        }
        try verifyInteractiveAttemptCurrent(attemptID)
    }

    func sendSignInCode(email: String) async throws {
        let attemptID = try beginInteractiveAuthAttempt()
        defer { endInteractiveAttempt(attemptID) }
        sessionExpiredMessage = nil
        try await performAttemptStep(attemptID) {
            if let sendSignInCodeOverride {
                try await sendSignInCodeOverride(email)
            } else {
                try await remoteClient.sendSignInCode(email: email)
            }
        }
        try verifyInteractiveAttemptCurrent(attemptID)
    }

    func verifySignInCode(email: String, code: String) async throws {
        let attemptID = try beginInteractiveAuthAttempt()
        defer { endInteractiveAttempt(attemptID) }
        sessionExpiredMessage = nil
        let tokens = try await performAttemptStep(attemptID) {
            if let verifySignInCodeOverride {
                return try await verifySignInCodeOverride(email, code)
            }
            return try await remoteClient.verifySignInCode(email: email, code: code)
        }
        try await applyAuthenticatedSession(tokens, expectedInteractiveAttemptID: attemptID)
    }

    /// Refreshes the session that is current now. `true` only if that session
    /// got new tokens.
    func refreshSessionIfPossible() async -> Bool {
        await refreshSessionOutcome(forSessionID: activeSessionID) == .refreshed
    }

    /// Same, with the network calls supplied (tests).
    func refreshSessionIfPossible(
        refreshSession: @escaping @MainActor (String) async throws -> ConvexAuthTokens,
        currentUser: @escaping @MainActor (String) async throws -> ConvexAuthUser
    ) async -> Bool {
        await refreshSessionOutcome(
            forSessionID: activeSessionID,
            refreshSession: refreshSession,
            currentUser: currentUser
        ) == .refreshed
    }

    /// Refreshes the session `expectedSessionID`, if it is still the current
    /// one. A refresh belongs to that session: if it is signed out or replaced
    /// meanwhile, the refresh neither commits its tokens nor signs anyone out,
    /// never clears a newer refresh's handle, and reports `.superseded`. Only
    /// a genuine failure of the session that is still current signs out (with
    /// "Your session expired") and reports `.failed`.
    func refreshSessionOutcome(
        forSessionID expectedSessionID: UUID?,
        refreshSession: (@MainActor (String) async throws -> ConvexAuthTokens)? = nil,
        currentUser: (@MainActor (String) async throws -> ConvexAuthUser)? = nil
    ) async -> RefreshOutcome {
        guard let expectedSessionID, activeSessionID == expectedSessionID else { return .superseded }

        // Session changes cancel and clear `refreshTask`, so one in flight
        // belongs to this session.
        if let refreshTask {
            let outcome = await refreshTask.value
            return outcomeForCaller(outcome, expectedSessionID: expectedSessionID)
        }

        guard let refreshToken = (refreshToken ?? settings.refreshToken)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty else {
            return .failed
        }

        let remoteClient = self.remoteClient
        let performRefresh: @MainActor (String) async throws -> ConvexAuthTokens =
            refreshSession ?? refreshSessionOverride ?? { token in
                try await remoteClient.refreshSession(refreshToken: token)
            }
        let lookUpUser: @MainActor (String) async throws -> ConvexAuthUser =
            currentUser ?? currentUserOverride ?? { bearerToken in
                try await remoteClient.currentUser(bearerToken: bearerToken)
            }

        let refreshID = UUID()
        let startSessionGeneration = sessionGeneration
        let task = Task<RefreshOutcome, Never> { @MainActor [weak self] in
            guard let self else { return .superseded }

            // Local functions don't inherit the closure's isolation; this one
            // reads main-actor state, so it is explicitly @MainActor (and uses
            // guards rather than `&&` autoclosures).
            @MainActor
            func stillCurrent() -> Bool {
                guard !Task.isCancelled else { return false }
                guard self.activeRefreshID == refreshID else { return false }
                guard self.sessionGeneration == startSessionGeneration else { return false }
                guard self.activeSessionID == expectedSessionID else { return false }
                return true
            }

            let tokens: ConvexAuthTokens
            do {
                try Task.checkCancellation()
                tokens = try await performRefresh(refreshToken)
            } catch is CancellationError {
                return .superseded
            } catch {
                // A refresh for a session that is already gone must not sign
                // out whoever is signed in now.
                guard stillCurrent() else { return .superseded }
                if Self.shouldInvalidateSession(afterRefreshError: error) {
                    NSLog("Failed to refresh Convex auth session: %@", error.localizedDescription)
                    self.logout(sessionExpiredMessage: "Your session expired. Sign in again.")
                    return .failed
                }
                NSLog("Transient error refreshing Convex auth session (preserving session): %@", error.localizedDescription)
                return .transientFailure
            }

            guard stillCurrent() else { return .superseded }

            do {
                try await self.applyAuthenticatedSession(
                    tokens,
                    expectedSessionGeneration: startSessionGeneration,
                    currentUser: lookUpUser
                )
                return .refreshed
            } catch is CancellationError {
                return .superseded
            } catch {
                guard stillCurrent() else { return .superseded }
                if Self.shouldInvalidateSession(afterPostRefreshUserLookupError: error) {
                    NSLog("Failed to verify user after Convex auth refresh: %@", error.localizedDescription)
                    self.logout(sessionExpiredMessage: "Your session expired. Sign in again.")
                    return .failed
                }
                // `performRefresh` already rotated the server-side refresh token.
                // Persist the newly minted tokens for the existing session so a
                // transient `currentUser` outage doesn't strand the client with an
                // already-spent refresh token.
                if self.commitRefreshedTokensWithoutUserLookup(
                    tokens,
                    expectedSessionGeneration: startSessionGeneration
                ) {
                    NSLog("Persisted refreshed Convex tokens despite transient user lookup error: %@", error.localizedDescription)
                    return .refreshed
                }
                NSLog("Transient error verifying user after Convex auth refresh (preserving session): %@", error.localizedDescription)
                return .transientFailure
            }
        }

        activeRefreshID = refreshID
        refreshTask = task
        let outcome = await task.value
        if activeRefreshID == refreshID {
            refreshTask = nil
            activeRefreshID = nil
        }
        return outcomeForCaller(outcome, expectedSessionID: expectedSessionID)
    }

    /// Persists tokens returned by a successful refresh when the follow-up
    /// `currentUser` lookup failed transiently. Fails closed unless the access
    /// token is a structurally valid, signed, unexpired Convex JWT whose `iss`,
    /// `aud`, and `sub` match the current app environment and signed-in user.
    private func commitRefreshedTokensWithoutUserLookup(
        _ tokens: ConvexAuthTokens,
        expectedSessionGeneration: UInt64,
        now: Date = .now
    ) -> Bool {
        guard sessionGeneration == expectedSessionGeneration,
              isLoggedIn,
              let currentSessionID = activeSessionID,
              let currentUserID = activeSessionUserID,
              currentUserID == userId else {
            return false
        }

        guard let normalizedBearerToken = ConvexClient.convexBearerToken(from: tokens.token),
              !tokens.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        let expectedCloudURL = AppRuntime.appEnvironment.convexCloudURL()
        guard Self.isUsableFallbackRefreshAccessToken(
            normalizedBearerToken,
            expectedUserID: currentUserID,
            expectedConvexCloudURL: expectedCloudURL,
            now: now
        ) else {
            return false
        }

        sessionGeneration &+= 1
        persistSessionID(currentSessionID, for: currentUserID)
        sessionExpiredMessage = nil
        authToken = normalizedBearerToken
        cloudAuthToken = normalizedBearerToken
        refreshToken = tokens.refreshToken
        settings.authToken = normalizedBearerToken
        settings.cloudAuthToken = normalizedBearerToken
        settings.refreshToken = tokens.refreshToken
        return true
    }

    /// Generous clock-skew allowance for fallback access-token `exp` sanity
    /// checks. Convex access tokens live 1 hour and are minted over TLS by the
    /// refresh response itself; tolerating up to 24 hours of fast client clock
    /// skew prevents dropping genuine rotated tokens while still rejecting
    /// ancient or garbage `exp` claims (e.g. `exp: 1`).
    nonisolated static let fallbackAccessTokenClockSkewTolerance: TimeInterval = 24 * 60 * 60

    nonisolated static func isUsableFallbackRefreshAccessToken(
        _ token: String,
        expectedUserID: String,
        expectedConvexCloudURL: URL,
        now: Date = .now
    ) -> Bool {
        guard let normalized = ConvexClient.convexBearerToken(from: token),
              let header = cloudTokenHeader(from: normalized),
              let alg = (header["alg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              alg.lowercased() != "none",
              let payload = cloudTokenPayload(from: normalized) else {
            return false
        }

        // Fail closed on missing or non-URL issuer (unlike `isCloudTokenCompatible`,
        // which is fail-open for legacy tokens without an issuer).
        guard let issuer = cloudTokenIssuer(from: normalized),
              let issuerHost = URL(string: issuer)?.host?.lowercased(),
              !issuerHost.isEmpty,
              isCloudTokenCompatible(normalized, expectedConvexCloudURL: expectedConvexCloudURL) else {
            return false
        }

        guard cloudTokenSubjectUserID(from: normalized) == expectedUserID else {
            return false
        }

        // Convex Auth access JWTs target audience "convex" (or "convex-auth" in
        // newer generations), encoded either as a string or an array of strings.
        let allowedAudiences: Set<String> = ["convex", "convex-auth"]
        let hasValidAudience: Bool
        if let audience = (payload["aud"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            hasValidAudience = allowedAudiences.contains(audience)
        } else if let audiences = payload["aud"] as? [String] {
            hasValidAudience = audiences.contains {
                allowedAudiences.contains($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } else {
            hasValidAudience = false
        }
        guard hasValidAudience else {
            return false
        }

        // Must carry a numeric (non-boolean) `exp` claim within the clock-skew window.
        let expiration: TimeInterval
        if payload["exp"] is Bool {
            return false
        } else if let expDouble = payload["exp"] as? Double {
            expiration = expDouble
        } else if let expInt = payload["exp"] as? Int {
            expiration = TimeInterval(expInt)
        } else {
            return false
        }
        guard expiration + fallbackAccessTokenClockSkewTolerance > now.timeIntervalSince1970 else {
            return false
        }

        return true
    }

    /// A refresh outcome as the caller for `expectedSessionID` should see it
    /// once it resumes: if a different session has started meanwhile, the
    /// refresh is `.superseded` for it. `.failed` stands while the session is
    /// unchanged or signed out (the failure signed it out).
    private func outcomeForCaller(_ outcome: RefreshOutcome, expectedSessionID: UUID) -> RefreshOutcome {
        switch outcome {
        case .refreshed:
            return activeSessionID == expectedSessionID ? .refreshed : .superseded
        case .transientFailure:
            return activeSessionID == expectedSessionID ? .transientFailure : .superseded
        case .failed:
            return activeSessionID == expectedSessionID || activeSessionID == nil ? .failed : .superseded
        case .superseded:
            return .superseded
        }
    }

    // MARK: - Legacy browser bridge (fallback only)

    func initiateLogin(onComplete: (@MainActor @Sendable (URL) async -> Void)? = nil) {
        guard AppRuntime.appEnvironment.configuredAuthBaseURL() != nil else {
            return
        }
        Self.registerPreferredURLSchemeHandler()
        // A new attempt: older interactive attempts stop at their next step.
        activeInteractiveAttemptID = UUID()
        let state = Self.generateAuthState()
        storePendingAuthState(state)

        // Always request the Swift app's dedicated callback scheme so LaunchServices
        // doesn't route the OAuth completion URL to an unrelated Electron app.
        guard let url = Self.loginURL(authBaseURL: authBaseURL, state: state) else {
            clearPendingAuthState(ifMatching: state)
            return
        }

        // Weak: the session's completion must not keep the session alive.
        let ownSession = WeakAuthSessionReference()
        let session = makeAuthSession(url, Self.preferredCallbackScheme) { [weak self] callbackURL, error in
            if let callbackURL, error == nil {
                Task { @MainActor [weak self] in
                    let didAuthenticate = await self?.handleCallback(url: callbackURL) ?? false
                    self?.clearAuthSession(ifIdenticalTo: ownSession.session)
                    if didAuthenticate {
                        await onComplete?(callbackURL)
                    }
                }
            } else {
                // Keep the pending state for the deep-link fallback (it
                // expires on its own), and only drop this attempt's session.
                _ = self?.activePendingAuthState()
                self?.clearAuthSession(ifIdenticalTo: ownSession.session)
            }
        }
        ownSession.session = session

        guard session.start() else {
            clearPendingAuthState(ifMatching: state)
            return
        }
        authSession = session
    }

    @MainActor
    private final class WeakAuthSessionReference {
        weak var session: (any AuthSessionControlling)?
    }

    // MARK: - OAuth callback

    func storePendingAuthState(_ state: String, initiatedAt: Date = .now) {
        let session = PendingAuthSession(state: state, initiatedAt: initiatedAt)
        pendingAuthSession = session
        Self.persistPendingAuthSession(session)
    }

    func activePendingAuthState(at now: Date = .now) -> String? {
        guard let pendingAuthSession = pendingAuthSession ?? Self.persistedPendingAuthSession() else { return nil }
        guard now.timeIntervalSince(pendingAuthSession.initiatedAt) <= Self.pendingAuthStateRetentionWindow else {
            clearPendingAuthState()
            return nil
        }
        self.pendingAuthSession = pendingAuthSession
        return pendingAuthSession.state
    }

    func handleAuthenticationSessionFailure(at now: Date = .now) {
        _ = activePendingAuthState(at: now)
        authSession = nil
    }

    @discardableResult
    func handleCallback(url: URL, now: Date = .now) async -> Bool {
        guard let expectedState = activePendingAuthState(at: now),
              Self.isValidCallbackURL(url, expectedState: expectedState),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = Self.queryItemValue(named: Self.websiteTokenQueryItemName, in: components)
        else { return false }

        let callbackUserId = Self.queryItemValue(named: "userId", in: components)
        let callbackEmail = Self.queryItemValue(named: "email", in: components)
        let callbackDisplayName = Self.queryItemValue(named: "name", in: components)
        let callbackAvatarURL = Self.queryItemValue(named: "image", in: components)
            ?? Self.queryItemValue(named: "picture", in: components)
            ?? Self.queryItemValue(named: "avatar", in: components)

        // A new session, in this same main-actor turn: a refresh or attempt
        // from before the callback can no longer land on it.
        let sessionUserID = callbackUserId ?? userId
        let newSessionID: UUID? = sessionUserID != nil ? UUID() : nil
        if let newSessionID, let sessionUserID {
            persistSessionID(newSessionID, for: sessionUserID)
        } else {
            clearPersistedSessionID()
        }
        invalidateInFlightAuthAndAdvanceSession(
            newSessionID: newSessionID,
            userID: newSessionID != nil ? sessionUserID : nil,
            clearPendingAuth: true
        )

        sessionExpiredMessage = nil
        authToken = token
        settings.authToken = token
        let extractedCloudAuthToken = Self.extractedCloudAuthToken(from: url)
        cloudAuthToken = extractedCloudAuthToken
        settings.cloudAuthToken = extractedCloudAuthToken
        refreshToken = nil
        settings.refreshToken = nil

        if let id = callbackUserId {
            userId = id
            settings.userId = id
        }
        if let email = callbackEmail {
            userEmail = email
            settings.userEmail = email
        }
        if let callbackDisplayName {
            userDisplayName = callbackDisplayName
            settings.userDisplayName = callbackDisplayName
        }
        if let callbackAvatarURL {
            userAvatarURL = callbackAvatarURL
            settings.userAvatarURL = callbackAvatarURL
        }

        isLoggedIn = userId != nil
        return isLoggedIn
    }

    // MARK: - Profile refresh

    /// Refreshes the signed-in user's profile metadata (including their OAuth
    /// profile photo URL from Google/GitHub) without disturbing the session on
    /// transient network failures.
    /// Refreshes the signed-in user's name, email and avatar. Applies only
    /// to the session it started for: a sign-out and new sign-in meanwhile
    /// (even as the same user) or a token refresh drops the answer.
    func refreshUserProfile() async {
        guard isLoggedIn,
              let activeUserId = userId,
              let sessionID = activeSessionID,
              let bearerToken = ConvexClient.convexBearerToken(from: cloudAuthToken ?? authToken) else {
            return
        }
        let startedGeneration = sessionGeneration

        do {
            let user: ConvexAuthUser
            if let currentUserOverride {
                user = try await currentUserOverride(bearerToken)
            } else {
                user = try await remoteClient.currentUser(bearerToken: bearerToken)
            }
            guard isLoggedIn,
                  activeSessionID == sessionID,
                  sessionGeneration == startedGeneration,
                  userId == activeUserId else {
                return
            }

            if let email = user.email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                userEmail = email
                settings.userEmail = email
            }
            if let displayName = user.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                userDisplayName = displayName
                settings.userDisplayName = displayName
            }
            let refreshedAvatarURL = user.image?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if userAvatarURL != refreshedAvatarURL {
                userAvatarURL = refreshedAvatarURL
                settings.userAvatarURL = refreshedAvatarURL
            }
        } catch {
            guard isLoggedIn, activeSessionID == sessionID, sessionGeneration == startedGeneration else { return }
            NSLog("Failed to refresh user profile metadata: %@", error.localizedDescription)
        }
    }

    // MARK: - Logout

    func logout(sessionExpiredMessage: String? = nil) {
        clearPersistedSessionID()
        isLoggedIn = false
        userEmail  = nil
        userDisplayName = nil
        userAvatarURL = nil
        userId     = nil
        authToken  = nil
        cloudAuthToken = nil
        refreshToken = nil
        // Whatever was in flight belongs to the session being ended.
        invalidateInFlightAuthAndAdvanceSession(newSessionID: nil, userID: nil, clearPendingAuth: true)
        // An explicit sign-out settles the state: signed out.
        hasResolvedPersistedSession = true
        self.sessionExpiredMessage = sessionExpiredMessage
        settings.authToken = nil
        settings.cloudAuthToken = nil
        settings.refreshToken = nil
        settings.userId    = nil
        settings.userEmail = nil
        settings.userDisplayName = nil
        settings.userAvatarURL = nil
    }

    /// Signs out only if `expectedSessionID` is still the current session, so
    /// work for an old session never signs out a newer one.
    @discardableResult
    func logoutIfCurrentSession(id expectedSessionID: UUID?, sessionExpiredMessage: String? = nil) -> Bool {
        guard let expectedSessionID, activeSessionID == expectedSessionID else { return false }
        logout(sessionExpiredMessage: sessionExpiredMessage)
        return true
    }

    /// Ends everything in flight for the current session (refresh, browser
    /// session, loopback server, interactive attempt) and moves to
    /// `newSessionID` under a new generation. Shared by logout, interactive
    /// sign-in and the legacy callback.
    private func invalidateInFlightAuthAndAdvanceSession(newSessionID: UUID?, userID: String?, clearPendingAuth: Bool) {
        sessionGeneration &+= 1
        setActiveSessionID(newSessionID, userID: userID)
        if newSessionID != nil {
            // A new session (sign-in, callback, account switch) settles it.
            hasResolvedPersistedSession = true
        }
        activeInteractiveAttemptID = nil
        refreshTask?.cancel()
        refreshTask = nil
        activeRefreshID = nil
        authSession?.cancel()
        authSession = nil
        loopbackRedirectServer?.cancel()
        loopbackRedirectServer = nil
        if clearPendingAuth {
            clearPendingAuthState()
        }
    }

    private func applyAuthenticatedSession(
        _ tokens: ConvexAuthTokens,
        expectedInteractiveAttemptID: UUID
    ) async throws {
        let currentUserOverride = self.currentUserOverride
        try await applyAuthenticatedSession(tokens, expectedInteractiveAttemptID: expectedInteractiveAttemptID) { bearerToken in
            if let currentUserOverride {
                return try await currentUserOverride(bearerToken)
            }
            return try await self.remoteClient.currentUser(bearerToken: bearerToken)
        }
    }

    /// Signs in with `tokens` once `currentUser` confirms who they belong to.
    /// A cancelled sign-in (the window was closed, or "Cancel") stops before
    /// the lookup and again before anything is stored, so it never leaves the
    /// user signed in. Internal so tests can supply the lookup.
    ///
    /// - Parameters:
    ///   - expectedSessionGeneration: `nil` for an interactive sign-in, which
    ///     starts a new session. A refresh passes the generation it started
    ///     from and is dropped (as a `CancellationError`) if the session was
    ///     signed out or replaced meanwhile; it keeps the session's identity.
    ///   - expectedInteractiveAttemptID: the attempt committing; dropped if a
    ///     newer attempt started or the user signed out meanwhile.
    func applyAuthenticatedSession(
        _ tokens: ConvexAuthTokens,
        expectedSessionGeneration: UInt64? = nil,
        expectedInteractiveAttemptID: UUID? = nil,
        currentUser: @MainActor (String) async throws -> ConvexAuthUser
    ) async throws {
        let normalizedBearerToken = ConvexClient.convexBearerToken(from: tokens.token) ?? tokens.token
        try checkStillEntitled(expectedSessionGeneration, expectedInteractiveAttemptID)
        let user: ConvexAuthUser
        do {
            user = try await currentUser(normalizedBearerToken)
        } catch {
            // Signed out, replaced or cancelled during the lookup: the
            // lookup's error is stale; report the cancellation instead.
            try checkStillEntitled(expectedSessionGeneration, expectedInteractiveAttemptID)
            throw error
        }
        try checkStillEntitled(expectedSessionGeneration, expectedInteractiveAttemptID)

        if expectedSessionGeneration == nil {
            // A new session: a refresh of the old one must not land on it, and
            // other sign-in attempts are over. Its identity survives relaunch.
            let newSessionID = UUID()
            persistSessionID(newSessionID, for: user._id)
            invalidateInFlightAuthAndAdvanceSession(newSessionID: newSessionID, userID: user._id, clearPendingAuth: true)
        } else if let activeSessionID, activeSessionUserID == user._id {
            // Same user, same session, new tokens.
            sessionGeneration &+= 1
            persistSessionID(activeSessionID, for: user._id)
        } else {
            // The refreshed credentials resolved to a different user (or an
            // unowned session): never keep the previous user's session UUID on
            // the new user's account. Advance to a new session UUID and notify
            // observers so work bound to the old UUID stops cleanly.
            let newSessionID = UUID()
            persistSessionID(newSessionID, for: user._id)
            invalidateInFlightAuthAndAdvanceSession(newSessionID: newSessionID, userID: user._id, clearPendingAuth: true)
        }
        sessionExpiredMessage = nil
        authToken = normalizedBearerToken
        cloudAuthToken = normalizedBearerToken
        refreshToken = tokens.refreshToken
        userId = user._id
        userEmail = user.email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        userDisplayName = user.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        userAvatarURL = user.image?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        isLoggedIn = true

        settings.authToken = normalizedBearerToken
        settings.cloudAuthToken = normalizedBearerToken
        settings.refreshToken = tokens.refreshToken
        settings.userId = user._id
        settings.userEmail = userEmail
        settings.userDisplayName = userDisplayName
        settings.userAvatarURL = userAvatarURL
    }

    /// Throws `CancellationError` if the task was cancelled, the session the
    /// work started from has changed, or the committing attempt is no longer
    /// the newest.
    private func checkStillEntitled(_ expectedSessionGeneration: UInt64?, _ expectedInteractiveAttemptID: UUID?) throws {
        try Task.checkCancellation()
        if let expectedSessionGeneration, expectedSessionGeneration != sessionGeneration {
            throw CancellationError()
        }
        if let expectedInteractiveAttemptID, activeInteractiveAttemptID != expectedInteractiveAttemptID {
            throw CancellationError()
        }
    }

    private func clearPendingAuthState() {
        pendingAuthSession = nil
        Self.clearPersistedPendingAuthSession()
    }

    /// Clears the pending state only if it is still `state`: an abandoned
    /// attempt must not wipe a newer attempt's state.
    func clearPendingAuthState(ifMatching state: String) {
        let current = pendingAuthSession ?? Self.persistedPendingAuthSession()
        guard current?.state == state else { return }
        clearPendingAuthState()
    }

    private nonisolated static func persistedPendingAuthSession() -> PendingAuthSession? {
        guard let state = AppDefaults.suite.string(forKey: pendingAuthStateDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty else {
            return nil
        }

        let initiatedAt = AppDefaults.suite.object(forKey: pendingAuthInitiatedAtDefaultsKey) as? Date ?? .distantPast
        return PendingAuthSession(state: state, initiatedAt: initiatedAt)
    }

    private nonisolated static func persistPendingAuthSession(_ session: PendingAuthSession) {
        AppDefaults.suite.set(session.state, forKey: pendingAuthStateDefaultsKey)
        AppDefaults.suite.set(session.initiatedAt, forKey: pendingAuthInitiatedAtDefaultsKey)
    }

    private nonisolated static func clearPersistedPendingAuthSession() {
        AppDefaults.suite.removeObject(forKey: pendingAuthStateDefaultsKey)
        AppDefaults.suite.removeObject(forKey: pendingAuthInitiatedAtDefaultsKey)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Presentation context

private final class WebAuthContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = WebAuthContextProvider()
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApplication.shared.keyWindow
            ?? NSApplication.shared.mainWindow
            ?? NSApplication.shared.windows.first(where: { $0.isVisible && !$0.isMiniaturized })
            ?? NSApplication.shared.windows.first
            ?? NSWindow()
    }
}
