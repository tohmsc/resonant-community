import Network
import XCTest
@testable import Resonant

@MainActor
final class AuthManagerTests: XCTestCase {

    private struct AuthSettingsSnapshot {
        let authToken: String?
        let cloudAuthToken: String?
        let refreshToken: String?
        let userId: String?
        let userEmail: String?
        let userDisplayName: String?
        let userAvatarURL: String?
        /// A pending browser sign-in (logout clears it), restored too.
        let pendingAuth: PendingAuthDefaultsSnapshot
    }

    func testLoginURLEmbedsStateAndPreferredRedirectParameters() {
        let url = AuthManager.loginURL(authBaseURL: "https://onresonant.com", state: "expected-state")

        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "state" })?.value, "expected-state")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "redirect" })?.value, AuthManager.preferredCallbackURL)
    }

    func testValidCallbackRequiresMatchingStateForSupportedSchemes() {
        let matchingSwiftURL = URL(string: "resonantmac://auth-callback?state=expected-state&token=opaque&userId=user-123")!
        let matchingLegacyURL = URL(string: "resonant://auth-callback?state=expected-state&token=opaque&userId=user-123")!
        let matchingDevURL = URL(string: "resonantmac-dev://auth-callback?state=expected-state&token=opaque&userId=user-123")!
        let mismatchedURL = URL(string: "resonantmac://auth-callback?state=wrong-state&token=opaque&userId=user-123")!

        XCTAssertTrue(AuthManager.isValidCallbackURL(matchingSwiftURL, expectedState: "expected-state"))
        XCTAssertTrue(AuthManager.isValidCallbackURL(matchingLegacyURL, expectedState: "expected-state"))
        XCTAssertTrue(AuthManager.isValidCallbackURL(matchingDevURL, expectedState: "expected-state"))
        XCTAssertFalse(AuthManager.isValidCallbackURL(mismatchedURL, expectedState: "expected-state"))
    }

    func testPreferredCallbackSchemeFollowsBundleIdentity() {
        XCTAssertEqual(
            AuthManager.preferredCallbackScheme(bundleIdentifier: "com.resonance.resonant"),
            "resonantmac"
        )
        XCTAssertEqual(
            AuthManager.preferredCallbackScheme(bundleIdentifier: "com.resonance.resonant.dev"),
            "resonantmac-dev"
        )
        XCTAssertEqual(
            AuthManager.preferredCallbackScheme(
                bundleIdentifier: "org.resonant.community",
                infoDictionary: [
                    "ResonantDistribution": "community",
                    "CFBundleURLTypes": [["CFBundleURLSchemes": ["resonant-community"]]],
                ]
            ),
            "resonant-community"
        )
        XCTAssertEqual(
            AuthManager.preferredCallbackScheme(bundleIdentifier: "org.resonant.community"),
            "resonant-community"
        )
        XCTAssertEqual(
            AuthManager.preferredCallbackScheme(bundleIdentifier: "org.resonant.community.dev"),
            "resonant-community-dev"
        )
        XCTAssertTrue(AuthManager.isAppScheme(URL(string: "resonant-community://auth/callback")!))
    }

    func testNativeOAuthCallbackUsesPreferredAppScheme() {
        XCTAssertEqual(
            AuthManager.nativeOAuthCallbackURL(bundleIdentifier: "com.resonance.resonant").absoluteString,
            "resonantmac://auth/callback"
        )
        XCTAssertEqual(
            AuthManager.authCompletionHandoffURL(bundleIdentifier: "com.resonance.resonant").absoluteString,
            "resonantmac://auth/complete"
        )
        XCTAssertEqual(
            AuthManager.nativeOAuthCallbackURL(bundleIdentifier: "com.resonance.resonant.dev").absoluteString,
            "resonantmac-dev://auth/callback"
        )
        XCTAssertEqual(
            AuthManager.authCompletionHandoffURL(bundleIdentifier: "com.resonance.resonant.dev").absoluteString,
            "resonantmac-dev://auth/complete"
        )
        XCTAssertTrue(AuthManager.isAuthCompletionHandoffURL(AuthManager.authCompletionHandoffURL))
        XCTAssertFalse(AuthManager.isAuthCompletionHandoffURL(AuthManager.nativeOAuthCallbackURL))
    }

    func testNativeOAuthCallbackCanEmbedState() {
        let url = AuthManager.nativeOAuthCallbackURL(
            state: "expected-state",
            bundleIdentifier: "com.resonance.resonant"
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        XCTAssertEqual(url.scheme, "resonantmac")
        XCTAssertEqual(url.host, "auth")
        XCTAssertEqual(url.path, "/callback")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "state" })?.value, "expected-state")
    }

    func testLoopbackCallbackURLEmbedsState() {
        let url = LoopbackRedirectServer.callbackURL(
            originURL: URL(string: "http://127.0.0.1:49152")!,
            path: "/auth/callback",
            state: "expected-state"
        )
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:49152/auth/callback?state=expected-state")
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "state" })?.value, "expected-state")
    }

    func testLoopbackCallbackRequiresMatchingState() {
        let matchingURL = URL(string: "http://127.0.0.1:49152/auth/callback?state=expected-state&code=abc")!
        let missingURL = URL(string: "http://127.0.0.1:49152/auth/callback?code=abc")!
        let mismatchedURL = URL(string: "http://127.0.0.1:49152/auth/callback?state=wrong-state&code=abc")!

        XCTAssertTrue(LoopbackRedirectServer.callbackStateIsValid(matchingURL, expectedState: "expected-state"))
        XCTAssertFalse(LoopbackRedirectServer.callbackStateIsValid(missingURL, expectedState: "expected-state"))
        XCTAssertFalse(LoopbackRedirectServer.callbackStateIsValid(mismatchedURL, expectedState: "expected-state"))
        XCTAssertFalse(LoopbackRedirectServer.callbackStateIsValid(matchingURL, expectedState: nil))
    }

    func testExtractedCloudAuthTokenPrefersDedicatedJWT() {
        let url = URL(string: "resonant://auth-callback?state=expected&token=opaque-token&cloudToken=header.payload.signature")!

        XCTAssertEqual(AuthManager.extractedCloudAuthToken(from: url), "header.payload.signature")
    }

    func testExtractedCloudAuthTokenFallsBackToJWTWebsiteToken() {
        let url = URL(string: "resonant://auth-callback?state=expected&token=header.payload.signature")!

        XCTAssertEqual(AuthManager.extractedCloudAuthToken(from: url), "header.payload.signature")
    }

    func testCloudTokenIssuerParsesJWTIssuerClaim() {
        let token = makeJWT(issuer: "https://example.invalid")

        XCTAssertEqual(
            AuthManager.cloudTokenIssuer(from: token),
            "https://example.invalid"
        )
    }

    func testDevelopmentEnvironmentRejectsProductionCloudToken() {
        let token = makeJWT(issuer: "https://example.invalid")

        XCTAssertFalse(
            AuthManager.isCloudTokenCompatible(
                token,
                expectedConvexCloudURL: AppEnvironment.development.convexCloudURL(
                    processEnvironment: [:],
                    infoDictionary: nil
                )
            )
        )
    }

    func testAuthenticationSessionErrorKeepsPendingStateForDeepLinkFallback() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let authManager = AuthManager()
        let startedAt = Date(timeIntervalSince1970: 1_000)
        authManager.storePendingAuthState("expected-state", initiatedAt: startedAt)
        authManager.handleAuthenticationSessionFailure(at: startedAt.addingTimeInterval(5))

        let callbackURL = URL(
            string: "resonantmac://auth-callback?state=expected-state&token=opaque-token&cloudToken=header.payload.signature&userId=user-123&email=test%40example.com&name=Thomas"
        )!

        let didAuthenticate = await authManager.handleCallback(url: callbackURL, now: startedAt.addingTimeInterval(10))

        XCTAssertTrue(didAuthenticate)
        XCTAssertNil(authManager.activePendingAuthState(at: startedAt.addingTimeInterval(10)))
        XCTAssertEqual(authManager.userId, "user-123")
        XCTAssertEqual(authManager.userEmail, "test@example.com")
        XCTAssertEqual(authManager.userDisplayName, "Thomas")
        XCTAssertEqual(authManager.cloudAuthToken, "header.payload.signature")
    }

    func testCallbackAfterSlowBrowserSignInIsAccepted() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        // Account selection, password entry, and 2FA routinely take minutes.
        // A valid callback arriving well past 30 seconds must still land —
        // rejecting it was the v0.1.91 "Google sign-in fails" defect.
        let authManager = AuthManager()
        let startedAt = Date(timeIntervalSince1970: 1_000)
        authManager.storePendingAuthState("expected-state", initiatedAt: startedAt)

        let callbackURL = URL(
            string: "resonantmac://auth-callback?state=expected-state&token=opaque-token&userId=user-123"
        )!

        let twoFactorDelay: TimeInterval = 150
        XCTAssertLessThan(twoFactorDelay, AuthManager.pendingAuthStateRetentionWindow)
        let didAuthenticate = await authManager.handleCallback(
            url: callbackURL,
            now: startedAt.addingTimeInterval(twoFactorDelay)
        )

        XCTAssertTrue(didAuthenticate)
        XCTAssertEqual(authManager.userId, "user-123")
    }

    func testExpiredPendingStateRejectsFallbackCallback() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let authManager = AuthManager()
        let startedAt = Date(timeIntervalSince1970: 1_000)
        authManager.storePendingAuthState("expected-state", initiatedAt: startedAt)

        let expiredAt = startedAt.addingTimeInterval(AuthManager.pendingAuthStateRetentionWindow + 1)
        authManager.handleAuthenticationSessionFailure(at: expiredAt)

        let callbackURL = URL(
            string: "resonantmac://auth-callback?state=expected-state&token=opaque-token&userId=user-123"
        )!

        let didAuthenticate = await authManager.handleCallback(url: callbackURL, now: expiredAt)

        XCTAssertFalse(didAuthenticate)
        XCTAssertNil(authManager.activePendingAuthState(at: expiredAt))
    }

    func testPendingStatePersistsAcrossAuthManagerInstances() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let startedAt = Date(timeIntervalSince1970: 2_000)
        let loginManager = AuthManager()
        loginManager.storePendingAuthState("expected-state", initiatedAt: startedAt)

        let callbackManager = AuthManager()
        let callbackURL = URL(
            string: "resonantmac://auth-callback?state=expected-state&token=opaque-token&userId=user-123&email=test%40example.com&name=Thomas"
        )!

        let didAuthenticate = await callbackManager.handleCallback(url: callbackURL, now: startedAt.addingTimeInterval(5))

        XCTAssertTrue(didAuthenticate)
        XCTAssertEqual(callbackManager.userId, "user-123")
        XCTAssertEqual(callbackManager.userEmail, "test@example.com")
        XCTAssertEqual(callbackManager.userDisplayName, "Thomas")

        await loginManager.resume()
        XCTAssertTrue(loginManager.isLoggedIn)
        XCTAssertEqual(loginManager.userId, "user-123")
        XCTAssertEqual(loginManager.userDisplayName, "Thomas")
    }

    func testLegacyCallbackClearsStoredRefreshToken() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let settings = SettingsManager.shared
        settings.refreshToken = "refresh-token"

        let authManager = AuthManager()
        let startedAt = Date(timeIntervalSince1970: 3_000)
        authManager.storePendingAuthState("expected-state", initiatedAt: startedAt)

        let callbackURL = URL(
            string: "resonantmac://auth-callback?state=expected-state&token=opaque-token&userId=user-123"
        )!

        let didAuthenticate = await authManager.handleCallback(url: callbackURL, now: startedAt.addingTimeInterval(5))

        XCTAssertTrue(didAuthenticate)
        XCTAssertNil(authManager.refreshToken)
        XCTAssertNil(settings.refreshToken)
    }

    func testResumeClearsStaleIdentityWhenNoCredentialsRemain() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let settings = SettingsManager.shared
        settings.authToken = nil
        settings.cloudAuthToken = nil
        settings.refreshToken = nil
        settings.userId = "user-123"
        settings.userEmail = "test@example.com"
        settings.userDisplayName = "Thomas"
        settings.userAvatarURL = "https://lh3.googleusercontent.com/a/example=s96-c"

        let authManager = AuthManager()
        await authManager.resume()

        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertNil(authManager.userId)
        XCTAssertNil(authManager.userEmail)
        XCTAssertNil(authManager.userDisplayName)
        XCTAssertNil(authManager.userAvatarURL)
        XCTAssertNil(settings.userId)
        XCTAssertNil(settings.userEmail)
        XCTAssertNil(settings.userDisplayName)
        XCTAssertNil(settings.userAvatarURL)
    }

    func testCallbackPersistsAvatarURLAcrossResumeAndClearsOnLogout() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let startedAt = Date(timeIntervalSince1970: 4_000)
        let authManager = AuthManager()
        authManager.storePendingAuthState("expected-state", initiatedAt: startedAt)

        let avatarURL = "https://lh3.googleusercontent.com/a/example=s96-c"
        var callbackComponents = URLComponents(string: "resonantmac://auth-callback")!
        callbackComponents.queryItems = [
            URLQueryItem(name: "state", value: "expected-state"),
            URLQueryItem(name: "token", value: "opaque-token"),
            URLQueryItem(name: "userId", value: "user-123"),
            URLQueryItem(name: "email", value: "test@gmail.com"),
            URLQueryItem(name: "name", value: "Thomas"),
            URLQueryItem(name: "image", value: avatarURL),
        ]
        let callbackURL = callbackComponents.url!

        let didAuthenticate = await authManager.handleCallback(url: callbackURL, now: startedAt.addingTimeInterval(5))
        XCTAssertTrue(didAuthenticate)
        XCTAssertEqual(authManager.userAvatarURL, avatarURL)
        XCTAssertEqual(SettingsManager.shared.userAvatarURL, avatarURL)

        let resumedManager = AuthManager()
        await resumedManager.resume()
        XCTAssertTrue(resumedManager.isLoggedIn)
        XCTAssertEqual(resumedManager.userAvatarURL, avatarURL)

        resumedManager.logout()
        XCTAssertNil(resumedManager.userAvatarURL)
        XCTAssertNil(SettingsManager.shared.userAvatarURL)
    }

    // MARK: - Cancelled sign-in

    @MainActor
    private final class LookupCounter {
        var count = 0
    }

    private var signInTokens: ConvexAuthTokens {
        ConvexAuthTokens(token: "header.payload.signature", refreshToken: "refresh-token")
    }

    private var signInUser: ConvexAuthUser {
        ConvexAuthUser(_id: "user-123", email: "test@example.com", name: "Thomas")
    }

    /// Closing the sign-in window cancels the attempt. Cancelled before the
    /// current-user lookup, nothing is looked up or stored.
    func testSignInCancelledBeforeCurrentUserLookupStoresNothing() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let lookups = LookupCounter()
        let tokens = signInTokens
        let user = signInUser
        let attempt = Task { @MainActor in
            try await authManager.applyAuthenticatedSession(tokens) { _ in
                lookups.count += 1
                return user
            }
        }
        // The task can't start before this test suspends on the main actor.
        attempt.cancel()

        do {
            try await attempt.value
            XCTFail("a cancelled sign-in completed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(lookups.count, 0)
        assertNotSignedIn(authManager)
    }

    /// Cancelled while the current-user lookup is in flight: the lookup's
    /// answer is discarded and nothing is stored.
    func testSignInCancelledDuringCurrentUserLookupStoresNothing() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let lookups = LookupCounter()
        let tokens = signInTokens
        let user = signInUser
        let attempt = Task { @MainActor in
            try await authManager.applyAuthenticatedSession(tokens) { _ in
                lookups.count += 1
                // The window closes while the lookup is in flight.
                withUnsafeCurrentTask { task in
                    if let task { task.cancel() }
                }
                return user
            }
        }

        do {
            try await attempt.value
            XCTFail("a cancelled sign-in completed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(lookups.count, 1)
        assertNotSignedIn(authManager)
    }

    /// The same path without cancellation signs in and persists the session.
    func testSignInCompletesWhenNotCancelled() async throws {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let user = signInUser
        try await authManager.applyAuthenticatedSession(signInTokens) { _ in user }

        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.userId, "user-123")
        XCTAssertNotNil(authManager.authToken)
        XCTAssertEqual(SettingsManager.shared.userId, "user-123")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-token")
    }

    private func clearStoredAuthSettings() {
        let settings = SettingsManager.shared
        settings.authToken = nil
        settings.cloudAuthToken = nil
        settings.refreshToken = nil
        settings.userId = nil
        settings.userEmail = nil
        settings.userDisplayName = nil
        settings.userAvatarURL = nil
    }

    private func assertNotSignedIn(_ authManager: AuthManager, file: StaticString = #filePath, line: UInt = #line) {
        let settings = SettingsManager.shared
        XCTAssertFalse(authManager.isLoggedIn, file: file, line: line)
        XCTAssertNil(authManager.authToken, file: file, line: line)
        XCTAssertNil(authManager.cloudAuthToken, file: file, line: line)
        XCTAssertNil(authManager.refreshToken, file: file, line: line)
        XCTAssertNil(authManager.userId, file: file, line: line)
        XCTAssertNil(settings.authToken, file: file, line: line)
        XCTAssertNil(settings.cloudAuthToken, file: file, line: line)
        XCTAssertNil(settings.refreshToken, file: file, line: line)
        XCTAssertNil(settings.userId, file: file, line: line)
    }

    // MARK: - Stale refreshes

    /// Holds a suspended call until the test opens it.
    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var isWaiting = false

        func wait() async {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                isWaiting = true
            }
        }

        func open() {
            isWaiting = false
            continuation?.resume()
            continuation = nil
        }
    }

    /// Lets other main-actor work run until `condition` holds.
    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("condition never held", file: file, line: line)
    }

    private func tokens(_ name: String) -> ConvexAuthTokens {
        ConvexAuthTokens(token: "token-\(name)", refreshToken: "refresh-\(name)")
    }

    private func user(_ name: String) -> ConvexAuthUser {
        ConvexAuthUser(_id: "user-\(name)", email: "\(name)@example.com", name: name)
    }

    private struct PendingAuthDefaultsSnapshot {
        let state: Any?
        let startedAt: Any?
        /// The persisted session identity (restored with the auth state).
        let sessionID: Any?
        let sessionUserID: Any?
    }

    private func snapshotPendingAuthDefaults() -> PendingAuthDefaultsSnapshot {
        PendingAuthDefaultsSnapshot(
            state: AppDefaults.suite.object(forKey: "pendingDesktopAuthState"),
            startedAt: AppDefaults.suite.object(forKey: "pendingDesktopAuthStartedAt"),
            sessionID: AppDefaults.suite.object(forKey: AuthManager.persistedSessionIDDefaultsKey),
            sessionUserID: AppDefaults.suite.object(forKey: AuthManager.persistedSessionUserIDDefaultsKey)
        )
    }

    private func restorePendingAuthDefaults(_ snapshot: PendingAuthDefaultsSnapshot) {
        AppDefaults.suite.set(snapshot.state, forKey: "pendingDesktopAuthState")
        AppDefaults.suite.set(snapshot.startedAt, forKey: "pendingDesktopAuthStartedAt")
        AppDefaults.suite.set(snapshot.sessionID, forKey: AuthManager.persistedSessionIDDefaultsKey)
        AppDefaults.suite.set(snapshot.sessionUserID, forKey: AuthManager.persistedSessionUserIDDefaultsKey)
    }

    /// Refresh A is suspended in its user lookup when the user signs out and
    /// signs in as someone else, who starts refresh B. When A resumes it must
    /// not commit, log out, or clear B's handle.
    func testStaleRefreshNeverTouchesAReplacementSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }

        let gateA = Gate()
        let tokensA2 = tokens("a2")
        let refreshA = Task { @MainActor in
            await authManager.refreshSessionIfPossible(
                refreshSession: { _ in tokensA2 },
                currentUser: { _ in
                    await gateA.wait()
                    return userA
                }
            )
        }
        await waitUntil { gateA.isWaiting }
        XCTAssertTrue(authManager.hasActiveRefresh)

        authManager.logout()
        let userB = user("b")
        try await authManager.applyAuthenticatedSession(tokens("b")) { _ in userB }

        let gateB = Gate()
        let tokensB2 = tokens("b2")
        let refreshB = Task { @MainActor in
            await authManager.refreshSessionIfPossible(
                refreshSession: { _ in
                    await gateB.wait()
                    return tokensB2
                },
                currentUser: { _ in userB }
            )
        }
        await waitUntil { gateB.isWaiting }

        gateA.open()
        let refreshedA = await refreshA.value
        XCTAssertFalse(refreshedA)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, "token-b")
        XCTAssertEqual(authManager.refreshToken, "refresh-b")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-b")
        XCTAssertTrue(authManager.hasActiveRefresh, "refresh A left refresh B's handle alone")

        gateB.open()
        let refreshedB = await refreshB.value
        XCTAssertTrue(refreshedB)
        XCTAssertFalse(authManager.hasActiveRefresh)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.refreshToken, "refresh-b2")
    }

    /// Refresh A fails (not a cancellation) after the user signed out and in
    /// again: the new session stays signed in, with no "session expired".
    func testStaleRefreshFailureDoesNotLogOutAReplacementSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }

        let gateA = Gate()
        let tokensA2 = tokens("a2")
        let refreshA = Task { @MainActor in
            await authManager.refreshSessionIfPossible(
                refreshSession: { _ in tokensA2 },
                currentUser: { _ in
                    await gateA.wait()
                    throw URLError(.notConnectedToInternet)
                }
            )
        }
        await waitUntil { gateA.isWaiting }

        authManager.logout()
        let userB = user("b")
        try await authManager.applyAuthenticatedSession(tokens("b")) { _ in userB }

        gateA.open()
        let refreshedA = await refreshA.value
        XCTAssertFalse(refreshedA)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.refreshToken, "refresh-b")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertFalse(authManager.hasActiveRefresh)
    }

    /// A refresh of the current session that genuinely fails still signs out.
    func testRefreshFailureOfTheCurrentSessionLogsOut() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }

        let refreshed = await authManager.refreshSessionIfPossible(
            refreshSession: { _ in throw ConvexAuthRemoteError.missingTokens },
            currentUser: { _ in userA }
        )

        XCTAssertFalse(refreshed)
        XCTAssertFalse(authManager.hasActiveRefresh)
        XCTAssertEqual(authManager.sessionExpiredMessage, "Your session expired. Sign in again.")
        assertNotSignedIn(authManager)
    }

    func testShouldInvalidateSessionAfterRefreshErrorClassification() {
        // Transport, proxy/WAF HTTP, and generic server errors must NOT wipe the session.
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: CancellationError()))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.notConnectedToInternet)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.timedOut)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.networkConnectionLost)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.cannotFindHost)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.dnsLookupFailed)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.badServerResponse)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: URLError(.userAuthenticationRequired)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError(#"{"code":"Unauthorized"}"#, statusCode: 401)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Unauthorized", statusCode: 401)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Bad Gateway", statusCode: 502)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Service Unavailable", statusCode: 503)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Too Many Requests", statusCode: 429)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Invalid auth server response.")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("<!DOCTYPE html><html><body>Access Denied</body></html>", statusCode: 403)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("error code: 1020", statusCode: 403)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.httpError("Bad request", statusCode: 400)))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("[Request ID: abc123] Server Error")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Internal server error")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Function execution timed out")))
        // Non-refresh-token JWT/auth-header infra errors must not wipe the refresh token.
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Could not parse JWT")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("JWT expired")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("InvalidAuthHeader")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Unauthorized")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexError.httpError("HTTP 503")))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexError.serverError("Server Error")))

        // Non-refresh error cases must not be misclassified as refresh rejections.
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.missingCurrentUser))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.invalidCredentials))
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.invalidVerificationCode))

        // Definitive Convex Auth rejections MUST invalidate the session.
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.missingTokens))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.invalidRefreshToken))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Can't parse refresh token: bad")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Invalid refresh token")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Session expired")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Session revoked")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Revoked session")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.serverError("Authenticated account not found")))
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexError.sessionExpired("expired")))
    }

    func testRefreshServerErrorClassificationTreatsMalformedTokenAsTerminalAndWellFormedAsTransient() {
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken("invalid-token"))
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken(""))
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken("only-left|"))
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken("|only-right"))
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken("a|b|c"))
        XCTAssertTrue(ConvexAuthRemoteClient.isMalformedRefreshToken("a b|session"))
        XCTAssertFalse(ConvexAuthRemoteClient.isMalformedRefreshToken("rt_123|sess_456"))

        let malformedError = ConvexAuthRemoteClient.classifyRefreshServerError(
            refreshToken: "invalid-token",
            errorMessage: "[Request ID: req123] Server Error"
        )
        XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: malformedError))

        let wellFormedError = ConvexAuthRemoteClient.classifyRefreshServerError(
            refreshToken: "rt_123|sess_456",
            errorMessage: "[Request ID: req123] Server Error"
        )
        XCTAssertFalse(AuthManager.shouldInvalidateSession(afterRefreshError: wellFormedError))
    }

    func testRefreshResponseDecodingDistinguishesExplicitNullTokensFromShapeDrift() throws {
        // Explicit `{"tokens": null}` is Convex Auth's definitive rejection signal.
        let explicitNullData = Data(#"{"tokens":null}"#.utf8)
        do {
            _ = try ConvexAuthRemoteClient.decodeRefreshTokens(from: explicitNullData)
            XCTFail("Expected missingTokens for explicit tokens:null")
        } catch ConvexAuthRemoteError.missingTokens {
            XCTAssertTrue(AuthManager.shouldInvalidateSession(afterRefreshError: ConvexAuthRemoteError.missingTokens))
        }

        // Absent `"tokens"` key (response-shape drift) must be treated as transient
        // so it never wipes a valid saved refresh token.
        let shapeDriftData = Data(#"{"session":{"id":"sess_1"}}"#.utf8)
        do {
            _ = try ConvexAuthRemoteClient.decodeRefreshTokens(from: shapeDriftData)
            XCTFail("Expected transient error when tokens key is absent")
        } catch let error as ConvexAuthRemoteError {
            XCTAssertFalse(
                AuthManager.shouldInvalidateSession(afterRefreshError: error),
                "Response-shape drift without tokens key must not invalidate the session"
            )
        }

        // Valid token payload decodes cleanly.
        let validData = Data(#"{"tokens":{"token":"h.p.s","refreshToken":"rt_1|sess_1"}}"#.utf8)
        let decoded = try ConvexAuthRemoteClient.decodeRefreshTokens(from: validData)
        XCTAssertEqual(decoded, ConvexAuthTokens(token: "h.p.s", refreshToken: "rt_1|sess_1"))
    }

    func testFallbackAccessTokenToleratesClientClockSkewAndAcceptsConvexAuthAudience() {
        let cloudURL = AppRuntime.appEnvironment.convexCloudURL()
        let expectedIssuer = cloudURL.absoluteString.replacingOccurrences(of: ".convex.cloud", with: ".convex.site")
        let clientNow = Date(timeIntervalSince1970: 1_800_000_000)

        // Client clock fast by 2 hours (server minted exp 1 hour ahead of server time = 1 hour behind client clock).
        let skewedJWT = makeJWT(
            issuer: expectedIssuer,
            subject: "user-a|session-2",
            algorithm: "RS256",
            audience: "convex",
            expiration: Int(clientNow.timeIntervalSince1970) - 3_600
        )
        XCTAssertTrue(
            AuthManager.isUsableFallbackRefreshAccessToken(
                skewedJWT,
                expectedUserID: "user-a",
                expectedConvexCloudURL: cloudURL,
                now: clientNow
            )
        )

        // Tokens expired far beyond clock-skew tolerance (e.g. 2 days ago or epoch 1) remain rejected.
        let staleJWT = makeJWT(
            issuer: expectedIssuer,
            subject: "user-a|session-2",
            algorithm: "RS256",
            audience: "convex",
            expiration: Int(clientNow.timeIntervalSince1970) - (48 * 3_600)
        )
        XCTAssertFalse(
            AuthManager.isUsableFallbackRefreshAccessToken(
                staleJWT,
                expectedUserID: "user-a",
                expectedConvexCloudURL: cloudURL,
                now: clientNow
            )
        )

        // Forward-compatible "convex-auth" audience is accepted.
        let v2AudienceJWT = makeJWT(
            issuer: expectedIssuer,
            subject: "user-a|session-2",
            algorithm: "RS256",
            audience: "convex-auth",
            expiration: Int(clientNow.timeIntervalSince1970) + 3_600
        )
        XCTAssertTrue(
            AuthManager.isUsableFallbackRefreshAccessToken(
                v2AudienceJWT,
                expectedUserID: "user-a",
                expectedConvexCloudURL: cloudURL,
                now: clientNow
            )
        )
    }

    func testTransientRefreshFailurePreservesSessionAndRecoversLater() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let transientErrors: [Error] = [
            URLError(.notConnectedToInternet),
            URLError(.userAuthenticationRequired),
            ConvexAuthRemoteError.httpError(#"{"error":"Proxy auth required"}"#, statusCode: 401),
            ConvexAuthRemoteError.httpError("Service Unavailable", statusCode: 503),
            ConvexAuthRemoteError.serverError("[Request ID: abc] Server Error"),
        ]

        for error in transientErrors {
            let outcome = await authManager.refreshSessionOutcome(
                forSessionID: sessionA,
                refreshSession: { _ in throw error },
                currentUser: { _ in userA }
            )
            XCTAssertEqual(outcome, .transientFailure, "Expected .transientFailure for \(error)")
            XCTAssertTrue(authManager.isLoggedIn)
            XCTAssertEqual(authManager.activeSessionID, sessionA)
            XCTAssertEqual(authManager.userId, "user-a")
            XCTAssertEqual(authManager.refreshToken, "refresh-a")
            XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-a")
            XCTAssertNil(authManager.sessionExpiredMessage)
        }

        let tokensA2 = tokens("a2")
        let recoveredOutcome = await authManager.refreshSessionOutcome(
            forSessionID: sessionA,
            refreshSession: { _ in tokensA2 },
            currentUser: { _ in userA }
        )
        XCTAssertEqual(recoveredOutcome, .refreshed)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionA)
        XCTAssertEqual(authManager.authToken, "token-a2")
        XCTAssertEqual(authManager.refreshToken, "refresh-a2")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-a2")
    }

    func testDefinitiveRefreshRejectionsStillSignOutCurrentSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let terminalErrors: [Error] = [
            ConvexAuthRemoteError.missingTokens,
            ConvexAuthRemoteError.invalidRefreshToken,
            ConvexAuthRemoteError.serverError("Can't parse refresh token: invalid-token"),
            ConvexAuthRemoteError.serverError("Invalid refresh token"),
        ]

        for error in terminalErrors {
            clearStoredAuthSettings()
            let authManager = AuthManager()
            let userA = user("a")
            try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
            let sessionA = try XCTUnwrap(authManager.activeSessionID)

            let outcome = await authManager.refreshSessionOutcome(
                forSessionID: sessionA,
                refreshSession: { _ in throw error },
                currentUser: { _ in userA }
            )
            XCTAssertEqual(outcome, .failed, "Expected .failed for \(error)")
            XCTAssertEqual(authManager.sessionExpiredMessage, "Your session expired. Sign in again.")
            assertNotSignedIn(authManager)
        }
    }

    func testTransientCurrentUserLookupFailureStillPersistsRotatedRefreshTokens() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let expectedIssuer = AppRuntime.appEnvironment.convexCloudURL()
            .absoluteString
            .replacingOccurrences(of: ".convex.cloud", with: ".convex.site")
        let futureExp = Int(Date().timeIntervalSince1970) + 3600
        let validJWT = makeJWT(
            issuer: expectedIssuer,
            subject: "user-a|session-2",
            algorithm: "RS256",
            audience: "convex",
            expiration: futureExp
        )
        let rotatedTokens = ConvexAuthTokens(token: validJWT, refreshToken: "rt_2|session-2")

        // Both transport timeouts AND intermediary/rollout 401s on `currentUser`
        // must preserve the newly rotated refresh token instead of logging out.
        let postRotationErrors: [Error] = [
            URLError(.timedOut),
            ConvexAuthRemoteError.httpError("Unauthorized", statusCode: 401),
            ConvexAuthRemoteError.httpError("Service Unavailable", statusCode: 503),
        ]

        for (index, lookupError) in postRotationErrors.enumerated() {
            let rotated = ConvexAuthTokens(token: validJWT, refreshToken: "rt_\(index + 2)|session-2")
            let outcome = await authManager.refreshSessionOutcome(
                forSessionID: sessionA,
                refreshSession: { _ in rotated },
                currentUser: { _ in throw lookupError }
            )

            XCTAssertEqual(outcome, .refreshed, "Expected .refreshed for \(lookupError)")
            XCTAssertTrue(authManager.isLoggedIn)
            XCTAssertEqual(authManager.activeSessionID, sessionA)
            XCTAssertEqual(authManager.userId, "user-a")
            XCTAssertEqual(authManager.authToken, rotatedTokens.token)
            XCTAssertEqual(authManager.cloudAuthToken, rotatedTokens.token)
            XCTAssertNotNil(ConvexClient.convexBearerToken(from: authManager.cloudAuthToken))
            XCTAssertEqual(authManager.refreshToken, rotated.refreshToken)
            XCTAssertEqual(SettingsManager.shared.authToken, rotatedTokens.token)
            XCTAssertEqual(SettingsManager.shared.refreshToken, rotated.refreshToken)
            XCTAssertNil(authManager.sessionExpiredMessage)
        }
    }

    func testTransientCurrentUserLookupRejectsUnusableOrMismatchedTokens() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let expectedIssuer = AppRuntime.appEnvironment.convexCloudURL()
            .absoluteString
            .replacingOccurrences(of: ".convex.cloud", with: ".convex.site")
        let futureExp = Int(Date().timeIntervalSince1970) + 3600
        let badTokens: [(String, ConvexAuthTokens)] = [
            ("opaque token", ConvexAuthTokens(token: "opaque-token-a2", refreshToken: "rt_opaque|session-2")),
            ("unparseable payload", ConvexAuthTokens(token: "header.not-valid-base64-json.sig", refreshToken: "rt_badjwt|session-2")),
            ("alg none", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-a|session-2", algorithm: "none", audience: "convex", expiration: futureExp),
                refreshToken: "rt_algnone|session-2"
            )),
            ("missing iss", ConvexAuthTokens(
                token: makeJWT(issuer: nil, subject: "user-a|session-2", algorithm: "RS256", audience: "convex", expiration: futureExp),
                refreshToken: "rt_noiss|session-2"
            )),
            ("non-URL iss", ConvexAuthTokens(
                token: makeJWT(issuer: "not a url", subject: "user-a|session-2", algorithm: "RS256", audience: "convex", expiration: futureExp),
                refreshToken: "rt_badiss|session-2"
            )),
            ("wrong iss", ConvexAuthTokens(
                token: makeJWT(issuer: "https://example.invalid", subject: "user-a|session-2", algorithm: "RS256", audience: "convex", expiration: futureExp),
                refreshToken: "rt_wrongiss|session-2"
            )),
            ("wrong sub", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-b|session-2", algorithm: "RS256", audience: "convex", expiration: futureExp),
                refreshToken: "rt_wrongsub|session-2"
            )),
            ("missing aud", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-a|session-2", algorithm: "RS256", audience: nil, expiration: futureExp),
                refreshToken: "rt_noaud|session-2"
            )),
            ("wrong aud", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-a|session-2", algorithm: "RS256", audience: "other", expiration: futureExp),
                refreshToken: "rt_wrongaud|session-2"
            )),
            ("expired exp", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-a|session-2", algorithm: "RS256", audience: "convex", expiration: 1),
                refreshToken: "rt_expired|session-2"
            )),
            ("missing exp", ConvexAuthTokens(
                token: makeJWT(issuer: expectedIssuer, subject: "user-a|session-2", algorithm: "RS256", audience: "convex", expiration: nil),
                refreshToken: "rt_noexp|session-2"
            )),
        ]

        for (label, candidate) in badTokens {
            let outcome = await authManager.refreshSessionOutcome(
                forSessionID: sessionA,
                refreshSession: { _ in candidate },
                currentUser: { _ in throw URLError(.timedOut) }
            )

            XCTAssertEqual(outcome, .transientFailure, "Expected .transientFailure for \(label)")
            XCTAssertTrue(authManager.isLoggedIn, "Session dropped for \(label)")
            XCTAssertEqual(authManager.activeSessionID, sessionA)
            XCTAssertEqual(authManager.userId, "user-a")
            XCTAssertEqual(authManager.refreshToken, "refresh-a")
            XCTAssertNil(authManager.sessionExpiredMessage)
        }
    }

    func testDefinitiveCurrentUserRejectionAfterRefreshSignsOut() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let tokensA2 = tokens("a2")
        let outcome = await authManager.refreshSessionOutcome(
            forSessionID: sessionA,
            refreshSession: { _ in tokensA2 },
            currentUser: { _ in throw ConvexAuthRemoteError.missingCurrentUser }
        )

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(authManager.sessionExpiredMessage, "Your session expired. Sign in again.")
        assertNotSignedIn(authManager)
    }

    // MARK: - Overlapping OAuth attempts

    /// A browser session that only records what the auth manager asks of it.
    @MainActor
    private final class StubAuthSession: AuthSessionControlling {
        private let completion: @MainActor (URL?, (any Error)?) -> Void
        private(set) var startCount = 0
        private(set) var cancelCount = 0

        init(completion: @escaping @MainActor (URL?, (any Error)?) -> Void) {
            self.completion = completion
        }

        func start() -> Bool {
            startCount += 1
            return true
        }

        /// Like the system session: cancelling reports back through the completion.
        func cancel() {
            cancelCount += 1
            completion(nil, CancellationError())
        }

        /// The browser returned to the app.
        func deliverCallback(_ url: URL) {
            completion(url, nil)
        }
    }

    @MainActor
    private final class StubAuthSessions {
        var all: [StubAuthSession] = []
    }

    /// Installs stub sessions and returns a way to start OAuth attempts that
    /// wait in the (stub) browser.
    private func makeOAuthAttempts(on authManager: AuthManager) -> (StubAuthSessions, @MainActor () -> Task<Void, Error>) {
        let sessions = StubAuthSessions()
        authManager.makeAuthSession = { _, _, completion in
            let session = StubAuthSession(completion: completion)
            sessions.all.append(session)
            return session
        }
        let start: @MainActor () -> Task<Void, Error> = {
            Task { @MainActor in
                try await authManager.signInWithOAuthUsingAuthenticationSession(
                    provider: .google,
                    startOAuthSignIn: { _, _ in
                        ConvexOAuthStart(redirectURL: URL(string: "https://auth.resonant.test/oauth")!, verifier: "verifier")
                    },
                    completeOAuthSignIn: { _, _ in throw URLError(.badServerResponse) },
                    currentUser: { _ in throw URLError(.badServerResponse) }
                )
            }
        }
        return (sessions, start)
    }

    /// Attempt A is abandoned while attempt B is in the browser: A cancels
    /// only its own session and leaves B's session and pending state alone.
    func testAbandonedOAuthAttemptLeavesTheNewerAttemptAlone() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let authManager = AuthManager()
        let (sessions, startAttempt) = makeOAuthAttempts(on: authManager)

        let attemptA = startAttempt()
        await waitUntil { sessions.all.count == 1 }
        let stateA = authManager.activePendingAuthState()
        let attemptB = startAttempt()
        await waitUntil { sessions.all.count == 2 }
        let stateB = authManager.activePendingAuthState()
        let sessionA = sessions.all[0]
        let sessionB = sessions.all[1]
        XCTAssertNotNil(stateA)
        XCTAssertNotNil(stateB)
        XCTAssertNotEqual(stateA, stateB)
        XCTAssertTrue(authManager.authSession === sessionB)

        attemptA.cancel()
        do {
            try await attemptA.value
            XCTFail("the abandoned attempt completed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        XCTAssertEqual(sessionA.cancelCount, 1)
        XCTAssertEqual(sessionB.cancelCount, 0)
        XCTAssertEqual(sessionB.startCount, 1)
        XCTAssertTrue(authManager.authSession === sessionB, "B still owns the browser session")
        XCTAssertEqual(authManager.activePendingAuthState(), stateB, "B's pending state survived")

        attemptB.cancel()
        _ = try? await attemptB.value
        XCTAssertEqual(sessionB.cancelCount, 1)
        XCTAssertNil(authManager.authSession)
        XCTAssertNil(authManager.activePendingAuthState())
    }

    /// An attempt cancelled before its browser opens creates no session and
    /// leaves `authSession` alone.
    func testOAuthAttemptCancelledBeforeTheBrowserOpensStartsNoSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let authManager = AuthManager()
        let (sessions, startAttempt) = makeOAuthAttempts(on: authManager)

        let attempt = startAttempt()
        attempt.cancel() // before it runs: the test holds the main actor
        do {
            try await attempt.value
            XCTFail("a cancelled attempt completed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(sessions.all.isEmpty)
        XCTAssertNil(authManager.authSession)
        XCTAssertNil(authManager.activePendingAuthState(), "its own pending state is cleared")
    }

    func testClearingPendingStateOnlyClearsTheMatchingAttempt() {
        let pending = snapshotPendingAuthDefaults()
        defer { restorePendingAuthDefaults(pending) }

        let authManager = AuthManager()
        authManager.storePendingAuthState("state-b")
        authManager.clearPendingAuthState(ifMatching: "state-a")
        XCTAssertEqual(authManager.activePendingAuthState(), "state-b")
        XCTAssertEqual(AuthManager().activePendingAuthState(), "state-b", "the persisted state survives too")
        authManager.clearPendingAuthState(ifMatching: "state-b")
        XCTAssertNil(authManager.activePendingAuthState())
    }

    // MARK: - Session identity

    func testSessionIDFollowsSignInRefreshAndLogout() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        XCTAssertNil(authManager.activeSessionID)
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let tokensA2 = tokens("a2")
        let outcome = await authManager.refreshSessionOutcome(
            forSessionID: sessionA,
            refreshSession: { _ in tokensA2 },
            currentUser: { _ in userA }
        )
        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(authManager.activeSessionID, sessionA, "a refresh keeps the session's identity")

        XCTAssertFalse(authManager.logoutIfCurrentSession(id: UUID()), "another session's work can't sign this one out")
        XCTAssertFalse(authManager.logoutIfCurrentSession(id: nil))
        XCTAssertTrue(authManager.isLoggedIn)

        let userB = user("b")
        try await authManager.applyAuthenticatedSession(tokens("b")) { _ in userB }
        let sessionB = try XCTUnwrap(authManager.activeSessionID)
        XCTAssertNotEqual(sessionB, sessionA, "a new sign-in is a new session")
        let staleOutcome = await authManager.refreshSessionOutcome(forSessionID: sessionA)
        XCTAssertEqual(staleOutcome, .superseded)

        XCTAssertTrue(authManager.logoutIfCurrentSession(id: sessionB, sessionExpiredMessage: "expired"))
        XCTAssertNil(authManager.activeSessionID)
        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertEqual(authManager.sessionExpiredMessage, "expired")
    }

    // MARK: - Legacy callback vs. a stale refresh

    private func legacyCallbackURL(state: String, token: String, userId: String) -> URL {
        URL(string: "resonantmac://auth-callback?state=\(state)&token=\(token)&userId=\(userId)")!
    }

    /// Refresh A is suspended when the legacy callback signs in user B. A's
    /// tokens arrive afterwards: A is superseded and B is untouched.
    func testRefreshFromBeforeALegacyCallbackNeverOverwritesTheNewSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)

        let gateA = Gate()
        let tokensA2 = tokens("a2")
        let refreshA = Task { @MainActor in
            await authManager.refreshSessionOutcome(
                forSessionID: sessionA,
                refreshSession: { _ in
                    await gateA.wait()
                    return tokensA2
                },
                currentUser: { _ in userA }
            )
        }
        await waitUntil { gateA.isWaiting }

        authManager.storePendingAuthState("state-b")
        let didAuthenticate = await authManager.handleCallback(url: legacyCallbackURL(state: "state-b", token: "opaque-b", userId: "user-b"))
        XCTAssertTrue(didAuthenticate)
        let sessionB = try XCTUnwrap(authManager.activeSessionID)
        XCTAssertNotEqual(sessionB, sessionA)
        XCTAssertFalse(authManager.hasActiveRefresh, "the callback ended refresh A's hold")

        gateA.open()
        let outcomeA = await refreshA.value
        XCTAssertEqual(outcomeA, .superseded)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionB)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, "opaque-b")
        XCTAssertNil(authManager.refreshToken)
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertEqual(SettingsManager.shared.authToken, "opaque-b")
    }

    /// Refresh A fails (not a cancellation) after the legacy callback signed
    /// in user B: B stays signed in, with no "session expired".
    func testRefreshFailureFromBeforeALegacyCallbackDoesNotSignOutTheNewSession() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }

        let gateA = Gate()
        let refreshA = Task { @MainActor in
            await authManager.refreshSessionIfPossible(
                refreshSession: { _ in
                    await gateA.wait()
                    throw URLError(.notConnectedToInternet)
                },
                currentUser: { _ in userA }
            )
        }
        await waitUntil { gateA.isWaiting }

        authManager.storePendingAuthState("state-b")
        let didAuthenticate = await authManager.handleCallback(url: legacyCallbackURL(state: "state-b", token: "opaque-b", userId: "user-b"))
        XCTAssertTrue(didAuthenticate)

        gateA.open()
        let refreshedA = await refreshA.value
        XCTAssertFalse(refreshedA)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertNotNil(authManager.activeSessionID)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, "opaque-b")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
    }

    // MARK: - Interactive attempt ownership

    @MainActor
    private final class CallCounter {
        var count = 0
    }

    private func nativeCallbackURL(state: String) -> URL {
        var components = URLComponents(url: AuthManager.nativeOAuthCallbackURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code", value: "code-123"),
        ]
        return components.url!
    }

    /// An OAuth attempt against stub network calls; each hook may suspend.
    private func startOAuthAttempt(
        on authManager: AuthManager,
        startCalls: CallCounter? = nil,
        beforeStart: (@MainActor () async -> Void)? = nil,
        beforeComplete: (@MainActor () async -> Void)? = nil,
        beforeCurrentUser: (@MainActor () async -> Void)? = nil
    ) -> Task<Void, Error> {
        Task { @MainActor in
            try await authManager.signInWithOAuthUsingAuthenticationSession(
                provider: .google,
                startOAuthSignIn: { _, _ in
                    startCalls?.count += 1
                    await beforeStart?()
                    return ConvexOAuthStart(redirectURL: URL(string: "https://auth.resonant.test/oauth")!, verifier: "verifier")
                },
                completeOAuthSignIn: { _, _ in
                    await beforeComplete?()
                    return ConvexAuthTokens(token: "token-oauth", refreshToken: "refresh-oauth")
                },
                currentUser: { _ in
                    await beforeCurrentUser?()
                    return ConvexAuthUser(_id: "user-oauth", email: nil, name: nil)
                }
            )
        }
    }

    private func installStubSessions(on authManager: AuthManager) -> StubAuthSessions {
        let sessions = StubAuthSessions()
        authManager.makeAuthSession = { _, _, completion in
            let session = StubAuthSession(completion: completion)
            sessions.all.append(session)
            return session
        }
        return sessions
    }

    private func assertCancelled(_ attempt: Task<Void, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await attempt.value
            XCTFail("the attempt completed", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    /// Cancelled before it runs: no network call, no pending state written.
    func testCancelledOAuthAttemptWritesNoPendingState() async {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        AppDefaults.suite.removeObject(forKey: "pendingDesktopAuthState")
        AppDefaults.suite.removeObject(forKey: "pendingDesktopAuthStartedAt")

        let authManager = AuthManager()
        let sessions = installStubSessions(on: authManager)
        let startCalls = CallCounter()
        let attempt = startOAuthAttempt(on: authManager, startCalls: startCalls)
        attempt.cancel() // before it runs: the test holds the main actor

        await assertCancelled(attempt)
        XCTAssertEqual(startCalls.count, 0)
        XCTAssertTrue(sessions.all.isEmpty)
        XCTAssertNil(authManager.activePendingAuthState())
        XCTAssertNil(AppDefaults.suite.object(forKey: "pendingDesktopAuthState"))
        XCTAssertNil(AppDefaults.suite.object(forKey: "pendingDesktopAuthStartedAt"))
    }

    /// Attempt A is still starting when attempt B opens its browser. When A's
    /// start returns, A stops without a browser session of its own and leaves
    /// B's session and state alone.
    func testSupersededOAuthAttemptNeverOpensABrowser() async {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let authManager = AuthManager()
        let sessions = installStubSessions(on: authManager)
        let gateA = Gate()
        let attemptA = startOAuthAttempt(on: authManager, beforeStart: { await gateA.wait() })
        await waitUntil { gateA.isWaiting }

        let attemptB = startOAuthAttempt(on: authManager)
        await waitUntil { sessions.all.count == 1 }
        let sessionB = sessions.all[0]
        let stateB = authManager.activePendingAuthState()

        gateA.open()
        await assertCancelled(attemptA)
        XCTAssertEqual(sessions.all.count, 1, "A created no browser session")
        XCTAssertTrue(authManager.authSession === sessionB)
        XCTAssertEqual(sessionB.cancelCount, 0)
        XCTAssertEqual(authManager.activePendingAuthState(), stateB)
        XCTAssertFalse(authManager.isLoggedIn)

        attemptB.cancel()
        _ = try? await attemptB.value
    }

    /// Attempt A got its callback and is exchanging the code when attempt B
    /// opens its browser: A stops and leaves B's session and state alone.
    func testOAuthAttemptReplacedDuringCodeExchangeCommitsNothing() async {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let sessions = installStubSessions(on: authManager)
        let completeGate = Gate()
        let attemptA = startOAuthAttempt(on: authManager, beforeComplete: { await completeGate.wait() })
        await waitUntil { sessions.all.count == 1 }
        let stateA = authManager.activePendingAuthState() ?? ""
        XCTAssertFalse(stateA.isEmpty)
        sessions.all[0].deliverCallback(nativeCallbackURL(state: stateA))
        await waitUntil { completeGate.isWaiting }

        let attemptB = startOAuthAttempt(on: authManager)
        await waitUntil { sessions.all.count == 2 }
        let sessionB = sessions.all[1]
        let stateB = authManager.activePendingAuthState()

        completeGate.open()
        await assertCancelled(attemptA)
        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertNil(authManager.authToken)
        XCTAssertNil(SettingsManager.shared.userId)
        XCTAssertTrue(authManager.authSession === sessionB)
        XCTAssertEqual(sessionB.cancelCount, 0)
        XCTAssertEqual(authManager.activePendingAuthState(), stateB)

        attemptB.cancel()
        _ = try? await attemptB.value
    }

    /// Attempt A is confirming the user when the user signs out (A's task is
    /// not cancelled): A commits nothing.
    func testOAuthAttemptSignedOutDuringUserLookupCommitsNothing() async {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let sessions = installStubSessions(on: authManager)
        let userGate = Gate()
        let attemptA = startOAuthAttempt(on: authManager, beforeCurrentUser: { await userGate.wait() })
        await waitUntil { sessions.all.count == 1 }
        let stateA = authManager.activePendingAuthState() ?? ""
        sessions.all[0].deliverCallback(nativeCallbackURL(state: stateA))
        await waitUntil { userGate.isWaiting }

        authManager.logout()
        userGate.open()
        await assertCancelled(attemptA)
        assertNotSignedIn(authManager)
        XCTAssertNil(authManager.activeSessionID)
    }

    /// Attempt A is confirming the user when user B signs in another way:
    /// A commits nothing and B's session is untouched.
    func testOAuthAttemptReplacedDuringUserLookupLeavesTheNewSessionAlone() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let sessions = installStubSessions(on: authManager)
        let userGate = Gate()
        let attemptA = startOAuthAttempt(on: authManager, beforeCurrentUser: { await userGate.wait() })
        await waitUntil { sessions.all.count == 1 }
        let stateA = authManager.activePendingAuthState() ?? ""
        sessions.all[0].deliverCallback(nativeCallbackURL(state: stateA))
        await waitUntil { userGate.isWaiting }

        let userB = user("b")
        let attemptB = try authManager.beginInteractiveAuthAttempt()
        try await authManager.applyAuthenticatedSession(tokens("b"), expectedInteractiveAttemptID: attemptB) { _ in userB }
        let sessionB = authManager.activeSessionID

        userGate.open()
        await assertCancelled(attemptA)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionB)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, "token-b")
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-b")
    }

    // MARK: - Email steps and stale pending state

    /// A legacy browser sign-in for A left its pending state; then the user
    /// signs in with a password as B. A's late callback must not sign A in.
    func testNewSignInRetiresAStaleLegacyPendingState() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        authManager.storePendingAuthState("state-a")

        let passwordGate = Gate()
        let tokensB = tokens("b")
        let userB = user("b")
        authManager.signInWithPasswordOverride = { _, _ in
            await passwordGate.wait()
            return .signedIn(tokensB)
        }
        authManager.currentUserOverride = { _ in userB }
        let signInB = Task { @MainActor in
            try await authManager.signInWithEmail(email: "b@example.com", password: "password")
        }
        await waitUntil { passwordGate.isWaiting }
        XCTAssertNil(authManager.activePendingAuthState(), "B's sign-in retired A's pending state")

        let didAuthenticateA = await authManager.handleCallback(url: legacyCallbackURL(state: "state-a", token: "opaque-a", userId: "user-a"))
        XCTAssertFalse(didAuthenticateA)
        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertNil(authManager.userId)

        passwordGate.open()
        let result = try await signInB.value
        XCTAssertEqual(result, .signedIn)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertNotNil(authManager.activeSessionID)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, "token-b")
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-b")
    }

    /// Cancelled before they run, the code-sending steps call nothing and
    /// change nothing.
    func testCancelledCodeRequestsSendNothing() async {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let authManager = AuthManager()
        let sends = CallCounter()
        authManager.sendSignInCodeOverride = { _ in sends.count += 1 }
        authManager.resendEmailVerificationCodeOverride = { _ in sends.count += 1 }
        authManager.sessionExpiredMessage = "previous message"

        let send = Task { @MainActor in try await authManager.sendSignInCode(email: "a@example.com") }
        send.cancel() // before it runs: the test holds the main actor
        await assertCancelled(send)

        let resend = Task { @MainActor in try await authManager.resendEmailVerificationCode(email: "a@example.com") }
        resend.cancel()
        await assertCancelled(resend)

        XCTAssertEqual(sends.count, 0)
        XCTAssertEqual(authManager.sessionExpiredMessage, "previous message", "a cancelled call changes nothing")
        XCTAssertNil(authManager.activeInteractiveAttemptID)
    }

    /// The password step comes back with "verify your email" after the user
    /// started something else (or signed out): it throws instead.
    func testSupersededPasswordStepDoesNotAskForVerification() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        for supersedeBySigningOut in [false, true] {
            let authManager = AuthManager()
            let passwordGate = Gate()
            authManager.signInWithPasswordOverride = { _, _ in
                await passwordGate.wait()
                return .needsEmailVerification
            }
            let signIn = Task { @MainActor in
                try await authManager.signInWithEmail(email: "a@example.com", password: "password")
            }
            await waitUntil { passwordGate.isWaiting }

            if supersedeBySigningOut {
                authManager.logout()
            } else {
                _ = try authManager.beginInteractiveAuthAttempt()
            }
            passwordGate.open()

            do {
                let result = try await signIn.value
                XCTFail("superseded password step returned \(result)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertFalse(authManager.isLoggedIn)
        }
    }

    /// The code request is still out when the user starts something else:
    /// it throws instead of reporting the code as sent.
    func testSupersededCodeRequestThrows() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        let authManager = AuthManager()
        let sendGate = Gate()
        let sends = CallCounter()
        authManager.sendSignInCodeOverride = { _ in
            sends.count += 1
            await sendGate.wait()
        }
        let send = Task { @MainActor in try await authManager.sendSignInCode(email: "a@example.com") }
        await waitUntil { sendGate.isWaiting }

        let newerAttempt = try authManager.beginInteractiveAuthAttempt()
        sendGate.open()

        await assertCancelled(send)
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(authManager.activeInteractiveAttemptID, newerAttempt, "the newer attempt is untouched")
    }

    // MARK: - Superseded steps report cancellation, not their stale error

    private enum EmailStep: CaseIterable {
        case password, verifyEmail, resendVerification, sendCode, verifyCode
    }

    /// Each email step's remote call fails ("Invalid password") only after a
    /// newer attempt started or the user signed out: the caller sees
    /// `CancellationError`, never the stale error, and the newer attempt is
    /// left alone.
    func testSupersededEmailStepsThrowCancellationNotTheirStaleError() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        for step in EmailStep.allCases {
            for supersedeBySigningOut in [false, true] {
                let authManager = AuthManager()
                let gate = Gate()
                let stale = ConvexAuthRemoteError.serverError("Invalid password")
                authManager.signInWithPasswordOverride = { _, _ in await gate.wait(); throw stale }
                authManager.verifyEmailCodeOverride = { _, _ in await gate.wait(); throw stale }
                authManager.resendEmailVerificationCodeOverride = { _ in await gate.wait(); throw stale }
                authManager.sendSignInCodeOverride = { _ in await gate.wait(); throw stale }
                authManager.verifySignInCodeOverride = { _, _ in await gate.wait(); throw stale }

                let run = Task { @MainActor in
                    switch step {
                    case .password:
                        _ = try await authManager.signInWithEmail(email: "a@example.com", password: "password")
                    case .verifyEmail:
                        try await authManager.verifyEmailCode(email: "a@example.com", code: "123456")
                    case .resendVerification:
                        try await authManager.resendEmailVerificationCode(email: "a@example.com")
                    case .sendCode:
                        try await authManager.sendSignInCode(email: "a@example.com")
                    case .verifyCode:
                        try await authManager.verifySignInCode(email: "a@example.com", code: "123456")
                    }
                }
                await waitUntil { gate.isWaiting }

                var newerAttempt: UUID?
                if supersedeBySigningOut {
                    authManager.logout()
                } else {
                    newerAttempt = try authManager.beginInteractiveAuthAttempt()
                }
                gate.open()

                do {
                    try await run.value
                    XCTFail("\(step) completed after it was superseded")
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(step) (signed out: \(supersedeBySigningOut)) surfaced \(error)")
                }
                XCTAssertEqual(authManager.activeInteractiveAttemptID, newerAttempt, "\(step): the newer attempt is untouched")
                XCTAssertFalse(authManager.isLoggedIn)
            }
        }
    }

    /// Control: the same error for the attempt that is still current reaches
    /// the caller as itself.
    func testCurrentEmailStepReportsItsError() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let authManager = AuthManager()
        authManager.signInWithPasswordOverride = { _, _ in throw ConvexAuthRemoteError.serverError("Invalid password") }
        do {
            _ = try await authManager.signInWithEmail(email: "a@example.com", password: "password")
            XCTFail("signed in with a failing password step")
        } catch {
            guard case ConvexAuthRemoteError.serverError(let message) = error else {
                return XCTFail("expected the server error, got \(error)")
            }
            XCTAssertEqual(message, "Invalid password")
        }
        XCTAssertNil(authManager.activeInteractiveAttemptID)
    }

    /// The current-user lookup fails only after the sign-in was superseded
    /// (sign-out, a newer attempt) or, for a refresh, after the session
    /// changed: `CancellationError`, not the lookup's error.
    func testSupersededUserLookupThrowsCancellationNotItsStaleError() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        enum Supersede: CaseIterable { case signOut, newerAttempt, sessionChange }
        for supersede in Supersede.allCases {
            let authManager = AuthManager()
            let gate = Gate()
            let attemptID = try authManager.beginInteractiveAuthAttempt()
            let generation = authManager.sessionGeneration
            let isRefresh = supersede == .sessionChange
            let lookup = Task { @MainActor in
                try await authManager.applyAuthenticatedSession(
                    self.tokens("a"),
                    expectedSessionGeneration: isRefresh ? generation : nil,
                    expectedInteractiveAttemptID: isRefresh ? nil : attemptID
                ) { _ in
                    await gate.wait()
                    throw ConvexAuthRemoteError.serverError("Server error")
                }
            }
            await waitUntil { gate.isWaiting }

            switch supersede {
            case .signOut, .sessionChange:
                authManager.logout()
            case .newerAttempt:
                _ = try authManager.beginInteractiveAuthAttempt()
            }
            gate.open()

            do {
                try await lookup.value
                XCTFail("\(supersede): the lookup completed")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(supersede) surfaced \(error)")
            }
            assertNotSignedIn(authManager)
        }
    }

    /// Control: a lookup failure for a sign-in that is still current is
    /// reported as itself.
    func testCurrentUserLookupFailureIsReported() async throws {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let attemptID = try authManager.beginInteractiveAuthAttempt()
        do {
            try await authManager.applyAuthenticatedSession(tokens("a"), expectedInteractiveAttemptID: attemptID) { _ in
                throw ConvexAuthRemoteError.serverError("Server error")
            }
            XCTFail("signed in without a user")
        } catch {
            XCTAssertTrue(error is ConvexAuthRemoteError, "\(error)")
        }
        assertNotSignedIn(authManager)
    }

    /// The native OAuth start fails (with an error that would otherwise send
    /// it to the loopback fallback) only after a newer attempt began: the
    /// attempt throws `CancellationError`, so no fallback and no stale error,
    /// whether it owns its attempt or continues the caller's.
    func testSupersededOAuthStartFailureThrowsCancellation() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }

        for continuesCallersAttempt in [false, true] {
            let authManager = AuthManager()
            let sessions = installStubSessions(on: authManager)
            let gate = Gate()
            let callersAttempt = continuesCallersAttempt ? try authManager.beginInteractiveAuthAttempt() : nil
            let attempt = Task { @MainActor in
                try await authManager.signInWithOAuthUsingAuthenticationSession(
                    provider: .google,
                    attemptID: callersAttempt,
                    startOAuthSignIn: { _, _ in
                        await gate.wait()
                        throw ConvexAuthRemoteError.serverError("Invalid redirect URI")
                    },
                    completeOAuthSignIn: { _, _ in ConvexAuthTokens(token: "token-oauth", refreshToken: "refresh-oauth") },
                    currentUser: { _ in ConvexAuthUser(_id: "user-oauth", email: nil, name: nil) }
                )
            }
            await waitUntil { gate.isWaiting }
            let newerAttempt = try authManager.beginInteractiveAuthAttempt()
            gate.open()

            await assertCancelled(attempt)
            XCTAssertEqual(authManager.activeInteractiveAttemptID, newerAttempt, "the newer attempt is untouched")
            XCTAssertTrue(sessions.all.isEmpty, "no browser opened")
            XCTAssertFalse(authManager.isLoggedIn)
        }
    }

    // MARK: - Loopback listener start

    /// A listener the test drives by hand: no socket.
    @MainActor
    private final class FakeLoopbackListener: LoopbackListener {
        var port: UInt16?
        private(set) var startCount = 0
        private(set) var cancelCount = 0
        private var stateUpdateHandler: (@Sendable (NWListener.State) -> Void)?

        init(port: UInt16) {
            self.port = port
        }

        func start(
            stateUpdateHandler: @escaping @Sendable (NWListener.State) -> Void,
            newConnectionHandler: @escaping @Sendable (NWConnection) -> Void
        ) {
            startCount += 1
            self.stateUpdateHandler = stateUpdateHandler
        }

        func cancel() {
            // Keeps the handler, so the test can deliver a late update the
            // way a real listener's queue might.
            cancelCount += 1
        }

        func send(_ state: NWListener.State) {
            stateUpdateHandler?(state)
        }
    }

    @MainActor
    private final class FakeListeners {
        private(set) var made: [FakeLoopbackListener] = []

        func make() -> FakeLoopbackListener {
            let listener = FakeLoopbackListener(port: UInt16(50_000 + made.count))
            made.append(listener)
            return listener
        }
    }

    private func makeLoopbackServer() -> (LoopbackRedirectServer, FakeListeners) {
        let listeners = FakeListeners()
        let server = LoopbackRedirectServer(makeListener: { _ in listeners.make() })
        return (server, listeners)
    }

    /// Lets queued main-actor work (late listener updates) run.
    private func drainMainActor() async {
        for _ in 0..<50 { await Task.yield() }
    }

    func testLoopbackStartReturnsTheCallbackURLWhenReady() async throws {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }

        listeners.made[0].send(.ready)
        let url = try await start.value
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:50000/auth/callback?state=state-1")

        // A second `.ready` from the same listener resumes nothing.
        listeners.made[0].send(.ready)
        await drainMainActor()
        server.cancel()
    }

    /// `cancel()` while `start` waits for the listener: `start` throws
    /// `CancellationError` at once, and the listener's late `.ready` is
    /// ignored (no crash, no second resume).
    func testLoopbackCancelDuringStartThrowsCancellationAndIgnoresLateReady() async throws {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }

        server.cancel()
        do {
            let url = try await start.value
            XCTFail("start returned \(url) after cancel")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(listeners.made[0].cancelCount, 1)

        listeners.made[0].send(.ready)
        await drainMainActor()

        // The server still works for the next attempt.
        let next = Task { @MainActor in try await server.start(expectedState: "state-2") }
        await waitUntil { listeners.made.count == 2 && listeners.made[1].startCount == 1 }
        listeners.made[1].send(.ready)
        let url = try await next.value
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:50001/auth/callback?state=state-2")
        server.cancel()
    }

    /// The task running `start` is cancelled while it waits for the
    /// listener: `start` throws `CancellationError` without waiting for
    /// `.ready`, and a late `.ready` is ignored.
    func testLoopbackStartTaskCancelledBeforeReadyThrowsCancellation() async throws {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }

        start.cancel()
        do {
            let url = try await start.value
            XCTFail("start returned \(url) after its task was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(listeners.made[0].cancelCount, 1, "the listener was stopped")

        listeners.made[0].send(.ready)
        await drainMainActor()
    }

    /// Cancelled before `start` runs: it throws `CancellationError` and never
    /// starts listening.
    func testLoopbackStartInAnAlreadyCancelledTaskNeverListens() async {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        start.cancel() // before it runs: the test holds the main actor

        do {
            let url = try await start.value
            XCTFail("start returned \(url) in a cancelled task")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(listeners.made.first?.startCount ?? 0, 0, "never listened")
        await drainMainActor()
    }

    /// A newer `start` replaces one still waiting: the older one throws
    /// `CancellationError`, and its listener's late `.ready` never answers
    /// the newer one.
    func testLoopbackNewerStartEndsTheOlderAndIgnoresItsListener() async throws {
        let (server, listeners) = makeLoopbackServer()
        let first = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }
        let second = Task { @MainActor in try await server.start(expectedState: "state-2") }
        await waitUntil { listeners.made.count == 2 && listeners.made[1].startCount == 1 }

        do {
            let url = try await first.value
            XCTFail("the replaced start returned \(url)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        listeners.made[0].send(.ready)
        await drainMainActor()
        listeners.made[1].send(.ready)
        let url = try await second.value
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:50001/auth/callback?state=state-2")
        server.cancel()
    }

    /// A listener that fails to start reports the failure.
    func testLoopbackListenerFailureFailsStart() async {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }

        listeners.made[0].send(.failed(.posix(.EADDRINUSE)))
        do {
            let url = try await start.value
            XCTFail("start returned \(url) for a failed listener")
        } catch {
            guard case LoopbackRedirectServer.ServerError.listenerFailed = error else {
                return XCTFail("expected listenerFailed, got \(error)")
            }
        }
        XCTAssertEqual(listeners.made[0].cancelCount, 1)
    }

    // MARK: - Loopback listener ending before or during the wait

    /// Starts the server and brings its listener to `.ready`.
    private func readyLoopbackServer() async throws -> (LoopbackRedirectServer, FakeLoopbackListener) {
        let (server, listeners) = makeLoopbackServer()
        let start = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }
        listeners.made[0].send(.ready)
        _ = try await start.value
        return (server, listeners.made[0])
    }

    private func assertWaitFails(
        _ server: LoopbackRedirectServer,
        matching isExpected: (Error) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            let url = try await server.waitForCallback(timeout: 180)
            XCTFail("the wait returned \(url)", file: file, line: line)
        } catch {
            XCTAssertTrue(isExpected(error), "unexpected \(error)", file: file, line: line)
        }
    }

    private static func isListenerFailed(_ error: Error) -> Bool {
        if case LoopbackRedirectServer.ServerError.listenerFailed = error { return true }
        return false
    }

    private static func isServerCancelled(_ error: Error) -> Bool {
        if case LoopbackRedirectServer.ServerError.cancelled = error { return true }
        return false
    }

    /// The listener fails after `start` returned but before anyone waits:
    /// the wait fails at once with that failure instead of hanging.
    func testLoopbackFailureAfterReadyFailsSubsequentWaitImmediately() async throws {
        let (server, listener) = try await readyLoopbackServer()
        listener.send(.failed(.posix(.ECONNABORTED)))
        await drainMainActor()

        await assertWaitFails(server, matching: Self.isListenerFailed)
        XCTAssertEqual(listener.cancelCount, 1, "the failed listener was stopped")
    }

    /// `cancel()` after `start` returned but before anyone waits: the wait
    /// fails at once with `ServerError.cancelled`.
    func testLoopbackCancelAfterReadyFailsSubsequentWaitImmediately() async throws {
        let (server, listener) = try await readyLoopbackServer()
        server.cancel()

        await assertWaitFails(server, matching: Self.isServerCancelled)
        XCTAssertEqual(listener.cancelCount, 1)
    }

    /// The listener fails while the wait is pending: the wait ends at once
    /// with that failure.
    func testLoopbackFailureWhileWaitingFailsPendingWaitImmediately() async throws {
        let (server, listener) = try await readyLoopbackServer()
        let wait = Task { @MainActor in try await server.waitForCallback(timeout: 180) }
        await drainMainActor() // the wait is pending

        listener.send(.failed(.posix(.ECONNABORTED)))
        do {
            let url = try await wait.value
            XCTFail("the wait returned \(url)")
        } catch {
            XCTAssertTrue(Self.isListenerFailed(error), "unexpected \(error)")
        }
        XCTAssertEqual(listener.cancelCount, 1)
    }

    /// The task waiting for the callback is cancelled: the wait ends now with
    /// `CancellationError`, not at the timeout.
    func testLoopbackWaitEndsWhenItsTaskIsCancelled() async throws {
        let (server, _) = try await readyLoopbackServer()
        let wait = Task { @MainActor in try await server.waitForCallback(timeout: 180) }
        await drainMainActor()

        wait.cancel()
        do {
            let url = try await wait.value
            XCTFail("the wait returned \(url)")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        server.cancel()
    }

    /// A failure kept from one listener never fails the next `start`'s wait.
    func testLoopbackNewStartClearsTheLastListenersFailure() async throws {
        let (server, listeners) = makeLoopbackServer()
        let first = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }
        listeners.made[0].send(.ready)
        _ = try await first.value
        listeners.made[0].send(.failed(.posix(.ECONNABORTED)))
        await drainMainActor()

        let second = Task { @MainActor in try await server.start(expectedState: "state-2") }
        await waitUntil { listeners.made.count == 2 && listeners.made[1].startCount == 1 }
        listeners.made[1].send(.ready)
        _ = try await second.value

        let wait = Task { @MainActor in try await server.waitForCallback(timeout: 180) }
        await drainMainActor()
        server.cancel()
        do {
            let url = try await wait.value
            XCTFail("the wait returned \(url)")
        } catch {
            XCTAssertTrue(Self.isServerCancelled(error), "the old failure leaked into the new wait: \(error)")
        }
    }

    /// A connection accepted by the previous listener delivers its requests
    /// (a bad one, and one valid for the old state) after the server
    /// restarted: neither touches the new listener or its wait, and the new
    /// listener's own callback still completes the sign-in.
    func testLoopbackStaleConnectionFromPreviousListenerDoesNotAffectRestartedListener() async throws {
        let (server, listeners) = makeLoopbackServer()
        let first = Task { @MainActor in try await server.start(expectedState: "state-1") }
        await waitUntil { listeners.made.first?.startCount == 1 }
        listeners.made[0].send(.ready)
        _ = try await first.value
        let listener1 = listeners.made[0]

        let second = Task { @MainActor in try await server.start(expectedState: "state-2") }
        await waitUntil { listeners.made.count == 2 && listeners.made[1].startCount == 1 }
        let listener2 = listeners.made[1]
        listener2.send(.ready)
        _ = try await second.value

        let finished = CallCounter()
        let wait = Task { @MainActor in
            defer { finished.count += 1 }
            return try await server.waitForCallback(timeout: 180)
        }
        await drainMainActor() // the wait is pending

        let staleResponses = CallCounter()
        server.processCallbackData(
            Data("GET /auth/callback?state=wrong&code=x HTTP/1.1\r\n\r\n".utf8),
            from: listener1,
            respond: { _, _ in staleResponses.count += 1 }
        )
        server.processCallbackData(
            Data("GET /auth/callback?state=state-1&code=old HTTP/1.1\r\n\r\n".utf8),
            from: listener1,
            respond: { _, _ in staleResponses.count += 1 }
        )
        await drainMainActor()

        XCTAssertEqual(staleResponses.count, 0, "the stale listener's requests were ignored")
        XCTAssertEqual(listener2.cancelCount, 0, "the new listener keeps running")
        XCTAssertEqual(finished.count, 0, "the wait is still pending")

        var status: String?
        server.processCallbackData(
            Data("GET /auth/callback?state=state-2&code=good HTTP/1.1\r\n\r\n".utf8),
            from: listener2,
            respond: { statusLine, _ in status = statusLine }
        )
        XCTAssertEqual(status, "HTTP/1.1 200 OK")
        let url = try await wait.value
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "state" }?.value, "state-2")
        XCTAssertEqual(items.first { $0.name == "code" }?.value, "good")
        XCTAssertEqual(listener2.cancelCount, 1, "stopped once the sign-in callback arrived")
    }

    // MARK: - Profile refresh

    /// A profile refresh from session 1 is still out when the user signs out
    /// and signs back in as the same user (session 2). Its late answer is
    /// session 1's: it must not overwrite session 2's profile.
    func testDelayedProfileRefreshFromEarlierSessionDoesNotOverwriteSameUserReSignIn() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()

        // JWT-shaped, so the refresh has a bearer token to use.
        func jwtTokens(_ name: String) -> ConvexAuthTokens {
            ConvexAuthTokens(token: "header-\(name).payload-\(name).signature-\(name)", refreshToken: "refresh-\(name)")
        }

        let authManager = AuthManager()
        let firstUser = ConvexAuthUser(_id: "user-a", email: "first@example.com", name: "First")
        try await authManager.applyAuthenticatedSession(jwtTokens("a1")) { _ in firstUser }
        let session1 = authManager.activeSessionID

        let gate = Gate()
        authManager.currentUserOverride = { _ in
            await gate.wait()
            return ConvexAuthUser(_id: "user-a", email: "stale@example.com", name: "Stale", image: "https://example.com/stale.png")
        }
        let refresh = Task { @MainActor in await authManager.refreshUserProfile() }
        await waitUntil { gate.isWaiting }

        authManager.logout()
        let freshUser = ConvexAuthUser(_id: "user-a", email: "fresh@example.com", name: "Fresh")
        try await authManager.applyAuthenticatedSession(jwtTokens("a2")) { _ in freshUser }
        let session2 = authManager.activeSessionID
        XCTAssertNotEqual(session1, session2)

        gate.open()
        await refresh.value

        XCTAssertEqual(authManager.activeSessionID, session2)
        XCTAssertEqual(authManager.userId, "user-a")
        XCTAssertEqual(authManager.userDisplayName, "Fresh")
        XCTAssertEqual(authManager.userEmail, "fresh@example.com")
        XCTAssertNil(authManager.userAvatarURL)
        XCTAssertEqual(SettingsManager.shared.userDisplayName, "Fresh")
        XCTAssertEqual(SettingsManager.shared.userEmail, "fresh@example.com")
        XCTAssertNil(SettingsManager.shared.userAvatarURL)
    }

    /// Control: the same refresh for the session still signed in applies.
    func testProfileRefreshForTheCurrentSessionApplies() async throws {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }
        clearStoredAuthSettings()

        let authManager = AuthManager()
        let user = ConvexAuthUser(_id: "user-a", email: "first@example.com", name: "First")
        try await authManager.applyAuthenticatedSession(
            ConvexAuthTokens(token: "header-a.payload-a.signature-a", refreshToken: "refresh-a")
        ) { _ in user }
        authManager.currentUserOverride = { _ in
            ConvexAuthUser(_id: "user-a", email: "new@example.com", name: "Renamed", image: "https://example.com/a.png")
        }

        await authManager.refreshUserProfile()

        XCTAssertEqual(authManager.userDisplayName, "Renamed")
        XCTAssertEqual(authManager.userEmail, "new@example.com")
        XCTAssertEqual(authManager.userAvatarURL, "https://example.com/a.png")
        XCTAssertEqual(SettingsManager.shared.userDisplayName, "Renamed")
    }

    @MainActor
    private final class SessionChangeSpy {
        var changes: [(previous: UUID?, current: UUID?)] = []
    }

    /// Stores another user's credentials, as a restore from disk would see.
    private func storeCredentials(for name: String) {
        let settings = SettingsManager.shared
        settings.authToken = "token-\(name)"
        settings.cloudAuthToken = nil
        settings.refreshToken = "refresh-\(name)"
        settings.userId = "user-\(name)"
        settings.userEmail = "\(name)@example.com"
        settings.userDisplayName = name
        settings.userAvatarURL = nil
    }

    /// A live AuthManager resumes with a different user's stored credentials:
    /// that user gets their own session (their persisted one, or a new one),
    /// never the previous user's in-memory session.
    func testResumeSwitchingUsersOnLiveAuthManagerAdvancesSessionIDAndNotifies() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()
        let defaults = AppDefaults.suite

        let authManager = AuthManager()
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(tokens("a")) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        let spy = SessionChangeSpy()
        authManager.onActiveSessionChanged = { previous, current in
            spy.changes.append((previous, current))
        }

        // B's credentials on disk, while the defaults still hold A's session.
        storeCredentials(for: "b")
        await authManager.resume()
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.userId, "user-b")
        let sessionB1 = try XCTUnwrap(authManager.activeSessionID)
        XCTAssertNotEqual(sessionB1, sessionA, "B never inherits A's session")
        XCTAssertEqual(spy.changes.count, 1)
        XCTAssertEqual(spy.changes.first?.previous, sessionA)
        XCTAssertEqual(spy.changes.first?.current, sessionB1)
        XCTAssertEqual(defaults.string(forKey: AuthManager.persistedSessionIDDefaultsKey), sessionB1.uuidString)
        XCTAssertEqual(defaults.string(forKey: AuthManager.persistedSessionUserIDDefaultsKey), "user-b")

        // Resuming again as B keeps B's session.
        await authManager.resume()
        XCTAssertEqual(authManager.activeSessionID, sessionB1)
        XCTAssertEqual(spy.changes.count, 1, "no change, no callback")

        // C has a session persisted for them: that one, never B's.
        let persistedC = UUID()
        storeCredentials(for: "c")
        defaults.set(persistedC.uuidString, forKey: AuthManager.persistedSessionIDDefaultsKey)
        defaults.set("user-c", forKey: AuthManager.persistedSessionUserIDDefaultsKey)
        await authManager.resume()
        XCTAssertEqual(authManager.userId, "user-c")
        XCTAssertEqual(authManager.activeSessionID, persistedC)
        XCTAssertEqual(spy.changes.count, 2)
        XCTAssertEqual(spy.changes.last?.previous, sessionB1)
        XCTAssertEqual(spy.changes.last?.current, persistedC)
    }

    /// A refresh of A's session whose credentials resolve to B never keeps
    /// A's session UUID: it advances to a new one, notifies observers and
    /// reports `.superseded`; B's own later refresh keeps B's session.
    func testRefreshReturningDifferentUserAdvancesSessionUUIDAndReportsSuperseded() async throws {
        let snapshot = snapshotAuthSettings()
        let pending = snapshotPendingAuthDefaults()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
            restorePendingAuthDefaults(pending)
        }
        clearStoredAuthSettings()
        let defaults = AppDefaults.suite

        let authManager = AuthManager()
        storeCredentials(for: "a")
        await authManager.resume()
        XCTAssertEqual(authManager.userId, "user-a")
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        let spy = SessionChangeSpy()
        authManager.onActiveSessionChanged = { previous, current in
            spy.changes.append((previous, current))
        }

        let tokensB = tokens("b")
        let userB = user("b")
        let outcome = await authManager.refreshSessionOutcome(
            forSessionID: sessionA,
            refreshSession: { _ in tokensB },
            currentUser: { _ in userB }
        )
        XCTAssertEqual(outcome, .superseded, "A's caller must not treat B's tokens as A's refresh")
        let sessionB = try XCTUnwrap(authManager.activeSessionID)
        XCTAssertNotEqual(sessionB, sessionA, "B never inherits A's session UUID")
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(spy.changes.count, 1)
        XCTAssertEqual(spy.changes.first?.previous, sessionA)
        XCTAssertEqual(spy.changes.first?.current, sessionB)
        XCTAssertEqual(defaults.string(forKey: AuthManager.persistedSessionIDDefaultsKey), sessionB.uuidString)
        XCTAssertEqual(defaults.string(forKey: AuthManager.persistedSessionUserIDDefaultsKey), "user-b")

        // B's own refresh keeps B's session.
        let tokensB2 = tokens("b2")
        let again = await authManager.refreshSessionOutcome(
            forSessionID: sessionB,
            refreshSession: { _ in tokensB2 },
            currentUser: { _ in userB }
        )
        XCTAssertEqual(again, .refreshed)
        XCTAssertEqual(authManager.activeSessionID, sessionB)
        XCTAssertEqual(spy.changes.count, 1, "same user, same session: no change")
        XCTAssertEqual(defaults.string(forKey: AuthManager.persistedSessionIDDefaultsKey), sessionB.uuidString)
    }

    func testConvexAuthUserDecodesWithAndWithoutImage() throws {
        let withImageData = Data("""
        {"_id":"user_1","email":"alice@gmail.com","name":"Alice","image":"https://lh3.googleusercontent.com/a/photo=s96-c"}
        """.utf8)
        let withImage = try JSONDecoder().decode(ConvexAuthUser.self, from: withImageData)
        XCTAssertEqual(withImage._id, "user_1")
        XCTAssertEqual(withImage.email, "alice@gmail.com")
        XCTAssertEqual(withImage.name, "Alice")
        XCTAssertEqual(withImage.image, "https://lh3.googleusercontent.com/a/photo=s96-c")

        let withoutImageData = Data("""
        {"_id":"user_2","email":"bob@example.com"}
        """.utf8)
        let withoutImage = try JSONDecoder().decode(ConvexAuthUser.self, from: withoutImageData)
        XCTAssertEqual(withoutImage._id, "user_2")
        XCTAssertNil(withoutImage.image)
    }

    func testResumeClearsEnvironmentMismatchedCloudSession() async {
        let snapshot = snapshotAuthSettings()
        defer {
            AuthManager().logout()
            restoreAuthSettings(snapshot)
        }

        let settings = SettingsManager.shared
        settings.authToken = makeJWT(issuer: "https://example.invalid")
        settings.cloudAuthToken = makeJWT(issuer: "https://example.invalid")
        settings.refreshToken = "refresh-token"
        settings.userId = "user-123"
        settings.userEmail = "test@example.com"

        let authManager = AuthManager()
        await authManager.resume()

        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertNil(authManager.userId)
        XCTAssertNil(authManager.userEmail)
        XCTAssertNil(authManager.authToken)
        XCTAssertNil(authManager.cloudAuthToken)
        XCTAssertNil(authManager.refreshToken)
        XCTAssertEqual(
            authManager.sessionExpiredMessage,
            "The saved session belongs to production. Sign in again to use the development app."
        )
        XCTAssertNil(settings.userId)
        XCTAssertNil(settings.userEmail)
        XCTAssertNil(settings.authToken)
        XCTAssertNil(settings.cloudAuthToken)
        XCTAssertNil(settings.refreshToken)
    }

    private func snapshotAuthSettings() -> AuthSettingsSnapshot {
        let settings = SettingsManager.shared
        return AuthSettingsSnapshot(
            authToken: settings.authToken,
            cloudAuthToken: settings.cloudAuthToken,
            refreshToken: settings.refreshToken,
            userId: settings.userId,
            userEmail: settings.userEmail,
            userDisplayName: settings.userDisplayName,
            userAvatarURL: settings.userAvatarURL,
            pendingAuth: snapshotPendingAuthDefaults()
        )
    }

    private func restoreAuthSettings(_ snapshot: AuthSettingsSnapshot) {
        let settings = SettingsManager.shared
        settings.authToken = snapshot.authToken
        settings.cloudAuthToken = snapshot.cloudAuthToken
        settings.refreshToken = snapshot.refreshToken
        settings.userId = snapshot.userId
        settings.userEmail = snapshot.userEmail
        settings.userDisplayName = snapshot.userDisplayName
        settings.userAvatarURL = snapshot.userAvatarURL
        restorePendingAuthDefaults(snapshot.pendingAuth)
    }

    /// The tests' logout-then-restore cleanup puts back a pending browser
    /// sign-in that was there before, rather than leaving it cleared.
    func testAuthSettingsSnapshotRestoresPendingDesktopAuthAcrossLogout() {
        let original = snapshotPendingAuthDefaults()
        defer { restorePendingAuthDefaults(original) }

        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        AppDefaults.suite.set("state-before", forKey: "pendingDesktopAuthState")
        AppDefaults.suite.set(startedAt, forKey: "pendingDesktopAuthStartedAt")
        let snapshot = snapshotAuthSettings()

        AuthManager().logout()
        restoreAuthSettings(snapshot)

        XCTAssertEqual(AppDefaults.suite.string(forKey: "pendingDesktopAuthState"), "state-before")
        XCTAssertEqual(AppDefaults.suite.object(forKey: "pendingDesktopAuthStartedAt") as? Date, startedAt)
    }

    private func makeJWT(
        issuer: String?,
        subject: String = "user-123",
        algorithm: String = "RS256",
        audience: String? = "convex",
        expiration: Int? = nil
    ) -> String {
        let headerData = try! JSONSerialization.data(withJSONObject: ["alg": algorithm, "typ": "JWT"])
        var payload: [String: Any] = ["sub": subject]
        if let issuer {
            payload["iss"] = issuer
        }
        if let audience {
            payload["aud"] = audience
        }
        if let expiration {
            payload["exp"] = expiration
        }
        let payloadData = try! JSONSerialization.data(withJSONObject: payload)

        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        return "\(base64URL(headerData)).\(base64URL(payloadData)).signature"
    }
}
