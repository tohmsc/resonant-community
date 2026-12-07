import AppKit
import os
import XCTest
@testable import Resonant

final class ConvexClientTests: XCTestCase {

    func testConvexBearerTokenRejectsOpaqueWebsiteToken() {
        let token = String(repeating: "a1b2c3d4", count: 8)

        XCTAssertNil(ConvexClient.convexBearerToken(from: token))
    }

    func testConvexBearerTokenAcceptsJWTShape() {
        let token = "header.payload.signature"

        XCTAssertEqual(ConvexClient.convexBearerToken(from: token), token)
    }

    func testInvalidAuthHeaderInvalidatesSession() {
        let responseBody = Data(#"{"code":"InvalidAuthHeader","message":"Could not parse JWT payload."}"#.utf8)

        XCTAssertTrue(
            ConvexClient.shouldInvalidateSession(
                statusCode: 400,
                responseBody: responseBody
            )
        )
    }

    func testDoesNotInvalidateSessionForNonAuthFailure() {
        let responseBody = Data(#"{"status":"error","errorMessage":"Function not found"}"#.utf8)

        XCTAssertFalse(
            ConvexClient.shouldInvalidateSession(
                statusCode: 404,
                responseBody: responseBody
            )
        )
    }

    func testExpiredJWTInvalidatesSession() {
        let responseBody = Data(#"{"code":"Unauthorized","message":"JWT expired"}"#.utf8)

        XCTAssertTrue(
            ConvexClient.shouldInvalidateSession(
                statusCode: 401,
                responseBody: responseBody
            )
        )
    }

    func testDictationCleanupSanitizationRejectsAssistantAcknowledgment() {
        let result = ConvexClient.sanitizeDictationCleanupResponse(
            original: "let me know once the deploy finishes so I can verify",
            result: "No changes needed.",
            profile: .message
        )

        XCTAssertFalse(result.accepted)
        XCTAssertNil(result.text)
        XCTAssertEqual(result.reason, "assistant-response")
    }

    func testDictationCleanupSanitizationReturnsAcceptedText() {
        let result = ConvexClient.sanitizeDictationCleanupResponse(
            original: "let me know once deploy finishes",
            result: "Let me know once deploy finishes.",
            profile: .message
        )

        XCTAssertTrue(result.accepted)
        XCTAssertEqual(result.text, "Let me know once deploy finishes")
        XCTAssertNil(result.reason)
    }

    func testMemoModelRouteFallbackOnlyRetriesUnsupportedRouteField() {
        XCTAssertTrue(ConvexClient.shouldRetryMemoWithoutModelRoute(
            errorText: "ArgumentValidationError: Object contains extra field `modelRoute`"
        ))

        XCTAssertFalse(ConvexClient.shouldRetryMemoWithoutModelRoute(
            errorText: "ArgumentValidationError: Object contains extra field `transcript`"
        ))

        XCTAssertFalse(ConvexClient.shouldRetryMemoWithoutModelRoute(
            errorText: "Validation failed at .transcript because the value was too large"
        ))
    }

    func testMeetingSummaryMemoRouteUsesLongerTimeout() {
        XCTAssertEqual(ConvexClient.memoProcessingTimeoutMs(for: nil), 12_000)
        XCTAssertEqual(ConvexClient.memoProcessingTimeoutMs(for: .meetingSummary), 45_000)
    }

    func testSelectionTransformAdvancedRouteUsesLongerTimeout() {
        XCTAssertEqual(ConvexClient.selectionTransformTimeoutMs(for: .quick), 12_000)
        XCTAssertEqual(ConvexClient.selectionTransformTimeoutMs(for: .advanced), 30_000)
    }

    func testSelectionTransformModelRouteFallbackOnlyRetriesUnsupportedRouteField() {
        XCTAssertTrue(ConvexClient.shouldRetrySelectionTransformWithoutModelRoute(
            errorText: "ArgumentValidationError: Object contains extra field `modelRoute`"
        ))

        XCTAssertFalse(ConvexClient.shouldRetrySelectionTransformWithoutModelRoute(
            errorText: "ArgumentValidationError: Object contains extra field `selectedText`"
        ))

        XCTAssertFalse(ConvexClient.shouldRetrySelectionTransformWithoutModelRoute(
            errorText: "Validation failed at .selectedText because the value was too large"
        ))
    }

    func testWorkspaceCloudUploadUsesSingleFixedScope() {
        XCTAssertFalse(WorkspaceCloudUploadOptions.current.includeContextMetadata)
        XCTAssertTrue(WorkspaceCloudUploadOptions.current.includeMeetingTranscripts)
        XCTAssertFalse(WorkspaceCloudUploadOptions.current.includeMeetingParticipants)
        XCTAssertTrue(WorkspaceCloudUploadOptions.current.includeSmartLinks)
        XCTAssertTrue(WorkspaceCloudUploadOptions.current.includeDictionary)
    }

    @MainActor
    func testWorkspaceDictationPayloadOmitsContextMetadataWhenDisabled() throws {
        let payload = try XCTUnwrap(ConvexClient.workspaceDictationPayload(
            from: [
                "id": "dictation-1",
                "timestamp": "2026-05-11T08:30:00Z",
                "text": "raw words",
                "sentText": "Delivered words",
                "app": "Safari",
                "windowTitle": "Private CRM",
                "url": "https://example.com/customer",
            ],
            options: WorkspaceCloudUploadOptions(
                includeContextMetadata: false,
                includeMeetingTranscripts: true,
                includeMeetingParticipants: false,
                includeSmartLinks: true,
                includeDictionary: true
            )
        ))

        XCTAssertEqual(payload["text"] as? String, "Delivered words")
        XCTAssertNil(payload["appName"])
        XCTAssertNil(payload["bundleId"])
        XCTAssertNil(payload["windowTitle"])
        XCTAssertNil(payload["browserUrl"])
    }

    @MainActor
    func testWorkspaceDictationPayloadIncludesContextWhenEnabled() throws {
        let payload = try XCTUnwrap(ConvexClient.workspaceDictationPayload(
            from: [
                "id": "dictation-1",
                "timestamp": "2026-05-11T08:30:00Z",
                "text": "raw words",
                "sentText": "Delivered words",
                "app": "Safari",
                "windowTitle": "Private CRM",
                "url": "https://example.com/customer",
            ],
            options: WorkspaceCloudUploadOptions(
                includeContextMetadata: true,
                includeMeetingTranscripts: true,
                includeMeetingParticipants: false,
                includeSmartLinks: true,
                includeDictionary: true
            )
        ))

        XCTAssertEqual(payload["appName"] as? String, "Safari")
        XCTAssertEqual(payload["windowTitle"] as? String, "Private CRM")
        XCTAssertEqual(payload["browserUrl"] as? String, "https://example.com/customer")
    }

    @MainActor
    func testWorkspaceMeetingPayloadRespectsTranscriptAndParticipantControls() throws {
        let base: [String: Any] = [
            "id": "meeting-1",
            "timestamp": "2026-05-11T09:00:00Z",
            "title": "Board sync",
            "markdown": "Full transcript",
            "summary": "Summary",
            "app": "Zoom",
            "calendarEventID": "event-secret",
            "organizerName": "Ada",
            "attendeeNames": ["Ada", "Grace"],
            "attendeeEmails": ["ada@example.com"],
            "speakerAliases": ["you": "Ada"],
            "conferencingURL": "https://zoom.us/j/123",
        ]

        let restricted = try XCTUnwrap(ConvexClient.workspaceMeetingPayload(
            from: base,
            options: WorkspaceCloudUploadOptions(
                includeContextMetadata: false,
                includeMeetingTranscripts: false,
                includeMeetingParticipants: false,
                includeSmartLinks: true,
                includeDictionary: true
            )
        ))
        XCTAssertNil(restricted["transcriptMarkdown"])
        XCTAssertNil(restricted["appName"])
        XCTAssertNil(restricted["calendarEventId"])
        XCTAssertNil(restricted["attendeeNames"])
        XCTAssertNil(restricted["attendeeEmails"])
        XCTAssertNil(restricted["speakerAliases"])

        let full = try XCTUnwrap(ConvexClient.workspaceMeetingPayload(
            from: base,
            options: WorkspaceCloudUploadOptions(
                includeContextMetadata: true,
                includeMeetingTranscripts: true,
                includeMeetingParticipants: true,
                includeSmartLinks: true,
                includeDictionary: true
            )
        ))
        XCTAssertEqual(full["transcriptMarkdown"] as? String, "Full transcript")
        XCTAssertEqual(full["appName"] as? String, "Zoom")
        XCTAssertEqual(full["calendarEventId"] as? String, "event-secret")
        XCTAssertEqual(full["attendeeNames"] as? [String], ["Ada", "Grace"])
        XCTAssertEqual(full["attendeeEmails"] as? [String], ["ada@example.com"])
        XCTAssertEqual(full["speakerAliases"] as? String, #"{"you":"Ada"}"#)
    }

    @MainActor
    func testWorkspaceSmartLinkPayloadsTrimAndFilterInvalidLinks() {
        let linkID = UUID(uuidString: "D9E92EC2-4D13-4F49-A43E-9CB7367A291B")!
        let payloads = ConvexClient.workspaceSmartLinkPayloads(from: [
            SmartLink(id: linkID, trigger: " docs ", url: " https://example.com/docs ", label: " Docs ", isEnabled: true),
            SmartLink(trigger: "empty", url: " "),
        ])

        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0]["externalId"] as? String, "d9e92ec2-4d13-4f49-a43e-9cb7367a291b")
        XCTAssertEqual(payloads[0]["trigger"] as? String, "docs")
        XCTAssertEqual(payloads[0]["url"] as? String, "https://example.com/docs")
        XCTAssertEqual(payloads[0]["label"] as? String, "Docs")
        XCTAssertEqual(payloads[0]["isEnabled"] as? Bool, true)
    }

    @MainActor
    func testWorkspaceDictionaryPayloadsIncludeCorrectionMetadata() {
        let word = DictionaryWord(
            id: UUID(uuidString: "B7A474DA-3DD1-4672-9996-5C9D3741B113")!,
            spoken: " rezzonant ",
            written: " Resonant ",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            correctedCount: 3,
            seenUncorrectedCount: 1,
            isAutoLearned: true,
            isSuppressed: false,
            spokenIsRealWord: false,
            lastSeenAt: Date(timeIntervalSince1970: 1_700_000_060)
        )

        let payloads = ConvexClient.workspaceDictionaryPayloads(from: [
            DictionaryStore.WorkspaceWord(word: word)
        ])

        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0]["externalId"] as? String, "b7a474da-3dd1-4672-9996-5c9d3741b113")
        XCTAssertEqual(payloads[0]["spoken"] as? String, "rezzonant")
        XCTAssertEqual(payloads[0]["written"] as? String, "Resonant")
        XCTAssertEqual(payloads[0]["createdAt"] as? Double, 1_700_000_000_000)
        XCTAssertEqual(payloads[0]["correctedCount"] as? Int, 3)
        XCTAssertEqual(payloads[0]["isAutoLearned"] as? Bool, true)
        XCTAssertEqual(payloads[0]["lastSeenAt"] as? Double, 1_700_000_060_000)
    }

    @MainActor
    func testMeetingRecapShareURLUsesPublicRecapToken() throws {
        let url = try XCTUnwrap(ConvexClient.meetingRecapShareURL(
            forToken: "abc123",
            baseURL: URL(string: "https://www.onresonant.com")!
        ))

        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "www.onresonant.com")
        XCTAssertEqual(url.path, "/recap/abc123")
        XCTAssertTrue(url.absoluteString.contains("utm_source=shared_recap"))
        XCTAssertTrue(url.absoluteString.contains("utm_medium=product_share"))
        XCTAssertTrue(url.absoluteString.contains("utm_campaign=meeting_recap"))
    }

    func testMeetingCompletionEmailArgsDoNotAcceptClientRecipients() {
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let endedAt = startedAt.addingTimeInterval(600)
        let payload = MeetingCompletionEmailPayload(
            meetingId: "meeting-1",
            meetingTitle: "Customer call",
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: 600,
            detectedApp: "Zoom",
            conferencingURL: "https://zoom.us/j/123",
            markdownPath: "Meetings/customer-call.md",
            transcript: "You: Hello\nThem: Hi"
        )

        let args = ConvexClient.meetingCompletionEmailArgs(from: payload)

        XCTAssertEqual(args["recipientScope"] as? String, "authenticated_user")
        XCTAssertNil(args["to"])
        XCTAssertNil(args["email"])
        XCTAssertNil(args["recipient"])
        XCTAssertNil(args["recipients"])
        XCTAssertEqual(args["transcript"] as? String, "You: Hello\nThem: Hi")
        XCTAssertEqual(args["conferencingURL"] as? String, "https://zoom.us/j/123")
    }
}

/// `syncStatus()` and `request(...)` belong to the session they started for:
/// a stale session's expiry never signs out, or writes status for, a newer one.
@MainActor
final class ConvexClientSessionTests: XCTestCase {

    private struct AuthSettingsSnapshot {
        let authToken: String?
        let cloudAuthToken: String?
        let refreshToken: String?
        let userId: String?
        let userEmail: String?
        let userDisplayName: String?
        let userAvatarURL: String?
    }

    /// Pending sign-in state and the cached plan, which a status sync may touch.
    private static let defaultsKeys = [
        "pendingDesktopAuthState",
        "pendingDesktopAuthStartedAt",
        "cachedSubscriptionUserID",
        "cachedSubscriptionTier",
        "cachedSubscriptionHasCloudAccess",
        "cachedSubscriptionIsTrial",
        "cachedSubscriptionHasUsedTrial",
        "cachedSubscriptionTrialDaysRemaining",
        "cachedSubscriptionWeeklyUsageCount",
        "cachedSubscriptionWeeklyUsageLimit",
        "cachedSubscriptionWeeklyWordCount",
        "cachedSubscriptionLastSyncedAt",
        "authActiveSessionID",
        "authActiveSessionUserID",
    ]

    private struct Snapshot {
        let auth: AuthSettingsSnapshot
        let defaults: [String: Any]
    }

    private func takeSnapshot() -> Snapshot {
        let settings = SettingsManager.shared
        var defaults: [String: Any] = [:]
        for key in Self.defaultsKeys {
            if let value = AppDefaults.suite.object(forKey: key) {
                defaults[key] = value
            }
        }
        // Tests start with no persisted session identity.
        AppDefaults.suite.removeObject(forKey: AuthManager.persistedSessionIDDefaultsKey)
        AppDefaults.suite.removeObject(forKey: AuthManager.persistedSessionUserIDDefaultsKey)
        let snapshot = Snapshot(
            auth: AuthSettingsSnapshot(
                authToken: settings.authToken,
                cloudAuthToken: settings.cloudAuthToken,
                refreshToken: settings.refreshToken,
                userId: settings.userId,
                userEmail: settings.userEmail,
                userDisplayName: settings.userDisplayName,
                userAvatarURL: settings.userAvatarURL
            ),
            defaults: defaults
        )
        settings.authToken = nil
        settings.cloudAuthToken = nil
        settings.refreshToken = nil
        settings.userId = nil
        settings.userEmail = nil
        settings.userDisplayName = nil
        settings.userAvatarURL = nil
        return snapshot
    }

    private func restore(_ snapshot: Snapshot) {
        AuthManager().logout()
        let settings = SettingsManager.shared
        settings.authToken = snapshot.auth.authToken
        settings.cloudAuthToken = snapshot.auth.cloudAuthToken
        settings.refreshToken = snapshot.auth.refreshToken
        settings.userId = snapshot.auth.userId
        settings.userEmail = snapshot.auth.userEmail
        settings.userDisplayName = snapshot.auth.userDisplayName
        settings.userAvatarURL = snapshot.auth.userAvatarURL
        for key in Self.defaultsKeys {
            AppDefaults.suite.set(snapshot.defaults[key], forKey: key)
        }
    }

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

    @MainActor
    private final class Counter {
        var count = 0
    }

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

    /// JWT-shaped, so the client treats it as a Convex bearer token.
    private func tokens(_ name: String) -> ConvexAuthTokens {
        ConvexAuthTokens(token: "header-\(name).payload-\(name).signature-\(name)", refreshToken: "refresh-\(name)")
    }

    private func user(_ name: String) -> ConvexAuthUser {
        ConvexAuthUser(_id: "user-\(name)", email: "\(name)@example.com", name: name)
    }

    /// Every Convex request answers 401 InvalidAuthHeader (an expired session).
    private func answerEverythingWithExpiredSession(_ client: ConvexClient) {
        client.performRequestOverride = { request in
            let body = Data(#"{"code":"InvalidAuthHeader","message":"Could not parse JWT payload."}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
    }

    private func signIn(_ name: String, on authManager: AuthManager) async throws {
        let signedInUser = user(name)
        try await authManager.applyAuthenticatedSession(tokens(name)) { _ in signedInUser }
    }

    /// User A's status sync gets a 401 and starts refreshing A, which hangs;
    /// user B signs in; then A's refresh returns (or fails).
    private func runStaleExpiryScenario(refreshAFails: Bool) async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        answerEverythingWithExpiredSession(client)
        try await signIn("a", on: authManager)

        let refreshGate = Gate()
        let tokensA2 = tokens("a2")
        authManager.refreshSessionOverride = { _ in
            await refreshGate.wait()
            if refreshAFails { throw URLError(.notConnectedToInternet) }
            return tokensA2
        }
        let userA = user("a")
        authManager.currentUserOverride = { _ in userA }
        let syncA = Task { @MainActor in await client.syncStatus() }
        await waitUntil { refreshGate.isWaiting }

        try await signIn("b", on: authManager)
        let sessionB = authManager.activeSessionID
        XCTAssertNotNil(sessionB)

        refreshGate.open()
        await syncA.value

        let tokensB = tokens("b")
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionB)
        XCTAssertEqual(authManager.userId, "user-b")
        XCTAssertEqual(authManager.authToken, tokensB.token)
        XCTAssertEqual(authManager.refreshToken, "refresh-b")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b")
        XCTAssertEqual(SettingsManager.shared.authToken, tokensB.token)
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-b")
        XCTAssertNil(client.lastStatusSyncError)
    }

    func testStaleSessionExpiryWithFailingRefreshLeavesTheNewUserSignedIn() async throws {
        try await runStaleExpiryScenario(refreshAFails: true)
    }

    func testStaleSessionExpiryWithSupersededRefreshLeavesTheNewUserSignedIn() async throws {
        try await runStaleExpiryScenario(refreshAFails: false)
    }

    /// The current session's 401, with a refresh that genuinely fails,
    /// still signs out and says so.
    func testCurrentSessionExpirySignsOut() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        answerEverythingWithExpiredSession(client)
        try await signIn("a", on: authManager)
        authManager.refreshSessionOverride = { _ in throw ConvexAuthRemoteError.missingTokens }

        await client.syncStatus()

        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertNil(authManager.activeSessionID)
        XCTAssertNil(authManager.authToken)
        XCTAssertNil(SettingsManager.shared.authToken)
        XCTAssertEqual(authManager.sessionExpiredMessage, "Your session expired. Sign in again.")
        XCTAssertEqual(client.lastStatusSyncError, "Session expired. Sign in again to continue.")
    }

    func testSyncStatusDoesNotLogOutWhenRefreshFailsTransientlyAndRecovers() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        try await signIn("a", on: authManager)
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        let tokensA2 = tokens("a2")
        let userA = user("a")

        client.performRequestOverride = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer \(tokensA2.token)" {
                switch self.path(of: request) {
                case "usage:getQuotaLimits":
                    return self.ok(request, #"{"status":"success","value":{"isTrial":false,"isSubscribed":true,"subscriptionTier":"pro"}}"#)
                default:
                    return self.ok(request, #"{"status":"success","value":{"dictationCount":12,"wordCount":400,"limit":5000}}"#)
                }
            }
            return self.expired(request)
        }
        authManager.refreshSessionOverride = { _ in throw URLError(.notConnectedToInternet) }
        authManager.currentUserOverride = { _ in userA }

        await client.syncStatus()

        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionA)
        XCTAssertEqual(authManager.refreshToken, "refresh-a")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-a")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(client.lastStatusSyncError, ConvexClient.transientRefreshErrorMessage)

        // Once connectivity returns, the preserved refresh token recovers automatically.
        authManager.refreshSessionOverride = { _ in tokensA2 }
        await client.syncStatus()

        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionA)
        XCTAssertEqual(authManager.authToken, tokensA2.token)
        XCTAssertEqual(authManager.refreshToken, tokensA2.refreshToken)
        XCTAssertTrue(client.hasCloudAccess)
        XCTAssertEqual(client.subscriptionTier, "pro")
        XCTAssertNil(client.lastStatusSyncError)
    }

    func testSyncStatusPreflightTransientRefreshFailureDoesNotLogOut() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(
            ConvexAuthTokens(token: "opaque-a", refreshToken: "refresh-a")
        ) { _ in userA }
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        XCTAssertNil(client.resolvedCloudBearerToken)

        authManager.refreshSessionOverride = { _ in
            throw ConvexAuthRemoteError.httpError("Bad Gateway", statusCode: 502)
        }

        await client.syncStatus()

        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionA)
        XCTAssertEqual(authManager.refreshToken, "refresh-a")
        XCTAssertEqual(SettingsManager.shared.refreshToken, "refresh-a")
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(client.lastStatusSyncError, ConvexClient.transientRefreshErrorMessage)
    }

    func testWorkspaceSyncPreflightTransientRefreshFailureDoesNotReportSessionExpired() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        client.workspaceCloudSyncEnabledOverride = true
        client.hasCloudAccess = true
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(
            ConvexAuthTokens(token: "opaque-a", refreshToken: "refresh-a")
        ) { _ in userA }
        XCTAssertNil(client.resolvedCloudBearerToken)

        authManager.refreshSessionOverride = { _ in throw URLError(.timedOut) }

        let result = await client.syncWorkspaceTextBatch(
            dictations: [Self.dictation(0)],
            voiceNotes: [],
            meetings: []
        )
        guard case .failure(.serverError(let message)) = result else {
            return XCTFail("Expected transient .serverError, got \(result)")
        }
        XCTAssertEqual(message, ConvexClient.transientRefreshErrorMessage)
        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.refreshToken, "refresh-a")
        XCTAssertNil(authManager.sessionExpiredMessage)
    }

    func testSyncStatusDoesNotLogOutWhenPostRefreshRetryGetsTransient401() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        try await signIn("a", on: authManager)
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        let tokensA2 = tokens("a2")
        let userA = user("a")

        // Both the initial request and the immediate retry get a 401 (e.g. proxy
        // or key-propagation blip), even though token refresh just succeeded.
        answerEverythingWithExpiredSession(client)
        authManager.refreshSessionOverride = { _ in tokensA2 }
        authManager.currentUserOverride = { _ in userA }

        await client.syncStatus()

        XCTAssertTrue(authManager.isLoggedIn)
        XCTAssertEqual(authManager.activeSessionID, sessionA)
        XCTAssertEqual(authManager.authToken, tokensA2.token)
        XCTAssertEqual(authManager.refreshToken, tokensA2.refreshToken)
        XCTAssertEqual(SettingsManager.shared.refreshToken, tokensA2.refreshToken)
        XCTAssertNil(authManager.sessionExpiredMessage)
        XCTAssertEqual(client.lastStatusSyncError, ConvexClient.transientRefreshErrorMessage)
    }

    /// A request issued for a session that has already ended is never sent
    /// with the newer session's token.
    func testRequestForAnEndedSessionIsNotSent() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let sent = Counter()
        client.performRequestOverride = { request in
            sent.count += 1
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"status":"success","value":null}"#.utf8), response)
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID
        try await signIn("b", on: authManager)

        do {
            let _: ConvexClient.ConvexEmptyResponse? = try await client.request(
                type: .query,
                path: "referrals:getReferralStats",
                args: [:],
                expectedSessionID: sessionA
            )
            XCTFail("a request for an ended session was sent")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(sent.count, 0)
    }

    // MARK: - Responses that arrive after the account changed

    private func ok(_ request: URLRequest, _ json: String) -> (Data, HTTPURLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private func expired(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        let body = Data(#"{"code":"InvalidAuthHeader","message":"Could not parse JWT payload."}"#.utf8)
        return (body, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
    }

    private func assertSignedInAsB(_ authManager: AuthManager, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(authManager.isLoggedIn, file: file, line: line)
        XCTAssertEqual(authManager.userId, "user-b", file: file, line: line)
        XCTAssertEqual(authManager.authToken, tokens("b").token, file: file, line: line)
        XCTAssertNil(authManager.sessionExpiredMessage, file: file, line: line)
        XCTAssertEqual(SettingsManager.shared.userId, "user-b", file: file, line: line)
    }

    /// A's request gets its 200 only after user B signed in: the answer is
    /// A's, so it is never decoded or returned.
    func testDelayedSuccessForAnEndedSessionIsNeverDecoded() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let responseGate = Gate()
        client.performRequestOverride = { request in
            await responseGate.wait()
            return self.ok(request, #"{"status":"success","value":{"referralCode":"code-of-a","referralCount":1,"maxReferrals":5,"proConversionCount":0,"proRewardDaysPerConversion":30}}"#)
        }
        try await signIn("a", on: authManager)

        let fetch = Task { @MainActor in try await client.fetchReferralInvite() }
        await waitUntil { responseGate.isWaiting }
        try await signIn("b", on: authManager)
        responseGate.open()

        do {
            let invite = try await fetch.value
            XCTFail("returned user A's invite to user B: \(invite.code)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        assertSignedInAsB(authManager)
    }

    /// A's request gets a 401, A refreshes, and the retry's 200 arrives only
    /// after user B signed in: never decoded or returned.
    func testDelayedRetrySuccessForAnEndedSessionIsNeverDecoded() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let calls = Counter()
        let retryGate = Gate()
        client.performRequestOverride = { request in
            calls.count += 1
            if calls.count == 1 { return self.expired(request) }
            await retryGate.wait()
            return self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("a", on: authManager)
        let tokensA2 = tokens("a2")
        let userA = user("a")
        authManager.refreshSessionOverride = { _ in tokensA2 }
        authManager.currentUserOverride = { _ in userA }

        let call = Task { @MainActor in
            let _: ConvexClient.ConvexEmptyResponse? = try await client.request(
                type: .query,
                path: "referrals:getReferralStats",
                args: [:]
            )
        }
        await waitUntil { retryGate.isWaiting }
        XCTAssertEqual(calls.count, 2, "the retry is out")
        try await signIn("b", on: authManager)
        retryGate.open()

        do {
            try await call.value
            XCTFail("decoded user A's retry for user B")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        assertSignedInAsB(authManager)
    }

    /// A's request fails in transport (a timeout) only after user B signed
    /// in: the failure is A's, so it surfaces as a cancellation, never as an
    /// error for B.
    func testDelayedTransportErrorForAnEndedSessionIsCancellation() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let responseGate = Gate()
        client.performRequestOverride = { _ in
            await responseGate.wait()
            throw URLError(.timedOut)
        }
        try await signIn("a", on: authManager)

        let fetch = Task { @MainActor in try await client.fetchReferralInvite() }
        await waitUntil { responseGate.isWaiting }
        try await signIn("b", on: authManager)
        responseGate.open()

        do {
            let invite = try await fetch.value
            XCTFail("returned an invite after the account changed: \(invite.code)")
        } catch {
            XCTAssertTrue(error is CancellationError, "A's timeout leaked to B: \(error)")
        }
        assertSignedInAsB(authManager)
        XCTAssertNil(client.lastStatusSyncError)
    }

    /// A's request gets a 401, A refreshes, and the retry times out only after
    /// user B signed in: a cancellation, not B's error.
    func testDelayedRetryTransportErrorForAnEndedSessionIsCancellation() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let calls = Counter()
        let retryGate = Gate()
        client.performRequestOverride = { request in
            calls.count += 1
            if calls.count == 1 { return self.expired(request) }
            await retryGate.wait()
            throw URLError(.timedOut)
        }
        try await signIn("a", on: authManager)
        let tokensA2 = tokens("a2")
        let userA = user("a")
        authManager.refreshSessionOverride = { _ in tokensA2 }
        authManager.currentUserOverride = { _ in userA }

        let call = Task { @MainActor in
            let _: ConvexClient.ConvexEmptyResponse? = try await client.request(
                type: .query,
                path: "referrals:getReferralStats",
                args: [:]
            )
        }
        await waitUntil { retryGate.isWaiting }
        XCTAssertEqual(calls.count, 2, "the retry is out")
        try await signIn("b", on: authManager)
        retryGate.open()

        do {
            try await call.value
            XCTFail("the retry completed after the account changed")
        } catch {
            XCTAssertTrue(error is CancellationError, "A's retry timeout leaked to B: \(error)")
        }
        assertSignedInAsB(authManager)
        XCTAssertNil(client.lastStatusSyncError)
    }

    /// The same timeout for the session that is still signed in is a real
    /// error and reaches the caller as one.
    func testTransportErrorForTheCurrentSessionIsReported() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        client.performRequestOverride = { _ in throw URLError(.timedOut) }
        try await signIn("a", on: authManager)

        do {
            let _: ConvexClient.ConvexEmptyResponse? = try await client.request(
                type: .query,
                path: "referrals:getReferralStats",
                args: [:]
            )
            XCTFail("a timed-out request succeeded")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    // MARK: - Trial start

    private func path(of request: URLRequest) -> String? {
        guard let body = request.httpBody,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return json["path"] as? String
    }

    /// A's trial starts, then user B signs in while the status sync that
    /// follows is fetching A's plan. `syncStatus` drops A's plan; `startTrial`
    /// must not then report success to B.
    func testTrialStartSupersededDuringItsStatusSyncThrowsCancellation() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let quotaGate = Gate()
        let paths = Counter()
        client.performRequestOverride = { request in
            paths.count += 1
            switch self.path(of: request) {
            case "trials:startTrial":
                return self.ok(request, #"{"status":"success","value":{"success":true,"reason":null,"trialStartedAt":1,"trialEndsAt":2}}"#)
            case "usage:getQuotaLimits":
                await quotaGate.wait()
                return self.ok(request, #"{"status":"success","value":{"isTrial":true,"isSubscribed":false,"subscriptionTier":"trial","hasUsedTrial":true,"trialDaysRemaining":7}}"#)
            default:
                return self.ok(request, #"{"status":"success","value":{"dictationCount":0,"wordCount":0,"limit":5000}}"#)
            }
        }
        try await signIn("a", on: authManager)

        let trial = Task { @MainActor in try await client.startTrial() }
        await waitUntil { quotaGate.isWaiting }
        try await signIn("b", on: authManager)
        quotaGate.open()

        do {
            try await trial.value
            XCTFail("reported A's trial as started to B")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        assertSignedInAsB(authManager)
        XCTAssertNil(client.lastStatusSyncError)
        XCTAssertFalse(client.isTrial, "A's trial status was never applied")
        XCTAssertEqual(paths.count, 2, "startTrial + getQuotaLimits; nothing sent for B")
    }

    /// Without a session there is no account to start a trial for, even if a
    /// user id is still around.
    func testTrialStartWithoutASessionThrowsSessionExpired() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.ok(request, #"{"status":"success","value":null}"#)
        }
        authManager.userId = "user-a"
        XCTAssertNil(authManager.activeSessionID)

        do {
            try await client.startTrial()
            XCTFail("started a trial without a session")
        } catch ConvexError.sessionExpired {
            // expected
        }
        XCTAssertEqual(requests.count, 0)
    }

    // MARK: - Work bound to the session it started for

    /// Cloud processing and selection transform switched on for one test.
    private func withCloudFeaturesEnabled() -> () -> Void {
        let settings = SettingsManager.shared
        let cloud = settings.cloudProcessingEnabled
        let transform = settings.selectionTransformEnabled
        settings.cloudProcessingEnabled = true
        settings.selectionTransformEnabled = true
        return {
            settings.cloudProcessingEnabled = cloud
            settings.selectionTransformEnabled = transform
        }
    }

    /// Signs in A, then holds A's first request until B has signed in.
    /// Returns the client, how many requests reached the network, and the
    /// gate (open by then).
    private func firstRequestAnsweredAfterSwitch<T: Sendable>(
        hasCloudAccess: Bool = true,
        holdPath: String? = nil,
        _ operation: @escaping @MainActor (ConvexClient) async -> T
    ) async throws -> (result: T, requests: Int, client: ConvexClient, authManager: AuthManager) {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        let gate = Gate()
        client.performRequestOverride = { request in
            requests.count += 1
            if requests.count == 1, holdPath == nil || self.path(of: request) == holdPath {
                await gate.wait()
            }
            return self.ok(request, #"{"status":"success","value":{"text":"Edited text","durationMs":5}}"#)
        }
        try await signIn("a", on: authManager)
        client.hasCloudAccess = hasCloudAccess

        let run = Task { @MainActor in await operation(client) }
        await waitUntil { gate.isWaiting }
        try await signIn("b", on: authManager)
        gate.open()
        let result = await run.value
        return (result, requests.count, client, authManager)
    }

    func testCompletionEmailWithEndedExpectedSessionThrowsCancellationWithoutSending() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.ok(request, #"{"status":"success","value":{"deliveredTo":"a@example.com"}}"#)
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID
        try await signIn("b", on: authManager)

        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = MeetingCompletionEmailPayload(
            meetingId: "meeting-1",
            meetingTitle: "Customer call",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            durationSeconds: 600,
            detectedApp: "Zoom",
            conferencingURL: nil,
            markdownPath: nil,
            transcript: "You: Hello"
        )
        do {
            _ = try await client.sendMeetingCompletionEmail(payload: payload, expectedSessionID: sessionA)
            XCTFail("sent A's meeting email while B is signed in")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(requests.count, 0)
        assertSignedInAsB(authManager)
    }

    func testCanSendMeetingCompletionEmailRequiresMatchingRecordingSession() {
        let sessionA = UUID()
        let sessionB = UUID()
        func canSend(recording: UUID?, current: UUID?) -> Bool {
            AppState.canSendMeetingCompletionEmail(
                recordingSessionID: recording,
                currentSessionID: current,
                isEnabled: true,
                userEmail: "a@example.com",
                hasUnlimitedAccess: true
            )
        }
        XCTAssertTrue(canSend(recording: sessionA, current: sessionA))
        XCTAssertFalse(canSend(recording: sessionA, current: sessionB), "the account changed since the recording")
        XCTAssertFalse(canSend(recording: sessionA, current: nil), "signed out since the recording")
        XCTAssertFalse(canSend(recording: nil, current: sessionB), "recorded while signed out")
        XCTAssertFalse(AppState.canSendMeetingCompletionEmail(
            recordingSessionID: sessionA,
            currentSessionID: sessionA,
            isEnabled: false,
            userEmail: "a@example.com",
            hasUnlimitedAccess: true
        ), "still needs the setting")
    }

    private func transform(_ client: ConvexClient) async -> Result<SelectionTransformOutcome, TransformFailure> {
        await client.transformSelection(
            command: "make it shorter",
            selectedText: "Hello there, my good friend, how are you doing today?",
            windowTitle: nil,
            appName: "Notes",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: []
        )
    }

    /// B signs in while A's transform request is out: `.sessionSuperseded`,
    /// and no fallback endpoint is tried under B.
    func testSelectionTransformSupersededMidRequestReturnsSessionSuperseded() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let outcome = try await firstRequestAnsweredAfterSwitch { client in
            await self.transform(client)
        }
        XCTAssertEqual(outcome.result, .failure(.sessionSuperseded))
        XCTAssertEqual(outcome.requests, 1, "no fallback endpoint under B")
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    /// B signs in while A's transform re-syncs A's plan first.
    func testSelectionTransformSupersededDuringStatusSyncReturnsSessionSuperseded() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let outcome = try await firstRequestAnsweredAfterSwitch(hasCloudAccess: false, holdPath: "usage:getQuotaLimits") { client in
            await self.transform(client)
        }
        XCTAssertEqual(outcome.result, .failure(.sessionSuperseded))
        XCTAssertEqual(outcome.requests, 1, "only A's plan fetch; no transform sent")
        assertSignedInAsB(outcome.authManager)
    }

    /// B signs in while A's memo request is out: it stops, with no retry.
    func testProcessMemoSupersededMidRequestStopsWithoutRetry() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let outcome = try await firstRequestAnsweredAfterSwitch { client in
            await client.processMemoDetailed(text: "A memo about the plan.", modelRoute: .meetingSummary)
        }
        guard case .failure(.signInRequired) = outcome.result else {
            return XCTFail("expected signInRequired, got \(outcome.result)")
        }
        XCTAssertEqual(outcome.requests, 1, "no retry")
        assertSignedInAsB(outcome.authManager)
    }

    /// B signs in while A's dictation cleanup is out: skipped as
    /// `session_changed`, with no fallback route.
    func testDictationCleanupSupersededMidRequestReturnsSessionChangedWithoutFallback() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let outcome = try await firstRequestAnsweredAfterSwitch { client in
            await client.processDictationCleanupDetailed(
                transcript: "um so the meeting is at three",
                windowTitle: nil,
                appName: "Notes",
                bundleId: nil,
                browserURL: nil,
                dictionaryTerms: [],
                recentTexts: []
            )
        }
        XCTAssertNil(outcome.result.text)
        XCTAssertEqual(outcome.result.trace.status, .skipped)
        XCTAssertEqual(outcome.result.trace.fallbackReason, "session_changed")
        XCTAssertEqual(outcome.requests, 1, "no fallback route")
        assertSignedInAsB(outcome.authManager)
    }

    /// B signs in while A's quality repair is out: not attempted, reason
    /// `session_changed`, and no fallback endpoint.
    func testDictationQualityRepairSupersededMidRequestReturnsSessionChangedWithoutFallback() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let outcome = try await firstRequestAnsweredAfterSwitch { client in
            await client.repairDictationQuality(
                originalTranscript: "the meeting is at three",
                candidateText: "The meeting is at three",
                issues: ["dropped_words"],
                profile: CloudProcessingSupport.cleanupPromptProfile(
                    appName: "Notes",
                    bundleId: nil,
                    windowTitle: nil,
                    browserURL: nil
                ),
                listIntent: .none,
                windowTitle: nil,
                appName: "Notes",
                bundleId: nil,
                browserURL: nil,
                dictionaryTerms: []
            )
        }
        XCTAssertFalse(outcome.result.attempted)
        XCTAssertEqual(outcome.result.rejectReason, "session_changed")
        XCTAssertNil(outcome.result.text)
        XCTAssertEqual(outcome.requests, 1, "no fallback endpoint")
        assertSignedInAsB(outcome.authManager)
    }

    /// A's invite is asked for after B signed in: nothing is sent. And an
    /// invite request for A answered after B signed in is never returned.
    func testFetchReferralInviteWithEndedExpectedSessionThrowsCancellationWithoutSending() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID
        try await signIn("b", on: authManager)

        do {
            let invite = try await client.fetchReferralInvite(expectedSessionID: sessionA)
            XCTFail("fetched A's invite under B: \(invite.code)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(requests.count, 0)

        // Mid-request: A's answer arrives after B signed in.
        let snapshot2 = takeSnapshot()
        defer { restore(snapshot2) }
        let midRequest = try await firstRequestAnsweredAfterSwitch { client -> Bool in
            do {
                _ = try await client.fetchReferralInvite(expectedSessionID: client.authManager.activeSessionID)
                return false
            } catch {
                return error is CancellationError
            }
        }
        XCTAssertTrue(midRequest.result, "A's invite request ended as a cancellation")
        XCTAssertEqual(midRequest.requests, 1)
        assertSignedInAsB(midRequest.authManager)
    }

    // MARK: - Meetings, dictation delivery and the cleanup pipeline

    @MainActor
    private final class EventLog {
        var events: [String] = []
        var acceptedID: UUID?
        var abortedID: UUID?
    }

    /// An import is accepted (and its owner can be recorded) synchronously,
    /// before any async preparation; when it then fails, the same session
    /// is reported aborted so its owner record is dropped.
    func testImportAudioFileFiresOnSessionAcceptedBeforeAsyncPrepAndOnSessionAbortedOnFailure() async throws {
        // Signed out, so the Deepgram backend's preparation fails at once
        // (no credentials) without loading any model.
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let backend = settings.meetingTranscriptionBackend
        defer {
            settings.meetingTranscriptionBackend = backend
            restore(snapshot)
        }
        settings.meetingTranscriptionBackend = .deepgram

        let manager = MeetingRecorderManager()
        let log = EventLog()
        manager.onSessionAccepted = { id in
            log.acceptedID = id
            log.events.append("accepted")
        }
        manager.onSessionStarted = { _ in log.events.append("started") }
        manager.onSessionEnded = { _ in log.events.append("ended") }
        manager.onError = { _ in log.events.append("error") }
        manager.onSessionAborted = { id in
            log.abortedID = id
            log.events.append("aborted")
        }

        let imported = await manager.importAudioFile(url: URL(fileURLWithPath: "/nonexistent/meeting-import.m4a"))

        XCTAssertFalse(imported)
        XCTAssertEqual(log.events, ["accepted", "error", "aborted"], "accepted before preparation; aborted, never ended")
        XCTAssertNotNil(log.acceptedID)
        XCTAssertEqual(log.abortedID, log.acceptedID)

        // An import accepted under A never emails once B is signed in.
        let sessionA = UUID()
        XCTAssertFalse(AppState.canSendMeetingCompletionEmail(
            recordingSessionID: sessionA,
            currentSessionID: UUID(),
            isEnabled: true,
            userEmail: "b@example.com",
            hasUnlimitedAccess: true
        ))
    }

    func testAuthSessionSupersededDetectsSignOutAndAccountSwitch() {
        let sessionA = UUID()
        let sessionB = UUID()
        XCTAssertFalse(AppState.isAuthSessionSuperseded(startingSessionID: sessionA, currentSessionID: sessionA))
        XCTAssertFalse(AppState.isAuthSessionSuperseded(startingSessionID: nil, currentSessionID: nil))
        XCTAssertFalse(AppState.isAuthSessionSuperseded(startingSessionID: nil, currentSessionID: sessionB),
                       "work started signed out is not superseded by a sign-in")
        XCTAssertTrue(AppState.isAuthSessionSuperseded(startingSessionID: sessionA, currentSessionID: nil), "signed out")
        XCTAssertTrue(AppState.isAuthSessionSuperseded(startingSessionID: sessionA, currentSessionID: sessionB), "account switch")
    }

    /// A long dictation whose cleaned text still needs a cloud quality
    /// repair (the same input the lint tests use to reach repair).
    private static let repairNeedingTranscript = """
    I don't see the waveform, I don't see the login capability. The launch plan has three parts. First we need to finish the creator brief and make sure the Stripe talking points are accurate. Second we need to confirm the production timeline with Alexa so everyone knows when drafts are due. Third we need to package the reporting plan so the team can see what is working. I also want to keep the next steps clear because the last updates were scattered across email and chat.
    """

    private func makeDictationResult(text: String) -> TranscriptionResult {
        TranscriptionResult(
            text: text,
            rawTranscript: text,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Devin",
            targetBundleId: "com.cognition.devin",
            windowTitle: "Devin",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: nil
        )
    }

    private func cloudTextResponse(_ request: URLRequest, _ text: String) -> (Data, HTTPURLResponse) {
        let body: [String: Any] = ["status": "success", "value": ["text": text, "durationMs": 5]]
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    @MainActor
    private final class RequestLog {
        var paths: [String] = []
        var accounts: [String] = []
    }

    /// Runs the cleanup pipeline for A with real requests. `afterCleanup`
    /// runs once cleanup has returned, before repair could start.
    private func runPipeline(
        afterCleanup: @escaping @MainActor (AuthManager) async throws -> Void
    ) async throws -> (outcome: DictationCleanupPipeline.Outcome, log: RequestLog, authManager: AuthManager) {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let log = RequestLog()
        let transcript = Self.repairNeedingTranscript
        client.performRequestOverride = { request in
            let path = self.path(of: request) ?? "?"
            log.paths.append(path)
            let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
            log.accounts.append(bearer.contains("header-b") ? "b" : bearer.contains("header-a") ? "a" : "?")
            return self.cloudTextResponse(request, path == "cloudProcessing:processQualityRepair"
                ? "Launch plan: finish the creator brief, confirm the timeline with Alexa, and package the reporting plan."
                : transcript)
        }
        try await signIn("a", on: authManager)
        client.hasCloudAccess = true
        let result = makeDictationResult(text: transcript)

        var pipeline = DictationCleanupPipeline(
            convexClient: client,
            cloudProcessingEnabled: true,
            lowLatencyMode: false,
            isLoggedIn: true,
            hasUnlimitedAccess: true,
            isProEntitlement: true,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.finishingBudget = .seconds(30)
        pipeline.cleanupResultProvider = {
            // The real cleanup request, then the hook.
            let cleanup = await client.processDictationCleanupDetailed(
                transcript: transcript,
                windowTitle: result.windowTitle,
                appName: result.targetApp,
                bundleId: result.targetBundleId,
                browserURL: result.browserURL,
                dictionaryTerms: [],
                recentTexts: []
            )
            try? await afterCleanup(authManager)
            return cleanup
        }
        let outcome = await pipeline.resolve(transcript: transcript, result: result, emailMode: .nonEmail)
        return (outcome, log, authManager)
    }

    /// Control: the same dictation with A still signed in goes on to the
    /// cloud quality repair.
    func testDictationCleanupPipelineRunsRepairForSameSession() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let run = try await runPipeline { _ in }

        XCTAssertEqual(run.log.paths.first, "cloudProcessing:processDictationCleanup")
        XCTAssertTrue(run.log.paths.contains("cloudProcessing:processQualityRepair"), "\(run.log.paths)")
        XCTAssertTrue(run.outcome.cleanup.qualityRepairAttempted)
        XCTAssertEqual(Set(run.log.accounts), ["a"])
    }

    /// B signs in after A's cleanup returned and before repair: no repair
    /// (or fallback) request is sent under B.
    func testDictationCleanupPipelineSkipsRepairWhenAccountSwitchesBetweenCleanupAndRepair() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let run = try await runPipeline { authManager in
            try await self.signIn("b", on: authManager)
        }

        XCTAssertEqual(run.log.paths, ["cloudProcessing:processDictationCleanup"], "no repair or fallback sent")
        XCTAssertEqual(run.log.accounts, ["a"])
        XCTAssertFalse(run.outcome.cleanup.qualityRepairAttempted)
        XCTAssertEqual(run.outcome.cleanup.qualityRepairRejectReason, "session_changed")
        assertSignedInAsB(run.authManager)
    }

    /// Cleanup and repair asked for an account that already ended send
    /// nothing.
    func testRepairAndCleanupWithEndedExpectedSessionSendZeroRequests() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.cloudTextResponse(request, "Edited")
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID
        try await signIn("b", on: authManager)
        client.hasCloudAccess = true

        let cleanup = await client.processDictationCleanupDetailed(
            transcript: "um so the meeting is at three",
            windowTitle: nil,
            appName: "Notes",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            expectedSessionID: sessionA
        )
        XCTAssertNil(cleanup.text)
        XCTAssertEqual(cleanup.trace.status, .skipped)
        XCTAssertEqual(cleanup.trace.fallbackReason, "session_changed")

        let repair = await client.repairDictationQuality(
            originalTranscript: "the meeting is at three",
            candidateText: "The meeting is at three",
            issues: ["dropped_words"],
            profile: .default,
            listIntent: .none,
            windowTitle: nil,
            appName: "Notes",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            expectedSessionID: sessionA
        )
        XCTAssertFalse(repair.attempted)
        XCTAssertEqual(repair.rejectReason, "session_changed")

        XCTAssertEqual(requests.count, 0)
        assertSignedInAsB(authManager)
    }

    // MARK: - Round 13: owner-bound meetings, transforms and delivery

    /// Answers every Deepgram proxy request with one segment, counting them.
    private final class DeepgramProxyStub: URLProtocol {
        private static let counter = OSAllocatedUnfairLock(initialState: 0)
        static var requestCount: Int { counter.withLock { $0 } }
        static func reset() { counter.withLock { $0 = 0 } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.counter.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"status":"success","value":"hello from the meeting"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// Hands out credentials in order, one per call (the last one repeats):
    /// models who is signed in at each check.
    private final class CredentialSequence: Sendable {
        private let state: OSAllocatedUnfairLock<(index: Int, items: [MeetingDeepgramBackend.ConvexCredentials?])>

        init(_ items: [MeetingDeepgramBackend.ConvexCredentials?]) {
            state = OSAllocatedUnfairLock(initialState: (0, items))
        }

        func next() -> MeetingDeepgramBackend.ConvexCredentials? {
            state.withLock { state in
                let item = state.items[min(state.index, state.items.count - 1)]
                state.index += 1
                return item
            }
        }
    }

    private func deepgramBackend(_ sequence: CredentialSequence) -> MeetingDeepgramBackend {
        DeepgramProxyStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeepgramProxyStub.self]
        return MeetingDeepgramBackend(
            credentialsProvider: { sequence.next() },
            baseURL: URL(string: "https://deepgram-proxy.test")!,
            session: URLSession(configuration: configuration)
        )
    }

    private static let sessionA = UUID()
    private static let credentialsA = MeetingDeepgramBackend.ConvexCredentials(userID: "user-a", bearerToken: "token-a", sessionID: sessionA)
    private static let credentialsB = MeetingDeepgramBackend.ConvexCredentials(userID: "user-b", bearerToken: "token-b", sessionID: UUID())
    private static let credentialsA2 = MeetingDeepgramBackend.ConvexCredentials(userID: "user-a", bearerToken: "token-a2", sessionID: UUID())
    private static let speech = [Float](repeating: 0.01, count: 16_000)

    private func assertMissingCloudSession(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected missingCloudSession", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? MeetingDeepgramBackendError, .missingCloudSession, "\(error)", file: file, line: line)
        }
    }

    /// Prepared for A: segment 1 goes out; once B is signed in, segment 2
    /// sends nothing.
    func testDeepgramStopsSendingWhenAnotherAccountSignsIn() async throws {
        // prepare; seg1 pre-encode, pre-send, post-response; seg2 pre-encode
        let backend = deepgramBackend(CredentialSequence([
            Self.credentialsA, Self.credentialsA, Self.credentialsA, Self.credentialsA, Self.credentialsB,
        ]))
        try await backend.prepare { _ in }
        let first = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(first.first?.text, "hello from the meeting")
        XCTAssertEqual(DeepgramProxyStub.requestCount, 1)

        await assertMissingCloudSession {
            _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
        }
        XCTAssertEqual(DeepgramProxyStub.requestCount, 1, "nothing sent under B")
    }

    /// The same user signing in again is a new session: still not the
    /// meeting's owner.
    func testDeepgramStopsSendingWhenTheSameUserSignsInAgain() async throws {
        let backend = deepgramBackend(CredentialSequence([
            Self.credentialsA, Self.credentialsA, Self.credentialsA, Self.credentialsA, Self.credentialsA2,
        ]))
        try await backend.prepare { _ in }
        _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))

        await assertMissingCloudSession {
            _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
        }
        XCTAssertEqual(DeepgramProxyStub.requestCount, 1)
    }

    /// B signs in while A's segment is out: its answer is dropped.
    func testDeepgramDropsASegmentAnsweredAfterTheAccountChanged() async throws {
        // prepare, pre-encode (A), pre-send (A), after the response (B)
        let backend = deepgramBackend(CredentialSequence([
            Self.credentialsA, Self.credentialsA, Self.credentialsA, Self.credentialsB,
        ]))
        try await backend.prepare { _ in }

        await assertMissingCloudSession {
            _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
        }
        XCTAssertEqual(DeepgramProxyStub.requestCount, 1, "the one request was in flight; its answer was dropped")
    }

    /// A meeting recorded signed out has no cloud credentials, even after
    /// someone signs in elsewhere.
    func testDeepgramForASignedOutOwnerNeverPrepares() async {
        let backend = deepgramBackend(CredentialSequence([nil]))
        await assertMissingCloudSession {
            try await backend.prepare { _ in }
        }
        do {
            _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
            XCTFail("transcribed without a prepared owner")
        } catch {
            guard case MeetingTranscriptionBackendError.notPrepared = error else {
                return XCTFail("expected notPrepared, got \(error)")
            }
        }
        XCTAssertEqual(DeepgramProxyStub.requestCount, 0)
    }

    /// A's meeting summary asked for after B signed in: nothing is sent, and
    /// the automatic enhancement falls back to on-device notes.
    func testMeetingSummaryAndEnhancementForAnEndedOwnerSendNothing() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.cloudTextResponse(request, "## Summary\nCloud notes")
        }
        try await signIn("a", on: authManager)
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        try await signIn("b", on: authManager)
        client.hasCloudAccess = true

        let summary = await client.summarizeMeetingDetailed(
            transcript: "You: Let's ship on Friday.",
            appName: "Zoom",
            durationSeconds: 600,
            expectedSessionID: sessionA
        )
        XCTAssertEqual(summary, .failure(.signInRequired))

        let context = MeetingIntelligenceContext(
            title: "Planning",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 600,
            appName: "Zoom",
            attendees: [],
            humanNotes: "Ship on Friday",
            enhancedNotes: nil,
            transcriptLines: [],
            bookmarks: []
        )
        let notes = await MeetingIntelligenceService.enhance(
            context: context,
            template: try XCTUnwrap(MeetingTemplate.builtInTemplates.first),
            mode: .cloud,
            allowCloud: true,
            convexClient: client,
            expectedSessionID: sessionA
        )
        XCTAssertNotEqual(notes.engineName, "Cloud AI")
        XCTAssertEqual(requests.count, 0)
        assertSignedInAsB(authManager)
    }

    /// A selection transform for A asked for after B signed in sends nothing.
    func testSelectionTransformForAnEndedCaptureSessionSendsNothing() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.cloudTextResponse(request, "Edited")
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID
        try await signIn("b", on: authManager)
        client.hasCloudAccess = true

        let result = await client.transformSelection(
            command: "make it shorter",
            selectedText: "Hello there, my good friend, how are you doing today?",
            windowTitle: nil,
            appName: "Notes",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            expectedSessionID: sessionA
        )
        XCTAssertEqual(result, .failure(.sessionSuperseded))
        XCTAssertEqual(requests.count, 0)
    }

    /// On an `.uncertain` sanitizer retry (e.g. leaked `<app>` tag), Convex keeps
    /// `intentMode: "auto"` instead of forcing `strictReplacementOnly`, and honors
    /// a `"replace"` outcome returned on retry.
    func testSelectionTransformUncertainSanitizerRetryPreservesAutoIntentAndAllowsReplace() async throws {
        let snapshot = takeSnapshot()
        let restoreFeatures = withCloudFeaturesEnabled()
        defer {
            restoreFeatures()
            restore(snapshot)
        }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        try await signIn("a", on: authManager)
        client.hasCloudAccess = true

        @MainActor
        final class RetryCapture {
            var bodies: [[String: Any]] = []
        }
        let capture = RetryCapture()

        client.performRequestOverride = { request in
            let parsed = (request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            let args = (parsed["args"] as? [String: Any]) ?? [:]
            capture.bodies.append(args)

            let value: [String: Any]
            if capture.bodies.count == 1 {
                value = [
                    "text": "How do people get the app? <app>T3 Code | parakeet-swift</app>",
                    "durationMs": 12,
                    "intent": "edit",
                ]
            } else {
                value = [
                    "text": "",
                    "durationMs": 9,
                    "intent": "replace",
                ]
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["status": "success", "value": value])) ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let result = await client.transformSelection(
            command: "How do people get the app?",
            selectedText: "Quarterly forecast notes.",
            windowTitle: "parakeet-swift",
            appName: "T3 Code",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            intentMode: .uncertain
        )

        XCTAssertEqual(result, .success(.replace))
        XCTAssertEqual(capture.bodies.count, 2)
        XCTAssertEqual(capture.bodies[1]["retryReason"] as? String, "prompt-markup-leak")
        XCTAssertEqual(capture.bodies[1]["intentMode"] as? String, "auto")
        XCTAssertNil(capture.bodies[1]["strictReplacementOnly"])
        let retryCommand = (capture.bodies[1]["command"] as? String) ?? ""
        XCTAssertTrue(retryCommand.contains("prompt-markup-leak"))
        XCTAssertTrue(retryCommand.contains(#"return intent "replace""#))
        XCTAssertFalse(retryCommand.contains("Return only the replacement text for the selected text."))

        // Even if the server's editRepeatsSpeech misses because retryArgs["command"]
        // was augmented, echoing the original spoken command as an edit on retry
        // is still promoted client-side to .replace.
        capture.bodies.removeAll()
        client.performRequestOverride = { request in
            let parsed = (request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            let args = (parsed["args"] as? [String: Any]) ?? [:]
            capture.bodies.append(args)

            let value: [String: Any]
            if capture.bodies.count == 1 {
                value = [
                    "text": "how do people get the app <app>T3 Code | parakeet-swift</app>",
                    "durationMs": 12,
                    "intent": "edit",
                ]
            } else {
                value = [
                    "text": "how do people get the app",
                    "durationMs": 9,
                    "intent": "edit",
                ]
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["status": "success", "value": value])) ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let echoedRetryResult = await client.transformSelection(
            command: "how do people get the app",
            selectedText: "\u{FFFC}Quarterly forecast notes.",
            windowTitle: "parakeet-swift",
            appName: "T3 Code",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            intentMode: .uncertain
        )
        XCTAssertEqual(echoedRetryResult, .success(.replace))
        XCTAssertEqual(capture.bodies.count, 2)
        XCTAssertEqual(capture.bodies[0]["selectedText"] as? String, "Quarterly forecast notes.")
        XCTAssertEqual(capture.bodies[1]["selectedText"] as? String, "Quarterly forecast notes.")

        // In likely-edit mode, echoing the instruction triggers retry rather than pasting it.
        capture.bodies.removeAll()
        client.performRequestOverride = { request in
            let parsed = (request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            let args = (parsed["args"] as? [String: Any]) ?? [:]
            capture.bodies.append(args)

            let value: [String: Any]
            if capture.bodies.count == 1 {
                value = ["text": "make this shorter", "durationMs": 10, "intent": "edit"]
            } else {
                value = ["text": "Quarterly notes.", "durationMs": 8, "intent": "edit"]
            }
            let data = (try? JSONSerialization.data(withJSONObject: ["status": "success", "value": value])) ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let likelyEditResult = await client.transformSelection(
            command: "make this shorter",
            selectedText: "Quarterly forecast notes.",
            windowTitle: nil,
            appName: "Notes",
            bundleId: nil,
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            intentMode: .likelyEdit
        )
        XCTAssertEqual(likelyEditResult, .success(.edited("Quarterly notes.")))
        XCTAssertEqual(capture.bodies.count, 2)
        XCTAssertEqual(capture.bodies[1]["retryReason"] as? String, "command-echo")
    }

    func testCloudProcessingForCaptureRequiresTheCapturingSession() {
        let sessionA = UUID()
        let sessionB = UUID()
        XCTAssertTrue(AppState.allowsCloudProcessingForCapture(captureSessionID: sessionA, currentSessionID: sessionA, isLoggedIn: true))
        XCTAssertFalse(AppState.allowsCloudProcessingForCapture(captureSessionID: nil, currentSessionID: sessionB, isLoggedIn: true),
                       "recorded signed out, B signed in since")
        XCTAssertFalse(AppState.allowsCloudProcessingForCapture(captureSessionID: sessionA, currentSessionID: sessionB, isLoggedIn: true))
        XCTAssertFalse(AppState.allowsCloudProcessingForCapture(captureSessionID: sessionA, currentSessionID: nil, isLoggedIn: false))
        XCTAssertFalse(AppState.allowsCloudProcessingForCapture(captureSessionID: sessionA, currentSessionID: sessionA, isLoggedIn: false))
    }

    func testAuthSessionGuardTruthTable() {
        let sessionA = UUID()
        let sessionB = UUID()
        let ownedByA = AppState.AuthSessionGuard.requireSession(sessionA)
        XCTAssertFalse(ownedByA.isSuperseded(currentSessionID: sessionA))
        XCTAssertTrue(ownedByA.isSuperseded(currentSessionID: nil))
        XCTAssertTrue(ownedByA.isSuperseded(currentSessionID: sessionB))
        let signedOut = AppState.AuthSessionGuard.requireSession(nil)
        XCTAssertFalse(signedOut.isSuperseded(currentSessionID: nil))
        XCTAssertFalse(signedOut.isSuperseded(currentSessionID: sessionB))
    }

    @MainActor
    private final class SessionChangeLog {
        var changes: [(UUID?, UUID?)] = []
    }

    /// The session-change callback fires for every real change, after the
    /// new session is in place, and not for a sign-out while signed out.
    func testActiveSessionChangeCallbackFiresOnEveryChange() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let log = SessionChangeLog()
        authManager.onActiveSessionChanged = { previous, current in
            XCTAssertEqual(authManager.activeSessionID, current, "already updated")
            log.changes.append((previous, current))
        }

        authManager.logout()
        XCTAssertTrue(log.changes.isEmpty, "signed out already: no change")

        try await signIn("a", on: authManager)
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        try await signIn("b", on: authManager)
        let sessionB = try XCTUnwrap(authManager.activeSessionID)
        authManager.logout()
        authManager.logout()

        XCTAssertEqual(log.changes.count, 3)
        XCTAssertEqual(log.changes[0].0, nil)
        XCTAssertEqual(log.changes[0].1, sessionA)
        XCTAssertEqual(log.changes[1].0, sessionA)
        XCTAssertEqual(log.changes[1].1, sessionB)
        XCTAssertEqual(log.changes[2].0, sessionB)
        XCTAssertEqual(log.changes[2].1, nil)
    }

    @MainActor
    private final class PasteProbe {
        var posts = 0
    }

    /// A delivery waits to post ⌘V when the account signs out. The session
    /// change cancels the delivery task at once, so ⌘V is never posted.
    func testSignOutCancelsADeliveryBeforeThePasteShortcut() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        try await signIn("a", on: authManager)

        let probe = PasteProbe()
        let gate = Gate()
        let pasteManager = PasteManager(pasteboard: NSPasteboard(name: NSPasteboard.Name("resonant-test-\(UUID().uuidString)")))
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in await gate.wait() },
            postPasteShortcut: { probe.posts += 1; return true }
        )
        let delivery = Task { @MainActor in
            await pasteManager.simulateCmdV(
                expectedTargetApplication: nil,
                targetActivatedDuringDelivery: true,
                selectionRestoredDuringDelivery: false
            )
        }
        // What AppState does: a session change cancels the account's delivery.
        authManager.onActiveSessionChanged = { _, _ in delivery.cancel() }
        await waitUntil { gate.isWaiting }

        authManager.logout()
        gate.open()
        let posted = await delivery.value

        XCTAssertFalse(posted)
        XCTAssertEqual(probe.posts, 0, "⌘V never posted after the sign-out")

        // And a delivery that starts in a cancelled task does nothing at all.
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await pasteManager.deliverWithOutcome(
                text: "A's words",
                copyToClipboard: true,
                autoPaste: true,
                autoSend: false,
                targetApplication: nil
            )
        }
        let outcome = await cancelled.value
        XCTAssertFalse(outcome.delivered)
        XCTAssertFalse(outcome.partiallyDelivered)
        XCTAssertFalse(outcome.copiedToClipboard)
        XCTAssertEqual(probe.posts, 0)
    }

    // MARK: - Round 14

    /// The account changes while the segment is encoded, before it is sent:
    /// nothing goes out.
    func testDeepgramRechecksTheOwnerRightBeforeSending() async throws {
        for changed in [Self.credentialsB, nil] {
            // prepare, pre-encode (A), pre-send (changed)
            let backend = deepgramBackend(CredentialSequence([Self.credentialsA, Self.credentialsA, changed]))
            try await backend.prepare { _ in }
            await assertMissingCloudSession {
                _ = try await backend.transcribeSegments(Self.speech, locale: Locale(identifier: "en_US"))
            }
            XCTAssertEqual(DeepgramProxyStub.requestCount, 0, "changed to \(String(describing: changed?.userID))")
        }
    }

    @MainActor
    private final class TypedChunks {
        var chunks: [String] = []
    }

    private func makeTypingPasteManager(
        pasteOperation: PasteManager.PasteOperation? = nil
    ) -> (PasteManager, NSPasteboard) {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("resonant-test-\(UUID().uuidString)"))
        let pasteManager = PasteManager(
            pasteboard: pasteboard,
            recoveryClipboardHoldDuration: .milliseconds(10),
            pasteOperation: pasteOperation
        )
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in },
            postPasteShortcut: { true }
        )
        return (pasteManager, pasteboard)
    }

    private static let longDictation = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 12)

    /// A typed insertion is between chunks when the account signs out: the
    /// rest is never typed, and the insertion reports a partial delivery.
    func testSignOutStopsTypingTheRemainingChunks() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        try await signIn("a", on: authManager)
        let (pasteManager, _) = makeTypingPasteManager()
        let typed = TypedChunks()
        let gate = Gate()
        pasteManager.directTypingHooks = .init(
            sleep: { _ in await gate.wait() },
            postChunk: { typed.chunks.append($0) }
        )
        authManager.onActiveSessionChanged = { _, _ in pasteManager.abortActiveDeliveryForSessionChange() }

        let typing = Task { @MainActor in await pasteManager.typeText(Self.longDictation) }
        await waitUntil { gate.isWaiting }
        XCTAssertEqual(typed.chunks.count, 1, "the first chunk is the commit point")

        authManager.logout()
        gate.open()
        let completed = await typing.value

        XCTAssertFalse(completed)
        XCTAssertEqual(typed.chunks.count, 1, "nothing typed after the sign-out")
        XCTAssertEqual(pasteManager.lastDeliveryFailure, .partialDelivery)
    }

    /// Control: without a sign-out every chunk is typed.
    func testTypingCompletesEveryChunkWhileTheAccountStays() async {
        let (pasteManager, _) = makeTypingPasteManager()
        let typed = TypedChunks()
        pasteManager.directTypingHooks = .init(sleep: { _ in }, postChunk: { typed.chunks.append($0) })

        let completed = await pasteManager.typeText(Self.longDictation)

        XCTAssertTrue(completed)
        XCTAssertGreaterThan(typed.chunks.count, 1)
        XCTAssertEqual(typed.chunks.joined(), Self.longDictation)
    }

    /// An auto-send delivery is out when the account signs out: no Return,
    /// and the recovery copy is never written to the clipboard. (Escape
    /// alone would still keep the recovery copy, as before.)
    func testSignOutDuringAutoSendWritesNoRecoveryClipboard() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        for abortsForSessionChange in [true, false] {
            let authManager = AuthManager()
            try await signIn("a", on: authManager)
            let gate = Gate()
            let (pasteManager, pasteboard) = makeTypingPasteManager(pasteOperation: { text, _ in
                await gate.wait()
                // Pasted, but the auto-send Return never went out.
                return PasteManager.DeliveryOutcome(delivered: true, sent: false, receipt: nil, requestedText: text)
            })
            let changeCountBefore = pasteboard.changeCount
            let delivery = Task { @MainActor in
                await pasteManager.deliverWithOutcome(
                    text: "A's words",
                    copyToClipboard: false,
                    autoPaste: true,
                    autoSend: true,
                    targetApplication: nil
                )
            }
            authManager.onActiveSessionChanged = { _, _ in
                delivery.cancel()
                if abortsForSessionChange { pasteManager.abortActiveDeliveryForSessionChange() }
            }
            await waitUntil { gate.isWaiting }
            authManager.logout()
            gate.open()
            let outcome = await delivery.value

            XCTAssertFalse(outcome.sent)
            if abortsForSessionChange {
                XCTAssertFalse(outcome.copiedToClipboard, "no recovery copy for an account that left")
                XCTAssertEqual(pasteboard.changeCount, changeCountBefore, "the clipboard was not written")
                XCTAssertNil(pasteboard.string(forType: .string))
            } else {
                XCTAssertTrue(outcome.copiedToClipboard, "control: a plain cancel keeps the recovery copy")
            }
            pasteboard.releaseGlobally()
        }
    }

    /// Rolling back a dictation removes its archive Markdown and audio and
    /// its stream event and audio, and leaves other entries alone.
    func testRollbackRemovesArchiveAndStreamFilesOfOneEntry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantRollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let recordingURL = root.appendingPathComponent("capture.caf")
        try Data(repeating: 1, count: 64).write(to: recordingURL)
        let date = Date(timeIntervalSince1970: 1_711_800_000)
        let result = TranscriptionResult(
            text: "Rolled back", rawTranscript: "Rolled back", duration: 1,
            captureDiagnostics: nil, recordingURL: recordingURL, selectedText: nil, selectedRange: nil,
            targetApp: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        func makeEntry(_ text: String) -> DictationEntry {
            DictationEntry.make(
                id: UUID(), text: text, context: result.capturedContext,
                wordCount: 2, duration: 1, mode: .dictation, date: date
            )
        }

        let archive = ArchiveWriter(appSupportRoot: root)
        let rolledBack = makeEntry("Rolled back")
        _ = await archive.writeDictation(entry: rolledBack, rawTranscript: nil, deliveredText: nil, recordingURL: recordingURL)
        let archivedAudio = try XCTUnwrap(rolledBack.audioPath)
        let archivedAudioURL = root.appendingPathComponent(archivedAudio)
        let dayDir = archivedAudioURL.deletingLastPathComponent()
        func archiveFiles(for entry: DictationEntry) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dayDir.path)) ?? [])
                .filter { $0.contains(entry.id.uuidString.lowercased()) }
        }
        XCTAssertEqual(archiveFiles(for: rolledBack).count, 2, "markdown and audio")

        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        let streamEntry = makeEntry("Rolled back")
        let keptEntry = makeEntry("Kept")
        let wroteRolledBack = await stream.writeDictationEvent(
            result: result, resolvedText: "Rolled back", entry: streamEntry,
            autoPasted: false, autoSent: false, copiedToClipboard: false,
            saveAudioEnabled: true, includeContextMetadata: false
        )
        let wroteKept = await stream.writeDictationEvent(
            result: result, resolvedText: "Kept", entry: keptEntry,
            autoPasted: false, autoSent: false, copiedToClipboard: false,
            saveAudioEnabled: false, includeContextMetadata: false
        )
        XCTAssertTrue(wroteRolledBack)
        XCTAssertTrue(wroteKept)
        let streamDir = root.appendingPathComponent("stream", isDirectory: true)
        let eventsDir = streamDir.appendingPathComponent("events", isDirectory: true)
        let audioDir = streamDir.appendingPathComponent("audio", isDirectory: true)
        let eventsFile = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: eventsDir, includingPropertiesForKeys: nil).first)
        func eventIDs() throws -> [String] {
            try Data(contentsOf: eventsFile).split(separator: 0x0A).compactMap {
                (try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])?["id"] as? String
            }
        }
        XCTAssertEqual(try eventIDs(), [streamEntry.id.uuidString, keptEntry.id.uuidString])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioDir.appendingPathComponent("\(streamEntry.id.uuidString).caf").path))

        await archive.removeDictation(id: rolledBack.id, date: date, audioRelativePath: rolledBack.audioPath)
        await stream.removeEvent(id: streamEntry.id, date: date)

        XCTAssertTrue(archiveFiles(for: rolledBack).isEmpty, "markdown and audio removed")
        XCTAssertEqual(try eventIDs(), [keptEntry.id.uuidString], "only the rolled-back event removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioDir.appendingPathComponent("\(streamEntry.id.uuidString).caf").path))
        await stream.quiesceForWorkspaceClear()
    }

    /// Memo and journal cloud work for an account that has ended sends
    /// nothing; the journal falls back to its on-device summary.
    func testJournalAndMemoWorkForAnEndedOwnerSendNothing() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let journalSummaries = settings.journalSummarizationEnabled
        defer {
            settings.journalSummarizationEnabled = journalSummaries
            restore(snapshot)
        }
        settings.journalSummarizationEnabled = true

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.cloudTextResponse(request, "Cloud text")
        }
        try await signIn("a", on: authManager)
        let sessionA = try XCTUnwrap(authManager.activeSessionID)
        try await signIn("b", on: authManager)
        client.hasCloudAccess = true

        let memo = await client.processMemoDetailed(text: "A memo", expectedSessionID: sessionA)
        XCTAssertEqual(memo, .failure(.signInRequired))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantJournal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let day = Date(timeIntervalSince1970: 1_711_800_000)
        let contextSource = TranscriptionResult(
            text: "", rawTranscript: "", duration: 1,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes", windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        for minute in 0..<3 {
            let words = String(repeating: "We reviewed the launch plan and the reporting timeline together. ", count: 4)
            let entry = DictationEntry.make(
                id: UUID(), text: words, context: contextSource.capturedContext,
                wordCount: words.split(separator: " ").count, duration: 10, mode: .dictation,
                date: day.addingTimeInterval(TimeInterval(minute * 60))
            )
            let saved = await dataStore.save(entry)
            XCTAssertTrue(saved)
        }
        let journal = JournalManager()
        await journal.load(from: dataStore, convexClient: client)

        let local = await journal.generate(for: day, allowCloud: false)
        XCTAssertNotNil(local.day)
        XCTAssertFalse(local.usedCloudFeatures)

        let owned = await journal.generate(for: day, allowCloud: true, expectedSessionID: sessionA)
        XCTAssertNotNil(owned.day)
        XCTAssertFalse(owned.usedCloudFeatures, "A's journal is not summarized under B")
        XCTAssertEqual(requests.count, 0)
    }

    @MainActor
    private final class ActiveSessionBox {
        var current: UUID?
    }

    private func meetingSessionInfo() -> MeetingSessionInfo {
        MeetingSessionInfo(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_711_800_000),
            detectedApp: nil,
            suggestedTitle: "Planning",
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings/test.jsonl",
            jsonlURL: URL(fileURLWithPath: "/dev/null")
        )
    }

    private static let webhookSnapshot = MeetingWebhookSender.EntrySnapshot(
        displayTitle: "Planning", userNotes: nil, postMeetingNotes: nil, summary: nil,
        calendarEventID: nil, scheduledStartAt: nil, scheduledEndAt: nil, organizerName: nil,
        attendeeNames: [], speakerAliases: [:], conferencingURL: nil, calendarName: nil,
        recordingOrigin: nil, markdownPath: nil, audioPath: nil
    )

    /// Meeting webhooks are queued and sent only while the meeting's owner
    /// session is signed in.
    func testMeetingWebhooksStayWithTheirOwnerSession() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantWebhooks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        DeepgramProxyStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeepgramProxyStub.self]
        let outbox = MeetingWebhookOutbox(fileURL: root.appendingPathComponent("outbox.json"))
        let sender = MeetingWebhookSender(outbox: outbox, urlSession: URLSession(configuration: configuration))
        let sessionA = UUID()
        let sessionB = UUID()
        let active = ActiveSessionBox()
        sender.configure(secretProvider: { .available("") }, activeSessionProvider: { active.current })
        let webhookURL = "https://hooks.test/meeting"

        // B is signed in: A's meeting queues nothing.
        active.current = sessionB
        await sender.enqueueStarted(
            session: meetingSessionInfo(), entrySnapshot: Self.webhookSnapshot,
            webhookURL: webhookURL, ownerSessionID: sessionA
        )
        let queuedUnderB = await outbox.recent()
        XCTAssertTrue(queuedUnderB.isEmpty)

        // Queued under A; A signs out and B signs in before it is delivered.
        active.current = sessionA
        await sender.enqueueStarted(
            session: meetingSessionInfo(), entrySnapshot: Self.webhookSnapshot,
            webhookURL: webhookURL, ownerSessionID: sessionA
        )
        active.current = sessionB
        let queuedEnvelopes = await outbox.recent()
        let queued = try XCTUnwrap(queuedEnvelopes.first)
        XCTAssertEqual(queued.ownerSessionID, sessionA)
        await sender.deliver(queued)
        let afterDeliverEnvelopes = await outbox.recent()
        let afterDeliver = try XCTUnwrap(afterDeliverEnvelopes.first)
        XCTAssertEqual(afterDeliver.state, .dropped)

        // And a pending one is dropped outright when its session ends (as
        // AppState does on sign-out, once the session has changed).
        active.current = sessionA
        await sender.enqueueStarted(
            session: meetingSessionInfo(), entrySnapshot: Self.webhookSnapshot,
            webhookURL: webhookURL, ownerSessionID: sessionA
        )
        active.current = nil
        await sender.dropPendingForEndedSession(sessionA)
        let pending = await outbox.pendingEnvelopes()
        XCTAssertTrue(pending.isEmpty)

        XCTAssertEqual(DeepgramProxyStub.requestCount, 0, "no webhook request was sent")
    }

    // MARK: - Round 15

    private func makeTestAppState() -> AppState {
        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        // The test switches accounts on this AppState; its session-change
        // handler would also prune the app's real shared webhook outbox.
        appState.authManager.onActiveSessionChanged = nil
        return appState
    }

    /// Waits (in real time) until `condition` holds or `timeout` passes.
    private func waitFor(
        _ condition: @MainActor () -> Bool,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition never held", file: file, line: line)
    }

    private func makeProAppState(log: RequestLog) async throws -> AppState {
        let appState = makeTestAppState()
        appState.convexClient.performRequestOverride = { request in
            log.paths.append(self.path(of: request) ?? "?")
            let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
            log.accounts.append(bearer.contains("header-b") ? "b" : bearer.contains("header-a") ? "a" : "?")
            return self.cloudTextResponse(request, "Launch plan review")
        }
        try await signIn("a", on: appState.authManager)
        appState.convexClient.subscriptionTier = "pro"
        appState.convexClient.hasCloudAccess = true
        appState.refreshPremiumFeatureAccess()
        appState.memoEnrichmentDelayForTesting = .milliseconds(50)
        return appState
    }

    private static let memoText = String(
        repeating: "We agreed to ship the release notes on Friday and review the launch plan next week. ",
        count: 3
    )

    /// A memo recorded by A is enriched (title, distillation) only under A:
    /// not once B has signed in, before or during the enrichment delay.
    func testMemoEnrichmentStaysWithTheMemosOwner() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        enum Switch: CaseIterable { case none, beforeScheduling, duringDelay }
        for timing in Switch.allCases {
            let log = RequestLog()
            let appState = try await makeProAppState(log: log)
            XCTAssertTrue(appState.subscriptionAccess.snapshot.hasUnlimitedAccess)
            let sessionA = appState.authManager.activeSessionID
            if timing == .beforeScheduling {
                try await signIn("b", on: appState.authManager)
            }
            let memo = await appState.memoManager.save(text: Self.memoText, duration: 30).memo
            appState.scheduleMemoEnrichmentForTesting(memo: memo, text: Self.memoText, ownerSessionID: sessionA)
            if timing == .duringDelay {
                try await signIn("b", on: appState.authManager)
            }

            if timing == .none {
                await waitFor { log.paths.count >= 2 }
                XCTAssertEqual(log.paths, ["cloudProcessing:processMemo", "cloudProcessing:processMemo"])
                XCTAssertEqual(Set(log.accounts), ["a"])
            } else {
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(log.paths.isEmpty, "\(timing): A's memo was sent under B")
            }
        }
    }

    /// A journal refresh started under A keeps A for every stage: once B
    /// signs in during the first cloud call, no later stage is sent.
    func testJournalRefreshKeepsOneOwnerAcrossItsStages() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let journalSummaries = settings.journalSummarizationEnabled
        defer {
            settings.journalSummarizationEnabled = journalSummaries
            restore(snapshot)
        }
        settings.journalSummarizationEnabled = true

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let log = RequestLog()
        client.performRequestOverride = { request in
            log.paths.append(self.path(of: request) ?? "?")
            if log.paths.count == 1 {
                // B signs in while A's first stage is out.
                try await self.signIn("b", on: authManager)
            }
            return self.cloudTextResponse(request, "A summary")
        }
        try await signIn("a", on: authManager)
        client.hasCloudAccess = true

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantJournalPin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let contextSource = TranscriptionResult(
            text: "", rawTranscript: "", duration: 1,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes", windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        let day = Date(timeIntervalSince1970: 1_711_800_000)
        for minute in 0..<3 {
            let words = String(repeating: "We reviewed the launch plan and the reporting timeline together. ", count: 4)
            let entry = DictationEntry.make(
                id: UUID(), text: words, context: contextSource.capturedContext,
                wordCount: words.split(separator: " ").count, duration: 10, mode: .dictation,
                date: day.addingTimeInterval(TimeInterval(minute * 60))
            )
            let saved = await dataStore.save(entry)
            XCTAssertTrue(saved)
        }
        let journal = JournalManager()
        await journal.load(from: dataStore, convexClient: client)

        let outcome = await journal.generate(for: day)

        XCTAssertNotNil(outcome.day)
        XCTAssertEqual(log.paths.count, 1, "only A's first stage went out: \(log.paths)")
        assertSignedInAsB(authManager)
    }

    /// The account signs out while a delivered dictation is in post-delivery
    /// personalization: nothing more is committed or shown for it — no
    /// recovery, completion notice or usage under the new account.
    func testSignOutDuringPersonalizationDropsTheDeliveredDictation() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let autoPaste = settings.autoPasteEnabled
        let copy = settings.copyToClipboardEnabled
        defer {
            settings.autoPasteEnabled = autoPaste
            settings.copyToClipboardEnabled = copy
            restore(snapshot)
        }
        // Delivery touches neither the focused app nor the clipboard.
        settings.autoPasteEnabled = false
        settings.copyToClipboardEnabled = false

        let log = RequestLog()
        let appState = makeTestAppState()
        appState.convexClient.performRequestOverride = { request in
            log.paths.append(self.path(of: request) ?? "?")
            return self.ok(request, #"{"status":"success","value":{"success":true,"weekId":"w","date":"d"}}"#)
        }
        try await signIn("a", on: appState.authManager)
        let sessionA = appState.authManager.activeSessionID
        let gate = Gate()
        appState.deliveryPersonalizationRouter.beforeRegisterOutcomeForTesting = { await gate.wait() }

        let result = TranscriptionResult(
            text: "Ship the release notes on Friday", rawTranscript: "Ship the release notes on Friday", duration: 2,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        let run = Task { @MainActor in
            // A recovery ID with no marker: recovery reads only, writes nothing.
            await appState.handleDictationResultForTesting(
                result,
                captureRecoveryID: UUID(),
                startingAuthSessionID: sessionA
            )
        }
        await waitFor { gate.isWaiting }
        try await signIn("b", on: appState.authManager)
        gate.open()
        await run.value
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertNil(appState.pendingDeliveryRecoveryID)
        XCTAssertEqual(appState.notchCoordinator.state, .idle, "no completion shown for A's dictation under B")
        XCTAssertTrue(log.paths.isEmpty, "no usage recorded: \(log.paths)")
    }

    // MARK: Webhooks across sign-out and relaunch

    private final class LockedSession: Sendable {
        private let state: OSAllocatedUnfairLock<UUID?>
        init(_ value: UUID?) { state = OSAllocatedUnfairLock(initialState: value) }
        var value: UUID? { state.withLock { $0 } }
        func set(_ value: UUID?) { state.withLock { $0 = value } }
    }

    /// Answers webhook posts with a configurable status, counting them; can
    /// sign the owner out while a request is in flight.
    private final class WebhookStub: URLProtocol {
        struct Config: Sendable {
            var count = 0
            var status = 200
            var signOutDuringRequest: LockedSession?
        }
        static let config = OSAllocatedUnfairLock(initialState: Config())
        static var requestCount: Int { config.withLock { $0.count } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let (status, session) = Self.config.withLock { config -> (Int, LockedSession?) in
                config.count += 1
                return (config.status, config.signOutDuringRequest)
            }
            session?.set(nil)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func webhookSession() -> URLSession {
        WebhookStub.config.withLock { $0 = WebhookStub.Config() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebhookStub.self]
        return URLSession(configuration: configuration)
    }

    private func pendingEnvelope(owner: UUID?, state: MeetingWebhookOutbox.State = .pending) -> MeetingWebhookOutbox.Envelope {
        let payload = MeetingWebhookSender.MeetingPayload(
            event: "meeting.completed",
            deliveryId: UUID().uuidString,
            generatedAt: "2026-11-28T10:00:00Z",
            meeting: .init(
                meetingId: UUID().uuidString, title: "Planning", startedAt: "2026-11-28T09:00:00Z",
                endedAt: nil, scheduledStartAt: nil, scheduledEndAt: nil, durationSeconds: 60, wordCount: 10,
                detectedApp: nil, calendarEventId: nil, organizer: nil, attendees: [], conferencingURL: nil,
                calendarName: nil, recordingOrigin: nil, notes: nil, postMeetingNotes: nil, summary: nil,
                markdownPath: nil, audioPath: nil
            ),
            transcript: nil,
            fullTranscript: nil
        )
        return MeetingWebhookOutbox.Envelope(
            id: UUID(), event: "meeting.completed", webhookURL: Self.webhookURL, payload: payload,
            createdAt: Date(), state: state, attempts: state == .failed ? 1 : 0, lastError: nil,
            lastStatusCode: nil, lastAttemptAt: nil, nextAttemptAt: state == .pending ? Date() : nil,
            ownerSessionID: owner
        )
    }

    private static let webhookURL = "https://hooks.test/meeting"

    private func makeTempDirectory(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Webhooks queued before owners were recorded belong to no account:
    /// reconcile, delivery and manual retry all refuse them.
    func testLegacyOwnerlessWebhooksAreNeverSent() async throws {
        let root = try makeTempDirectory("ResonantLegacyWebhooks")
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = MeetingWebhookOutbox(fileURL: root.appendingPathComponent("outbox.json"))
        let sender = MeetingWebhookSender(outbox: outbox, urlSession: webhookSession())
        let sessionA = UUID()
        sender.configure(secretProvider: { .available("") }, activeSessionProvider: { sessionA })

        let reconciled = pendingEnvelope(owner: nil)
        await outbox.enqueue(reconciled)
        await sender.reconcileDestination(currentURL: Self.webhookURL, isEnabled: true)
        let afterReconcile = await outbox.recent().first { $0.id == reconciled.id }
        XCTAssertEqual(afterReconcile?.state, .dropped)

        let delivered = pendingEnvelope(owner: nil)
        await outbox.enqueue(delivered)
        await sender.deliver(delivered)
        let afterDeliver = await outbox.recent().first { $0.id == delivered.id }
        XCTAssertEqual(afterDeliver?.state, .dropped)

        let failed = pendingEnvelope(owner: nil, state: .failed)
        await outbox.enqueue(failed)
        await sender.retryFromLog(id: failed.id, currentURL: Self.webhookURL)
        let afterRetry = await outbox.recent().first { $0.id == failed.id }
        XCTAssertEqual(afterRetry?.state, .failed, "a legacy envelope is not re-queued")

        XCTAssertEqual(WebhookStub.requestCount, 0)
    }

    /// A webhook queued by A survives an ordinary relaunch (same session) and
    /// is delivered; after a sign-out and a new sign-in as A it is dropped;
    /// and a retryable failure during a sign-out drops it instead of keeping
    /// it pending.
    func testWebhooksSurviveRelaunchOnlyForTheSameSession() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        let root = try makeTempDirectory("ResonantWebhookRelaunch")
        defer { try? FileManager.default.removeItem(at: root) }
        let outboxURL = root.appendingPathComponent("outbox.json")
        let session = webhookSession()

        // Launch 1: A signs in and a webhook is queued for A.
        let auth1 = AuthManager()
        try await signIn("a", on: auth1)
        let sessionA = try XCTUnwrap(auth1.activeSessionID)
        let queued = pendingEnvelope(owner: sessionA)
        await MeetingWebhookOutbox(fileURL: outboxURL).enqueue(queued)

        // Launch 2: the same session is restored, so it is delivered.
        let auth2 = AuthManager()
        await auth2.resume()
        XCTAssertEqual(auth2.activeSessionID, sessionA, "an ordinary relaunch keeps the session")
        let outbox2 = MeetingWebhookOutbox(fileURL: outboxURL)
        let sender2 = MeetingWebhookSender(outbox: outbox2, urlSession: session)
        sender2.configure(secretProvider: { .available("") }, activeSessionProvider: { auth2.activeSessionID })
        let reloadedEnvelopes = await outbox2.pendingEnvelopes()
        let reloaded = try XCTUnwrap(reloadedEnvelopes.first)
        await sender2.deliver(reloaded)
        XCTAssertEqual(WebhookStub.requestCount, 1)
        let deliveredState = await outbox2.recent().first { $0.id == queued.id }?.state
        XCTAssertEqual(deliveredState, .delivered)

        // A sign-out, relaunch and new sign-in as A is a new session.
        let stale = pendingEnvelope(owner: sessionA)
        await outbox2.enqueue(stale)
        auth2.logout()
        let auth3 = AuthManager()
        await auth3.resume()
        XCTAssertNil(auth3.activeSessionID)
        try await signIn("a", on: auth3)
        let sessionA2 = try XCTUnwrap(auth3.activeSessionID)
        XCTAssertNotEqual(sessionA2, sessionA)
        let sender3 = MeetingWebhookSender(outbox: outbox2, urlSession: session)
        sender3.configure(secretProvider: { .available("") }, activeSessionProvider: { auth3.activeSessionID })
        await sender3.deliver(stale)
        let staleState = await outbox2.recent().first { $0.id == stale.id }?.state
        XCTAssertEqual(staleState, .dropped)
        XCTAssertEqual(WebhookStub.requestCount, 1, "nothing sent for the old session")

        // A 503 arrives as the owner signs out: dropped, not left pending.
        let signedIn = LockedSession(sessionA2)
        WebhookStub.config.withLock {
            $0.status = 503
            $0.signOutDuringRequest = signedIn
        }
        let sender4 = MeetingWebhookSender(outbox: outbox2, urlSession: session)
        sender4.configure(secretProvider: { .available("") }, activeSessionProvider: { signedIn.value })
        let retryable = pendingEnvelope(owner: sessionA2)
        await outbox2.enqueue(retryable)
        await sender4.deliver(retryable)
        let retryableState = await outbox2.recent().first { $0.id == retryable.id }?.state
        XCTAssertEqual(retryableState, .dropped)
        XCTAssertEqual(WebhookStub.requestCount, 2)
    }

    /// Rolling back a day's only entry also removes the day's archive
    /// summary, activity digest and stream file; another day is untouched.
    func testRollbackClearsTheDaysSummaryAndDigest() async throws {
        let root = try makeTempDirectory("ResonantDailyRollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        let result = TranscriptionResult(
            text: "Daily words", rawTranscript: "Daily words", duration: 1,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: "Safari", targetBundleId: "com.apple.Safari", windowTitle: "Docs",
            browserURL: "https://example.com/doc",
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        let day1 = Date(timeIntervalSince1970: 1_711_800_000)
        let day2 = day1.addingTimeInterval(86_400 * 2)
        func entry(on date: Date, text: String) -> DictationEntry {
            DictationEntry.make(
                id: UUID(), text: text, context: result.capturedContext,
                wordCount: 2, duration: 1, mode: .dictation, date: date
            )
        }
        let removed = entry(on: day1, text: "Rolled back entry")
        let kept = entry(on: day2, text: "Kept entry")
        for item in [removed, kept] {
            _ = await archive.writeDictation(entry: item, rawTranscript: nil, deliveredText: nil, recordingURL: nil)
            let wrote = await stream.writeDictationEvent(
                result: result, resolvedText: item.text, entry: item,
                autoPasted: false, autoSent: false, copiedToClipboard: false,
                saveAudioEnabled: false, includeContextMetadata: true
            )
            XCTAssertTrue(wrote)
            await archive.generateDailySummary(for: item.date)
            await stream.generateDailyMarkdown(for: item.date)
        }

        func dayFiles(_ date: Date) -> (summary: URL, digest: URL, jsonl: URL) {
            let calendar = Calendar.current
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let dayDir = root.appendingPathComponent("archive", isDirectory: true)
                .appendingPathComponent(String(format: "%04d", parts.year!))
                .appendingPathComponent(String(format: "%02d", parts.month!))
                .appendingPathComponent(String(format: "%02d", parts.day!))
            let dateString = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            let streamDir = root.appendingPathComponent("stream", isDirectory: true)
            return (
                dayDir.appendingPathComponent("_daily-summary.md"),
                streamDir.appendingPathComponent("journal/\(dateString).md"),
                streamDir.appendingPathComponent("events/\(dateString).jsonl")
            )
        }
        let files1 = dayFiles(day1)
        let files2 = dayFiles(day2)
        for url in [files1.summary, files1.digest, files1.jsonl, files2.summary, files2.digest, files2.jsonl] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
        let digest = try String(contentsOf: files1.digest, encoding: .utf8)
        XCTAssertTrue(digest.contains("Rolled back entry"))
        XCTAssertTrue(digest.contains("https://example.com/doc"))

        await archive.removeDictation(id: removed.id, date: day1, audioRelativePath: nil)
        await stream.removeEvent(id: removed.id, date: day1)

        for url in [files1.summary, files1.digest, files1.jsonl] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) left behind")
        }
        for url in [files2.summary, files2.digest, files2.jsonl] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) lost")
        }
        await stream.generateDailyMarkdown(for: day2)
        let keptDigest = try String(contentsOf: files2.digest, encoding: .utf8)
        XCTAssertTrue(keptDigest.contains("Kept entry"))
        await stream.quiesceForWorkspaceClear()
    }

    /// Dictation usage is recorded for the account that dictated, never for
    /// one signed in since.
    func testDictationUsageIsRecordedOnlyForItsOwner() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let log = RequestLog()
        client.performRequestOverride = { request in
            log.paths.append(self.path(of: request) ?? "?")
            return self.ok(request, #"{"status":"success","value":{"success":true,"weekId":"w","date":"d"}}"#)
        }
        try await signIn("a", on: authManager)
        let sessionA = authManager.activeSessionID

        await client.recordDictationUsage(wordCount: 42, expectedSessionID: sessionA)
        XCTAssertEqual(log.paths, ["usage:recordDictation"])
        XCTAssertEqual(client.weeklyWordCount, 42)
        XCTAssertEqual(client.weeklyUsageCount, 1)

        try await signIn("b", on: authManager)
        await client.recordDictationUsage(wordCount: 42, expectedSessionID: sessionA)
        XCTAssertEqual(log.paths, ["usage:recordDictation"], "nothing recorded for A under B")
        XCTAssertEqual(client.weeklyWordCount, 42)
        XCTAssertEqual(client.weeklyUsageCount, 1)
    }

    // MARK: - Round 16

    /// A daily writer already in flight (paused before it reads the day)
    /// never brings back an entry rolled back meanwhile.
    func testInFlightDailyWritersDoNotRestoreRolledBackEntry() async throws {
        let root = try makeTempDirectory("ResonantDailyRace")
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        let result = TranscriptionResult(
            text: "words", rawTranscript: "words", duration: 1,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes", windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        func write(_ text: String, on date: Date) async -> DictationEntry {
            let entry = DictationEntry.make(
                id: UUID(), text: text, context: result.capturedContext,
                wordCount: 2, duration: 1, mode: .dictation, date: date
            )
            _ = await archive.writeDictation(entry: entry, rawTranscript: nil, deliveredText: nil, recordingURL: nil)
            _ = await stream.writeDictationEvent(
                result: result, resolvedText: text, entry: entry,
                autoPasted: false, autoSent: false, copiedToClipboard: false,
                saveAudioEnabled: false, includeContextMetadata: false
            )
            return entry
        }
        func files(_ date: Date) -> (summary: URL, digest: URL, jsonl: URL) {
            let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
            let dateString = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            let dayDir = root.appendingPathComponent("archive")
                .appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
            return (
                dayDir.appendingPathComponent("_daily-summary.md"),
                root.appendingPathComponent("stream/journal/\(dateString).md"),
                root.appendingPathComponent("stream/events/\(dateString).jsonl")
            )
        }
        /// Pauses both writers before they read the day, runs `removal` to
        /// completion, then lets the writers finish.
        func raceWriters(on date: Date, removal: () async -> Void) async {
            let summaryGate = Gate()
            let digestGate = Gate()
            archive.beforeDailySummaryGenerationForTesting = { await summaryGate.wait() }
            stream.beforeDailyMarkdownGenerationForTesting = { await digestGate.wait() }
            let summaryWriter = Task { @MainActor in await archive.generateDailySummary(for: date) }
            let digestWriter = Task { @MainActor in await stream.generateDailyMarkdown(for: date) }
            await waitFor { summaryGate.isWaiting && digestGate.isWaiting }
            archive.beforeDailySummaryGenerationForTesting = nil
            stream.beforeDailyMarkdownGenerationForTesting = nil
            await removal()
            summaryGate.open()
            digestGate.open()
            await summaryWriter.value
            await digestWriter.value
        }

        // 1. The day's only entry.
        let day1 = Date(timeIntervalSince1970: 1_711_800_000)
        let only = await write("Only entry of the day", on: day1)
        await raceWriters(on: day1) {
            await archive.removeDictation(id: only.id, date: day1, audioRelativePath: nil)
            await stream.removeEvent(id: only.id, date: day1)
        }
        let files1 = files(day1)
        for url in [files1.summary, files1.digest, files1.jsonl] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) restored")
        }

        // 2. Two entries; the paused writers saw both, B is rolled back.
        let day2 = day1.addingTimeInterval(86_400 * 3)
        let keptEntry = await write("Kept entry alpha", on: day2)
        let rolledBack = await write("Rolled back entry beta", on: day2)
        await archive.generateDailySummary(for: day2)
        await stream.generateDailyMarkdown(for: day2)
        await raceWriters(on: day2) {
            await archive.removeDictation(id: rolledBack.id, date: day2, audioRelativePath: nil)
            await stream.removeEvent(id: rolledBack.id, date: day2)
        }
        let files2 = files(day2)
        let summary = try String(contentsOf: files2.summary, encoding: .utf8)
        let digest = try String(contentsOf: files2.digest, encoding: .utf8)
        XCTAssertTrue(summary.contains(keptEntry.id.uuidString.lowercased()), "summary lists the kept entry")
        XCTAssertFalse(summary.contains(rolledBack.id.uuidString.lowercased()), "summary lists the rolled-back file")
        XCTAssertFalse(summary.contains("Rolled back entry beta"))
        XCTAssertTrue(digest.contains("Kept entry alpha"))
        XCTAssertFalse(digest.contains("Rolled back entry beta"))

        // 3. Overlapping writers and removals finish (no deadlock).
        let day3 = day1.addingTimeInterval(86_400 * 6)
        var entries: [DictationEntry] = []
        for index in 0..<6 {
            entries.append(await write("Stress entry \(index)", on: day3))
        }
        await withTaskGroup(of: Void.self) { group in
            for entry in entries {
                group.addTask { @MainActor in await archive.generateDailySummary(for: day3) }
                group.addTask { @MainActor in await stream.generateDailyMarkdown(for: day3) }
                group.addTask { @MainActor in await archive.removeDictation(id: entry.id, date: day3, audioRelativePath: nil) }
                group.addTask { @MainActor in await stream.removeEvent(id: entry.id, date: day3) }
            }
        }
        let files3 = files(day3)
        for url in [files3.summary, files3.digest, files3.jsonl] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) left after removing every entry")
        }
        await stream.quiesceForWorkspaceClear()
    }

    /// An AppState on temporary stores, so its rollback paths can run for
    /// real without touching the app's own data.
    private func makeIsolatedAppState(
        root: URL,
        pasteboard: NSPasteboard? = nil
    ) async -> (AppState, DataStore, RecoveryStore) {
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore,
            pasteManager: pasteboard.map { PasteManager(pasteboard: $0) }
        )
        // Keeps a test's account switch away from the app's shared webhook outbox.
        appState.authManager.onActiveSessionChanged = nil
        // Persisted memo audio stays in the temporary folder.
        appState.memoManager.supportRootOverrideForTesting = root
        return (appState, dataStore, recoveryStore)
    }

    /// The account switches while A's delivered dictation is in
    /// personalization, so it is rolled back. If the row cannot be deleted,
    /// the discard marker and audio stay for launch recovery; when it can,
    /// row, marker and audio are all gone.
    func testFailedRollbackRowDeletionPreservesDiscardMarkerAndClearsOnSuccess() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let autoPaste = settings.autoPasteEnabled
        let copy = settings.copyToClipboardEnabled
        defer {
            settings.autoPasteEnabled = autoPaste
            settings.copyToClipboardEnabled = copy
            restore(snapshot)
        }
        settings.autoPasteEnabled = false
        settings.copyToClipboardEnabled = false

        for rowDeletionFails in [true, false] {
            let root = try makeTempDirectory("ResonantRollbackMarker")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
            appState.convexClient.performRequestOverride = { request in
                self.ok(request, #"{"status":"success","value":null}"#)
            }
            if rowDeletionFails {
                appState.deleteDictationEntryForRollbackOverrideForTesting = { _ in false }
            }
            try await signIn("a", on: appState.authManager)
            let sessionA = appState.authManager.activeSessionID

            let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
            try Data(repeating: 7, count: 128).write(to: audioURL)
            let captureID = UUID()
            let marker = ActiveCaptureRecovery(
                id: captureID, kind: .dictation, startedAt: Date(),
                audioPath: audioURL.path, targetAppName: nil, targetBundleId: nil,
                windowTitle: nil, browserURL: nil
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)

            let gate = Gate()
            appState.deliveryPersonalizationRouter.beforeRegisterOutcomeForTesting = { await gate.wait() }
            let result = TranscriptionResult(
                text: "Ship the release notes on Friday", rawTranscript: "Ship the release notes on Friday",
                duration: 2, captureDiagnostics: nil, recordingURL: audioURL, selectedText: nil,
                selectedRange: nil, targetApp: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
                codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
            )
            let run = Task { @MainActor in
                await appState.handleDictationResultForTesting(
                    result,
                    captureRecoveryID: captureID,
                    startingAuthSessionID: sessionA
                )
            }
            await waitFor { gate.isWaiting }
            let markerDuringDelivery = await recoveryStore.loadActiveCapture()
            let pendingEntryID = try XCTUnwrap(markerDuringDelivery?.pendingEntryID)
            XCTAssertNotNil(dataStore.dictationEntry(id: pendingEntryID), "the pending row was saved before delivery")

            try await signIn("b", on: appState.authManager)
            gate.open()
            await run.value

            let markerAfter = await recoveryStore.loadActiveCapture()
            if rowDeletionFails {
                XCTAssertNotNil(dataStore.dictationEntry(id: pendingEntryID), "row kept when deletion fails")
                XCTAssertEqual(markerAfter?.id, captureID)
                XCTAssertEqual(markerAfter?.pendingDisposition, .discard, "recovery will finish the rollback")
                XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "audio kept for recovery")
            } else {
                XCTAssertNil(dataStore.dictationEntry(id: pendingEntryID), "row deleted")
                XCTAssertNil(markerAfter, "marker cleared")
                XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path), "audio removed")
            }
            XCTAssertNil(appState.pendingDeliveryRecoveryID)
        }
    }

    // MARK: Launch recovery and the discard queue

    /// Every archive, stream and journal file under `root` (the mirrors a
    /// dictation commit writes).
    private func mirrorFiles(under root: URL) -> [String] {
        var found: [String] = []
        for directory in ["archive", "stream/events", "stream/journal", "stream/audio"] {
            let url = root.appendingPathComponent(directory, isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey]
            ) else { continue }
            for case let file as URL in enumerator {
                let isFile = (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                if isFile { found.append(file.path.replacingOccurrences(of: root.path, with: "")) }
            }
        }
        return found
    }

    private func recordingResult(_ text: String, audioURL: URL?) -> TranscriptionResult {
        TranscriptionResult(
            text: text, rawTranscript: text,
            duration: 2, captureDiagnostics: nil, recordingURL: audioURL, selectedText: nil,
            selectedRange: nil, targetApp: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
    }

    /// A's dictation is saved as a pending row, then B signs in during
    /// personalization, so it is dropped. Leaves the app state, A's session,
    /// the pending entry ID, the capture ID and the audio file.
    private func abandonPendingDictationOnAccountSwitch(
        root: URL,
        configure: (AppState, RecoveryStore) async -> Void
    ) async throws -> (appState: AppState, dataStore: DataStore, recoveryStore: RecoveryStore, sessionA: UUID, pendingEntryID: UUID, captureID: UUID, audioURL: URL) {
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        appState.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("a", on: appState.authManager)
        let sessionA = try XCTUnwrap(appState.authManager.activeSessionID)

        let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
        try Data(repeating: 7, count: 128).write(to: audioURL)
        let captureID = UUID()
        let savedMarker = await recoveryStore.saveActiveCapture(ActiveCaptureRecovery(
            id: captureID, kind: .dictation, startedAt: Date(),
            audioPath: audioURL.path, targetAppName: nil, targetBundleId: nil,
            windowTitle: nil, browserURL: nil, ownerSessionID: sessionA
        ))
        XCTAssertTrue(savedMarker)
        await configure(appState, recoveryStore)

        let gate = Gate()
        appState.deliveryPersonalizationRouter.beforeRegisterOutcomeForTesting = { await gate.wait() }
        let run = Task { @MainActor in
            await appState.handleDictationResultForTesting(
                self.recordingResult("Ship the release notes on Friday", audioURL: audioURL),
                captureRecoveryID: captureID,
                startingAuthSessionID: sessionA
            )
        }
        await waitFor { gate.isWaiting }
        let markerDuringDelivery = await recoveryStore.loadActiveCapture()
        let pendingEntryID = try XCTUnwrap(markerDuringDelivery?.pendingEntryID)
        XCTAssertNotNil(dataStore.dictationEntry(id: pendingEntryID), "the pending row was saved before delivery")

        try await signIn("b", on: appState.authManager)
        gate.open()
        await run.value
        appState.deliveryPersonalizationRouter.beforeRegisterOutcomeForTesting = nil
        return (appState, dataStore, recoveryStore, sessionA, pendingEntryID, captureID, audioURL)
    }

    /// Finding 1: the discard marker could not be written when A's pending
    /// dictation was dropped, so the marker still says "persist". Launch
    /// recovery signed in as B sees A owns it and rolls it back: nothing is
    /// published under B.
    func testLaunchRecoveryRollsBackAbandonedDictationWhenDiscardMarkerWriteFailed() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let autoPaste = settings.autoPasteEnabled
        let copy = settings.copyToClipboardEnabled
        defer {
            settings.autoPasteEnabled = autoPaste
            settings.copyToClipboardEnabled = copy
            restore(snapshot)
        }
        settings.autoPasteEnabled = false
        settings.copyToClipboardEnabled = false

        let root = try makeTempDirectory("ResonantOwnerRecovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let abandoned = try await abandonPendingDictationOnAccountSwitch(root: root) { _, recoveryStore in
            await recoveryStore.setFailMarkForDiscardForTesting(true)
        }
        let markerLeft = await abandoned.recoveryStore.loadActiveCapture()
        XCTAssertEqual(markerLeft?.id, abandoned.captureID)
        XCTAssertEqual(markerLeft?.pendingDisposition, .persist, "the discard mark failed")
        XCTAssertEqual(markerLeft?.ownerSessionID, abandoned.sessionA)
        XCTAssertNotNil(abandoned.dataStore.dictationEntry(id: abandoned.pendingEntryID), "A's row was left behind")
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.audioURL.path), "audio kept with the marker")

        // Relaunch, signed in as B.
        let (relaunched, relaunchedStore, relaunchedRecovery) = await makeIsolatedAppState(root: root)
        relaunched.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("b", on: relaunched.authManager)
        let stillPending = await relaunched.recoverInterruptedCaptureForTesting()

        XCTAssertFalse(stillPending)
        XCTAssertNil(relaunchedStore.dictationEntry(id: abandoned.pendingEntryID), "A's row rolled back")
        let markerAfter = await relaunchedRecovery.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.audioURL.path), "temporary audio removed")
        XCTAssertEqual(mirrorFiles(under: root), [], "no archive, activity or journal written under B")
    }

    /// Finding 2: a discard whose row deletion keeps failing is never
    /// quarantined (which would strand the row) when a new capture starts.
    /// It moves to the durable discard queue and the next launch finishes
    /// it; when deletion works, the new capture's gate finishes it at once.
    func testNewCaptureAfterFailedRollbackDoesNotQuarantineAndRetainsRetryUntilDeleted() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let autoPaste = settings.autoPasteEnabled
        let copy = settings.copyToClipboardEnabled
        defer {
            settings.autoPasteEnabled = autoPaste
            settings.copyToClipboardEnabled = copy
            restore(snapshot)
        }
        settings.autoPasteEnabled = false
        settings.copyToClipboardEnabled = false

        for deletionStillFails in [true, false] {
            let root = try makeTempDirectory("ResonantDiscardQueue")
            defer { try? FileManager.default.removeItem(at: root) }
            let abandoned = try await abandonPendingDictationOnAccountSwitch(root: root) { appState, _ in
                appState.deleteDictationEntryForRollbackOverrideForTesting = { _ in false }
            }
            let appState = abandoned.appState
            let markerLeft = await abandoned.recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerLeft?.pendingDisposition, .discard)
            XCTAssertNotNil(abandoned.dataStore.dictationEntry(id: abandoned.pendingEntryID))

            // Launch recovery already ran this session; the failed capture
            // still holds the claim, as a live recording would.
            appState.activeCaptureRecoveryIDForTesting = abandoned.captureID
            appState.interruptedCaptureRecoveryDidRunForTesting = true
            if !deletionStillFails {
                appState.deleteDictationEntryForRollbackOverrideForTesting = nil
            }

            let blocked = await appState.rejectNewCaptureForPendingRecoveryForTesting()
            XCTAssertFalse(blocked, "the new capture is admitted")
            let unrecovered = root.appendingPathComponent("recovery/unrecovered")
            XCTAssertFalse(FileManager.default.fileExists(atPath: unrecovered.path), "never quarantined")
            let activeMarker = await abandoned.recoveryStore.loadActiveCaptureResult()
            XCTAssertEqual(activeMarker, .missing, "the marker no longer blocks captures")
            XCTAssertNil(appState.activeCaptureRecoveryIDForTesting)
            let queued = await abandoned.recoveryStore.loadPendingDiscards()

            if deletionStillFails {
                XCTAssertEqual(queued.map(\.id), [abandoned.captureID], "the discard is queued durably")
                XCTAssertEqual(queued.first?.pendingDisposition, .discard)
                XCTAssertNotNil(abandoned.dataStore.dictationEntry(id: abandoned.pendingEntryID), "row still tracked")
                XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.audioURL.path), "audio kept for the retry")
                // A purge of orphaned captures keeps queued audio.
                _ = await abandoned.recoveryStore.purgeOrphanedCaptureFiles(keepingAudioPath: nil)

                // Next launch, deletion works.
                let (relaunched, relaunchedStore, relaunchedRecovery) = await makeIsolatedAppState(root: root)
                relaunched.convexClient.performRequestOverride = { request in
                    self.ok(request, #"{"status":"success","value":null}"#)
                }
                try await signIn("b", on: relaunched.authManager)
                let stillPending = await relaunched.recoverInterruptedCaptureForTesting()
                XCTAssertFalse(stillPending)
                XCTAssertNil(relaunchedStore.dictationEntry(id: abandoned.pendingEntryID), "row deleted on relaunch")
                let queueAfter = await relaunchedRecovery.loadPendingDiscards()
                XCTAssertTrue(queueAfter.isEmpty, "queue drained")
                let queueDirectory = root.appendingPathComponent("recovery/pending-discards")
                let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: queueDirectory.path)) ?? []
                XCTAssertEqual(leftovers, [])
            } else {
                XCTAssertTrue(queued.isEmpty, "finished at once, nothing queued")
                XCTAssertNil(abandoned.dataStore.dictationEntry(id: abandoned.pendingEntryID), "row deleted")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.audioURL.path), "temporary audio removed")
            XCTAssertEqual(mirrorFiles(under: root), [], "no mirrors left")
        }
    }

    /// Finding 3: a crash landed after the row was deleted but before its
    /// mirrors were. Launch recovery still removes the archive Markdown, the
    /// archived audio, the day's summary, the stream event and the digest.
    func testLaunchDiscardRemovesArchiveAndActivityMirrorsEvenWhenRowAlreadyDeleted() async throws {
        let root = try makeTempDirectory("ResonantMirrorDiscard")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        _ = appState
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)

        let entryDate = Date(timeIntervalSince1970: 1_712_000_000)
        let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
        try Data(repeating: 5, count: 256).write(to: audioURL)
        let result = recordingResult("Discarded entry words", audioURL: audioURL)
        let entry = DictationEntry.make(
            id: UUID(), text: "Discarded entry words", context: result.capturedContext,
            wordCount: 3, duration: 2, mode: .dictation, date: entryDate
        )
        let archived = await archive.writeDictation(entry: entry, rawTranscript: nil, deliveredText: nil, recordingURL: audioURL)
        XCTAssertTrue(archived.didCopyRecordingToArchive)
        let archivedAudio = try XCTUnwrap(entry.audioPath).hasPrefix("/")
            ? URL(fileURLWithPath: entry.audioPath!)
            : root.appendingPathComponent(entry.audioPath!)
        let saved = await dataStore.save(entry)
        XCTAssertTrue(saved)
        let wroteEvent = await stream.writeDictationEvent(
            result: result, resolvedText: entry.text, entry: entry,
            autoPasted: false, autoSent: false, copiedToClipboard: false,
            saveAudioEnabled: true, includeContextMetadata: false
        )
        XCTAssertTrue(wroteEvent)
        await archive.generateDailySummary(for: entryDate)
        await stream.generateDailyMarkdown(for: entryDate)
        await stream.quiesceForWorkspaceClear()

        let parts = Calendar.current.dateComponents([.year, .month, .day], from: entryDate)
        let dateString = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        let dayDir = root.appendingPathComponent("archive")
            .appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        let entryMarkdown = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: dayDir.path)
                .first { $0.contains(entry.id.uuidString.lowercased()) && $0.hasSuffix(".md") }
        )
        let summary = dayDir.appendingPathComponent("_daily-summary.md")
        let jsonl = root.appendingPathComponent("stream/events/\(dateString).jsonl")
        let digest = root.appendingPathComponent("stream/journal/\(dateString).md")
        for url in [dayDir.appendingPathComponent(entryMarkdown), archivedAudio, summary, jsonl, digest] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) written")
        }

        let captureID = UUID()
        let savedMarker = await recoveryStore.saveActiveCapture(ActiveCaptureRecovery(
            id: captureID, kind: .dictation, startedAt: entryDate,
            audioPath: audioURL.path, targetAppName: nil, targetBundleId: nil,
            windowTitle: nil, browserURL: nil,
            pendingEntryID: entry.id, pendingEntryDate: entryDate,
            shouldPersistAudio: true, pendingDisposition: .discard
        ))
        XCTAssertTrue(savedMarker)
        // Crash after only the row was deleted.
        let deleted = await dataStore.delete(entry)
        XCTAssertTrue(deleted)

        let (relaunched, _, relaunchedRecovery) = await makeIsolatedAppState(root: root)
        let stillPending = await relaunched.recoverInterruptedCaptureForTesting()

        XCTAssertFalse(stillPending)
        for url in [dayDir.appendingPathComponent(entryMarkdown), archivedAudio, summary, jsonl, digest, audioURL] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) left behind")
        }
        let markerAfter = await relaunchedRecovery.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing)
        XCTAssertEqual(mirrorFiles(under: root), [])
    }

    /// Finding 5: B signs in right after A's marker was prepared to name the
    /// entry, so the result is dropped before it is saved. If the discard
    /// mark cannot be written, the temporary audio and the marker stay for
    /// launch recovery instead of being deleted.
    func testPreSaveExitPreservesTemporaryAudioWhenDiscardMarkerWriteFails() async throws {
        let snapshot = takeSnapshot()
        let settings = SettingsManager.shared
        let autoPaste = settings.autoPasteEnabled
        let copy = settings.copyToClipboardEnabled
        defer {
            settings.autoPasteEnabled = autoPaste
            settings.copyToClipboardEnabled = copy
            restore(snapshot)
        }
        settings.autoPasteEnabled = false
        settings.copyToClipboardEnabled = false

        let root = try makeTempDirectory("ResonantPreSaveExit")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        appState.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("a", on: appState.authManager)
        let sessionA = try XCTUnwrap(appState.authManager.activeSessionID)

        let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
        try Data(repeating: 9, count: 128).write(to: audioURL)
        let captureID = UUID()
        let savedMarker = await recoveryStore.saveActiveCapture(ActiveCaptureRecovery(
            id: captureID, kind: .dictation, startedAt: Date(),
            audioPath: audioURL.path, targetAppName: nil, targetBundleId: nil,
            windowTitle: nil, browserURL: nil, ownerSessionID: sessionA
        ))
        XCTAssertTrue(savedMarker)

        let switched = Counter()
        appState.afterPrepareActiveCaptureForPersistenceForTesting = {
            guard switched.count == 0 else { return }
            switched.count += 1
            await recoveryStore.setFailMarkForDiscardForTesting(true)
            try? await self.signIn("b", on: appState.authManager)
        }
        await appState.handleDictationResultForTesting(
            recordingResult("Ship the release notes on Friday", audioURL: audioURL),
            captureRecoveryID: captureID,
            startingAuthSessionID: sessionA
        )

        XCTAssertEqual(switched.count, 1, "the account switched right after the marker was prepared")
        XCTAssertNotEqual(appState.authManager.activeSessionID, sessionA)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "temporary audio kept")
        let marker = await recoveryStore.loadActiveCapture()
        XCTAssertEqual(marker?.id, captureID, "marker kept")
        XCTAssertEqual(marker?.pendingDisposition, .persist)
        let pendingEntryID = try XCTUnwrap(marker?.pendingEntryID)
        XCTAssertNil(dataStore.dictationEntry(id: pendingEntryID), "nothing was saved")
        XCTAssertNil(appState.pendingDeliveryRecoveryID)

        // Launch recovery as B then discards it (A owns it).
        let (relaunched, _, relaunchedRecovery) = await makeIsolatedAppState(root: root)
        try await signIn("b", on: relaunched.authManager)
        let stillPending = await relaunched.recoverInterruptedCaptureForTesting()
        XCTAssertFalse(stillPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        let markerAfter = await relaunchedRecovery.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing)
        XCTAssertEqual(mirrorFiles(under: root), [])
    }

    // MARK: Round 18: repair supersession, unknown owner, feed, preflight release

    /// Whether the store still holds the memo row (read back from disk).
    private func memoRowExists(_ id: UUID, in dataStore: DataStore) async -> Bool {
        let reader = MemoManager()
        let loaded = await reader.load(from: dataStore)
        XCTAssertTrue(loaded)
        return reader.memo(id: id) != nil
    }

    private func pendingMarker(
        kind: ActiveCaptureRecovery.Kind,
        entryID: UUID,
        entryDate: Date,
        audioURL: URL,
        shouldPersistAudio: Bool,
        disposition: ActiveCaptureRecovery.PendingDisposition,
        ownerSessionID: UUID?
    ) -> ActiveCaptureRecovery {
        ActiveCaptureRecovery(
            id: UUID(), kind: kind, startedAt: entryDate,
            audioPath: audioURL.path, targetAppName: nil, targetBundleId: nil,
            windowTitle: nil, browserURL: nil,
            pendingEntryID: entryID, pendingEntryDate: entryDate,
            shouldPersistAudio: shouldPersistAudio, pendingDisposition: disposition,
            ownerSessionID: ownerSessionID
        )
    }

    /// A's saved memo or dictation is being repaired by launch recovery when
    /// B signs in (right after its stream event is written). Recovery
    /// discards it: row, feed item, archive, stream, audio and marker go,
    /// and the keep path (journal, workspace export) is never reached.
    func testExistingRowRepairDiscardsWhenOwnerLeavesDuringEventWrite() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        for kind in [ActiveCaptureRecovery.Kind.memo, .dictation] {
            let root = try makeTempDirectory("ResonantRepairOwner")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
            appState.convexClient.performRequestOverride = { request in
                self.ok(request, #"{"status":"success","value":null}"#)
            }
            _ = await appState.memoManager.load(from: dataStore)
            try await signIn("a", on: appState.authManager)
            let sessionA = try XCTUnwrap(appState.authManager.activeSessionID)

            let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
            try Data(repeating: 4, count: 128).write(to: audioURL)
            let entryDate = Date()
            let entryID: UUID
            switch kind {
            case .memo:
                let saved = await appState.memoManager.save(
                    id: UUID(), date: entryDate, text: "A private memo about the launch", duration: 2
                )
                XCTAssertTrue(saved.dataStoreCommitted)
                appState.feedManager.record(saved.memo)
                entryID = saved.memo.id
            case .dictation:
                let entry = DictationEntry.make(
                    id: UUID(), text: "A private dictation about the launch", context: .empty,
                    wordCount: 6, duration: 2, mode: .dictation, date: entryDate
                )
                let saved = await dataStore.save(entry)
                XCTAssertTrue(saved)
                appState.feedManager.record(entry)
                entryID = entry.id
            }
            // The dictation also repairs its archived audio first.
            let savedMarker = await recoveryStore.saveActiveCapture(pendingMarker(
                kind: kind, entryID: entryID, entryDate: entryDate, audioURL: audioURL,
                shouldPersistAudio: kind == .dictation, disposition: .persist, ownerSessionID: sessionA
            ))
            XCTAssertTrue(savedMarker)

            let switched = Counter()
            appState.activityStreamWriter.afterWriteEventForTesting = {
                guard switched.count == 0 else { return }
                switched.count += 1
                try? await self.signIn("b", on: appState.authManager)
            }
            let stillPending = await appState.recoverInterruptedCaptureForTesting()
            appState.activityStreamWriter.afterWriteEventForTesting = nil

            XCTAssertFalse(stillPending, "\(kind)")
            XCTAssertEqual(switched.count, 1, "B signed in right after the event write (\(kind))")
            switch kind {
            case .memo:
                let memoLeft = await memoRowExists(entryID, in: dataStore)
                XCTAssertFalse(memoLeft, "A's memo row discarded")
                XCTAssertNil(appState.memoManager.memo(id: entryID))
            case .dictation:
                XCTAssertNil(dataStore.dictationEntry(id: entryID), "A's dictation row discarded")
            }
            XCTAssertFalse(appState.feedManager.items.contains { $0.id == entryID }, "evicted from the feed (\(kind))")
            let markerAfter = await recoveryStore.loadActiveCaptureResult()
            XCTAssertEqual(markerAfter, .missing)
            XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path), "temporary audio removed")
            XCTAssertEqual(mirrorFiles(under: root), [], "no archive, stream or digest left (\(kind))")
        }
    }

    /// An owned capture found before the Keychain answered is left alone:
    /// recovery has not "run", and a new capture neither discards nor
    /// quarantines it. Once B signs in, it is discarded (by the capture
    /// gate, or by recovery).
    func testOwnedCaptureWaitsWhileKeychainIdentityIsUnknown() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        for discardedByGate in [true, false] {
            // Nothing stored from the previous pass's sign-in.
            AuthManager().logout()
            let root = try makeTempDirectory("ResonantUnknownOwner")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
            appState.convexClient.performRequestOverride = { request in
                self.ok(request, #"{"status":"success","value":null}"#)
            }
            appState.authHydrationIsAuthoritativeOverrideForTesting = false
            XCTAssertFalse(appState.authManager.isLoggedIn)

            let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
            try Data(repeating: 2, count: 128).write(to: audioURL)
            let entryDate = Date()
            let entry = DictationEntry.make(
                id: UUID(), text: "Owned by an account still loading", context: .empty,
                wordCount: 6, duration: 2, mode: .dictation, date: entryDate
            )
            let saved = await dataStore.save(entry)
            XCTAssertTrue(saved)
            appState.feedManager.record(entry)
            let marker = pendingMarker(
                kind: .dictation, entryID: entry.id, entryDate: entryDate, audioURL: audioURL,
                shouldPersistAudio: false, disposition: .persist, ownerSessionID: UUID()
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)

            let deferred = await appState.recoverInterruptedCaptureForTesting()
            XCTAssertTrue(deferred, "recovery waits for the account")
            XCTAssertFalse(appState.interruptedCaptureRecoveryDidRunForTesting, "recovery has not had its chance")
            XCTAssertEqual(appState.activeCaptureRecoveryIDForTesting, marker.id)

            // Even once recovery counts as run, a new capture never sets it
            // aside or discards it on a guess.
            appState.interruptedCaptureRecoveryDidRunForTesting = true
            let blocked = await appState.rejectNewCaptureForPendingRecoveryForTesting()
            XCTAssertTrue(blocked, "the new capture waits")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("recovery/unrecovered").path))
            let markerWhileUnknown = await recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerWhileUnknown?.id, marker.id, "marker untouched")
            XCTAssertNotNil(dataStore.dictationEntry(id: entry.id))
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))

            // B signs in: the capture's account is known to be gone.
            appState.interruptedCaptureRecoveryDidRunForTesting = false
            try await signIn("b", on: appState.authManager)
            if discardedByGate {
                let admitted = await appState.rejectNewCaptureForPendingRecoveryForTesting()
                XCTAssertFalse(admitted, "the gate finishes the discard and admits the capture")
                XCTAssertTrue(appState.interruptedCaptureRecoveryDidRunForTesting)
            } else {
                let stillPending = await appState.recoverInterruptedCaptureForTesting()
                XCTAssertFalse(stillPending)
                XCTAssertTrue(appState.interruptedCaptureRecoveryDidRunForTesting)
            }
            XCTAssertNil(dataStore.dictationEntry(id: entry.id), "A's row discarded")
            XCTAssertFalse(appState.feedManager.items.contains { $0.id == entry.id })
            let markerAfter = await recoveryStore.loadActiveCaptureResult()
            XCTAssertEqual(markerAfter, .missing)
            XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
            XCTAssertNil(appState.activeCaptureRecoveryIDForTesting)
        }
    }

    /// A discarded memo leaves the feed, whether its row is rolled back now
    /// or was already gone (a retry after the feed loaded it).
    func testDiscardedMemoIsEvictedFromFeed() async throws {
        for rowExists in [true, false] {
            let root = try makeTempDirectory("ResonantMemoFeed")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
            _ = await appState.memoManager.load(from: dataStore)
            let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
            try Data(repeating: 6, count: 64).write(to: audioURL)
            let memoDate = Date()
            let memo: MemoEntry
            if rowExists {
                let saved = await appState.memoManager.save(id: UUID(), date: memoDate, text: "Cancelled memo text", duration: 1)
                XCTAssertTrue(saved.dataStoreCommitted)
                memo = saved.memo
            } else {
                memo = MemoEntry(id: UUID(), text: "Cancelled memo text", title: "Cancelled", duration: 1, date: memoDate)
            }
            appState.feedManager.record(memo)
            XCTAssertTrue(appState.feedManager.items.contains { $0.id == memo.id })
            let savedMarker = await recoveryStore.saveActiveCapture(pendingMarker(
                kind: .memo, entryID: memo.id, entryDate: memoDate, audioURL: audioURL,
                shouldPersistAudio: false, disposition: .discard, ownerSessionID: nil
            ))
            XCTAssertTrue(savedMarker)

            let stillPending = await appState.recoverInterruptedCaptureForTesting()

            XCTAssertFalse(stillPending)
            XCTAssertFalse(appState.feedManager.items.contains { $0.id == memo.id }, "evicted (row exists: \(rowExists))")
            let memoLeft = await memoRowExists(memo.id, in: dataStore)
            XCTAssertFalse(memoLeft)
            let markerAfter = await recoveryStore.loadActiveCaptureResult()
            XCTAssertEqual(markerAfter, .missing)
            XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        }
    }

    /// The key is released (or the start cancelled) while a capture start
    /// is still in its pending-recovery check: the start stops there and
    /// never opens the microphone.
    func testReleaseDuringDiscardPreflightNeverOpensTheMicrophone() async throws {
        enum Case: CaseIterable { case command, dictation, memo, dictationCancelled }
        for testCase in Case.allCases {
            let root = try makeTempDirectory("ResonantPreflightRelease")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, _, _) = await makeIsolatedAppState(root: root)
            let preflights = Counter()
            let micOpens = Counter()
            stubMicrophone(of: appState, countingOpensIn: micOpens)
            appState.beforeRejectNewCapturePreflightForTesting = {
                preflights.count += 1
                switch testCase {
                case .command: await appState.endCommandMode()
                case .dictation: await appState.endDictation()
                case .memo: await appState.endMemo()
                case .dictationCancelled: await appState.cancelActiveInteraction(reason: "escape")
                }
            }

            switch testCase {
            case .command: await appState.toggleCommandMode()
            case .dictation, .dictationCancelled: await appState.startDictation()
            case .memo: await appState.startMemo()
            }

            XCTAssertEqual(preflights.count, 1, "\(testCase): the start reached its check")
            XCTAssertFalse(appState.isInCommandModeForTesting, "\(testCase)")
            XCTAssertFalse(appState.isStartingRecordingForTesting, "\(testCase)")
            XCTAssertFalse(appState.isRecording, "\(testCase)")
            XCTAssertEqual(micOpens.count, 0, "\(testCase): microphone never opened")

            // The next press starts checking normally again (not "busy").
            appState.beforeRejectNewCapturePreflightForTesting = {
                preflights.count += 1
                await appState.cancelActiveInteraction(reason: "escape")
            }
            switch testCase {
            case .command: await appState.startCommandMode()
            case .dictation, .dictationCancelled: await appState.startDictation()
            case .memo: await appState.startMemo()
            }
            XCTAssertEqual(preflights.count, 2, "\(testCase): a later start is not blocked by the abandoned one")
            XCTAssertFalse(appState.isRecording)
            XCTAssertEqual(micOpens.count, 0)
        }
    }

    /// Every way a capture can open the microphone is counted instead.
    private func stubMicrophone(of appState: AppState, countingOpensIn micOpens: Counter) {
        appState.pauseHotMicForMemoStartOverrideForTesting = {}
        appState.pauseHotMicForDictationStartOverrideForTesting = {}
        appState.startMemoRecordingOverrideForTesting = { _ in micOpens.count += 1 }
        appState.startDictationRecordingOverrideForTesting = { _ in micOpens.count += 1 }
        appState.startCommandRecordingOverrideForTesting = { _ in micOpens.count += 1 }
    }

    /// The real hotkey: a physical release of a dictation hold, a memo hold
    /// or the command chord while the start is still in its pending-recovery
    /// check reaches the start, which then never opens the microphone; and
    /// the next press is not stuck "busy". The key-down's speculative mic
    /// warm is skipped while a previous capture's recovery is pending, and
    /// an aborted start drops the warm its press set up.
    func testHotkeyReleaseDuringDiscardPreflightNeverOpensTheMicrophone() async throws {
        let settings = SettingsManager.shared
        let hotkeyMode = settings.hotkeyMode
        defer { settings.hotkeyMode = hotkeyMode }
        settings.hotkeyMode = .hold

        enum Gesture: CaseIterable { case dictationHold, memoHold, commandChord }
        for gesture in Gesture.allCases {
            let root = try makeTempDirectory("ResonantHotkeyPreflight")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, _, _) = await makeIsolatedAppState(root: root)
            let hotkeys = appState.hotkeyManager
            hotkeys.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
            appState.bindHotkeyCallbacksForTesting()
            let micOpens = Counter()
            stubMicrophone(of: appState, countingOpensIn: micOpens)
            let preparations = Counter()
            appState.prepareMicrophoneForCaptureGestureOverrideForTesting = { preparations.count += 1 }
            let preflights = Counter()
            let releasesDelivered = Counter()

            func press() {
                switch gesture {
                case .dictationHold: hotkeys.debugSimulateTriggerDown(controlHeld: false)
                case .memoHold: hotkeys.debugSimulateTriggerDown(controlHeld: true)
                case .commandChord: hotkeys.debugSimulateCommandChord(function: true, shift: true)
                }
            }
            func release() {
                switch gesture {
                case .dictationHold, .memoHold: hotkeys.debugSimulateTriggerUp()
                case .commandChord: hotkeys.debugSimulateCommandChord(function: false, shift: false)
                }
            }
            appState.beforeRejectNewCapturePreflightForTesting = {
                preflights.count += 1
                release()
                // The release travels through the hotkey to the start.
                await self.waitFor { appState.startPreflightReleaseRequestedForTesting }
                releasesDelivered.count += 1
            }

            for attempt in 1...2 {
                // The first press arrives while a previous capture's recovery
                // still holds the claim.
                let recoveryPending = attempt == 1
                appState.activeCaptureRecoveryIDForTesting = recoveryPending ? UUID() : nil
                let preparationsBefore = preparations.count
                press()
                await waitFor { releasesDelivered.count == attempt }
                await appState.waitForActiveHotkeyStartForTesting()
                await waitFor { !appState.hasActiveStartPreflightForTesting }
                XCTAssertEqual(preflights.count, attempt, "\(gesture) press \(attempt) reached its check (not busy)")
                XCTAssertEqual(micOpens.count, 0, "\(gesture): microphone never opened")
                XCTAssertFalse(appState.isRecording, "\(gesture)")
                XCTAssertFalse(appState.isStartingRecordingForTesting, "\(gesture)")
                XCTAssertFalse(appState.isInCommandModeForTesting, "\(gesture)")
                if recoveryPending {
                    XCTAssertEqual(preparations.count, preparationsBefore, "\(gesture): no speculative mic while recovery is pending")
                } else if gesture != .commandChord {
                    XCTAssertEqual(preparations.count, preparationsBefore + 1, "\(gesture): the key-down warmed the mic")
                }
                XCTAssertFalse(appState.hasEarlyMicrophoneWarmTaskForTesting, "\(gesture): the aborted start dropped the warm")
            }
            appState.activeCaptureRecoveryIDForTesting = nil
        }
    }

    /// Hold A reaches its start check and is released; physical press B
    /// comes down while A's check still runs, so B waits out the command
    /// chord grace period. A's start then ends without opening the mic. That
    /// must not cancel B: B still reaches its own start (and its release
    /// still reaches it), and it got no speculative mic while A was checked.
    func testReleasedHoldPreflightCompletionDoesNotRejectNextPhysicalPressInGraceWindow() async throws {
        let settings = SettingsManager.shared
        let hotkeyMode = settings.hotkeyMode
        defer { settings.hotkeyMode = hotkeyMode }
        settings.hotkeyMode = .hold

        let root = try makeTempDirectory("ResonantHoldGrace")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, _, _) = await makeIsolatedAppState(root: root)
        let hotkeys = appState.hotkeyManager
        hotkeys.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
        appState.bindHotkeyCallbacksForTesting()
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)
        let preparations = Counter()
        appState.prepareMicrophoneForCaptureGestureOverrideForTesting = { preparations.count += 1 }

        let starts = Counter()
        let pressBDown = Counter()
        let pressBReleased = Counter()
        appState.beforeRejectNewCapturePreflightForTesting = {
            starts.count += 1
            if starts.count == 1 {
                // Hold A: released during its check, then press B.
                hotkeys.debugSimulateTriggerUp()
                await self.waitFor { appState.startPreflightReleaseRequestedForTesting }
                hotkeys.debugSimulateTriggerDown(controlHeld: false)
                pressBDown.count += 1
            } else {
                // Press B reached its own start: release it here too, so the
                // test never opens a real capture.
                hotkeys.debugSimulateTriggerUp()
                await self.waitFor { appState.startPreflightReleaseRequestedForTesting }
                pressBReleased.count += 1
            }
        }

        hotkeys.debugSimulateTriggerDown(controlHeld: false)
        await waitFor { pressBDown.count == 1 }
        // A finishes its check and stops while B waits out its grace period.
        await waitFor { starts.count == 2 }
        await waitFor { pressBReleased.count == 1 }
        await appState.waitForActiveHotkeyStartForTesting()
        await waitFor { !appState.hasActiveStartPreflightForTesting }

        XCTAssertEqual(starts.count, 2, "press B was not cancelled by A's aborted start")
        XCTAssertEqual(preparations.count, 1, "only A's key-down warmed the mic; B came down during A's check")
        XCTAssertEqual(micOpens.count, 0)
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecordingForTesting)
    }

    // MARK: Round 21: launch marker, retry, follow-up, queue, rolled chord

    /// Launch found nothing interrupted. A memo started while the model was
    /// still preparing writes its own marker and audio; the launch recovery
    /// that runs after preparation leaves that live capture alone.
    func testLaunchRecoveryAfterCleanLaunchDoesNotConsumeLiveMemoStartedDuringModelPrep() async throws {
        let root = try makeTempDirectory("ResonantCleanLaunch")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        await appState.reserveInterruptedCaptureForTesting()

        // The live memo's capture, started after the reservation.
        let audioURL = root.appendingPathComponent("live-memo-\(UUID().uuidString).caf")
        try Data(repeating: 3, count: 128).write(to: audioURL)
        let liveMarker = ActiveCaptureRecovery(
            id: UUID(), kind: .memo, startedAt: Date(), audioPath: audioURL.path,
            targetAppName: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil
        )
        let savedMarker = await recoveryStore.saveActiveCapture(liveMarker)
        XCTAssertTrue(savedMarker)
        appState.activeCaptureRecoveryIDForTesting = liveMarker.id

        let recovered = await appState.recoverInterruptedCaptureForTesting()

        XCTAssertFalse(recovered, "nothing to recover")
        let markerAfter = await recoveryStore.loadActiveCapture()
        XCTAssertEqual(markerAfter?.id, liveMarker.id, "the live marker is untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "the live audio is untouched")
        XCTAssertEqual(appState.activeCaptureRecoveryIDForTesting, liveMarker.id)
        let reader = MemoManager()
        _ = await reader.load(from: dataStore)
        XCTAssertTrue(reader.memos.isEmpty, "no partial memo saved")
    }

    /// While a start is in its check, Retry is unavailable and does nothing;
    /// and a start whose check ends after a retry took over the pipeline
    /// stops without opening the mic or touching the retry's clip.
    func testRetryCannotStartDuringCapturePreflightAndPreflightAbortDoesNotDeleteRetriedAudio() async throws {
        let root = try makeTempDirectory("ResonantRetryPreflight")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, _, _) = await makeIsolatedAppState(root: root)
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)
        let clip = root.appendingPathComponent("failed-dictation.caf")
        try Data(repeating: 5, count: 256).write(to: clip)
        appState.retryableDictationCaptureForTesting = AppState.RetryableDictationCapture(
            url: clip, duration: 2, captureRecoveryID: nil, shouldPersistAudio: false, targetBundleId: nil
        )
        XCTAssertTrue(appState.canRetryLastFailedDictation)

        let checks = Counter()
        appState.beforeRejectNewCapturePreflightForTesting = {
            checks.count += 1
            XCTAssertFalse(appState.canRetryLastFailedDictation, "no Retry while a start is being checked")
            await appState.retryLastFailedDictation()
            XCTAssertFalse(appState.isRetryingDictationForTesting, "Retry did not start")
            // A retry takes over the pipeline before the check returns.
            appState.isRetryingDictationForTesting = true
        }
        await appState.startMemo()
        appState.isRetryingDictationForTesting = false
        appState.beforeRejectNewCapturePreflightForTesting = nil

        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(micOpens.count, 0, "the start stopped without opening the mic")
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecordingForTesting)
        XCTAssertFalse(appState.hasActiveStartPreflightForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.path), "the retry's clip is kept")
        XCTAssertEqual(appState.retryableDictationCaptureForTesting?.url, clip)
        XCTAssertTrue(appState.canRetryLastFailedDictation, "Retry is available again")
    }

    /// A command follow-up window arriving while a hold start is in its
    /// check does not take over: no command mode, no mic, and the hold's
    /// start goes on to stop normally when released.
    func testCommandFollowUpDoesNotPreemptReservedHoldStartPreflight() async throws {
        let root = try makeTempDirectory("ResonantFollowUpPreflight")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, _, _) = await makeIsolatedAppState(root: root)
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)
        appState.commandModelReadyOverrideForTesting = true

        let checks = Counter()
        appState.beforeRejectNewCapturePreflightForTesting = {
            checks.count += 1
            await appState.startCommandFollowUpWindowForTesting(parentCommand: "open notes")
            XCTAssertFalse(appState.isInCommandModeForTesting, "the follow-up did not take over")
            XCTAssertEqual(micOpens.count, 0)
            XCTAssertTrue(appState.hasActiveStartPreflightForTesting, "the hold keeps its reservation")
            await appState.endMemo()
        }
        await appState.startMemo()

        XCTAssertEqual(checks.count, 1)
        XCTAssertFalse(appState.isInCommandModeForTesting)
        XCTAssertEqual(micOpens.count, 0)
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecordingForTesting)
        XCTAssertFalse(appState.hasActiveStartPreflightForTesting)
    }

    /// Relaunch with only a queued discard (no active marker): the first
    /// key-down skips the speculative mic warm, its start drains the queue,
    /// and the next key-down warms as usual.
    func testFirstPressAfterRelaunchWithPersistedDiscardQueueOnlySkipsSpeculativeMicWarm() async throws {
        let settings = SettingsManager.shared
        let hotkeyMode = settings.hotkeyMode
        let hotMic = settings.hotMicEnabled
        defer {
            settings.hotkeyMode = hotkeyMode
            settings.hotMicEnabled = hotMic
        }
        settings.hotkeyMode = .hold
        settings.hotMicEnabled = false

        let root = try makeTempDirectory("ResonantQueueRelaunch")
        defer { try? FileManager.default.removeItem(at: root) }
        // The previous run left one discard queued.
        let previousRun = RecoveryStore(rootURL: root)
        let queuedAudio = root.appendingPathComponent("queued-\(UUID().uuidString).caf")
        try Data(repeating: 6, count: 64).write(to: queuedAudio)
        let queued = ActiveCaptureRecovery(
            id: UUID(), kind: .dictation, startedAt: Date(), audioPath: queuedAudio.path,
            targetAppName: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
            pendingDisposition: .discard
        )
        _ = await previousRun.saveActiveCapture(queued)
        let transferred = await previousRun.transferActiveCaptureToPendingDiscard(id: queued.id)
        XCTAssertTrue(transferred)

        let (appState, _, recoveryStore) = await makeIsolatedAppState(root: root)
        await appState.reserveInterruptedCaptureForTesting()
        let hotkeys = appState.hotkeyManager
        hotkeys.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
        appState.bindHotkeyCallbacksForTesting()
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)
        let preparations = Counter()
        appState.prepareMicrophoneForCaptureGestureOverrideForTesting = { preparations.count += 1 }
        let releases = Counter()
        appState.beforeRejectNewCapturePreflightForTesting = {
            hotkeys.debugSimulateTriggerUp()
            await self.waitFor { appState.startPreflightReleaseRequestedForTesting }
            releases.count += 1
        }

        for press in 1...2 {
            hotkeys.debugSimulateTriggerDown(controlHeld: true)
            await waitFor { releases.count == press }
            await appState.waitForActiveHotkeyStartForTesting()
            await waitFor { !appState.hasActiveStartPreflightForTesting }
            if press == 1 {
                XCTAssertEqual(preparations.count, 0, "no speculative warm while a discard is queued")
                let queueAfter = await recoveryStore.loadPendingDiscards()
                XCTAssertTrue(queueAfter.isEmpty, "the start drained the queue")
                XCTAssertFalse(FileManager.default.fileExists(atPath: queuedAudio.path))
            } else {
                XCTAssertEqual(preparations.count, 1, "the next key-down warms as usual")
            }
            XCTAssertEqual(micOpens.count, 0)
            XCTAssertFalse(appState.isRecording)
        }
    }

    /// Fn down (speculative warm), then Shift: the rolled chord starts
    /// command mode, and releasing it while the start is in its check stops
    /// the start and tears the speculative warm down.
    func testRolledFnShiftCommandChordReleaseDuringPreflightTearsDownSpeculativeMicWarm() async throws {
        let settings = SettingsManager.shared
        let hotkeyMode = settings.hotkeyMode
        let hotMic = settings.hotMicEnabled
        let lowLatency = settings.lowLatencyMode
        defer {
            settings.hotkeyMode = hotkeyMode
            settings.hotMicEnabled = hotMic
            settings.lowLatencyMode = lowLatency
        }
        settings.hotkeyMode = .hold
        settings.hotMicEnabled = false
        settings.lowLatencyMode = false

        let root = try makeTempDirectory("ResonantRolledChord")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, _, _) = await makeIsolatedAppState(root: root)
        let hotkeys = appState.hotkeyManager
        hotkeys.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
        appState.bindHotkeyCallbacksForTesting()
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)
        let preparations = Counter()
        appState.prepareMicrophoneForCaptureGestureOverrideForTesting = { preparations.count += 1 }
        let warmTeardowns = Counter()
        appState.onWarmSessionTeardownForTesting = { warmTeardowns.count += 1 }
        let checks = Counter()
        let releases = Counter()
        appState.beforeRejectNewCapturePreflightForTesting = {
            checks.count += 1
            hotkeys.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await self.waitFor { appState.startPreflightReleaseRequestedForTesting }
            releases.count += 1
        }

        hotkeys.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
        XCTAssertEqual(preparations.count, 1, "Fn down warmed the mic")
        XCTAssertTrue(appState.hasEarlyMicrophoneWarmTaskForTesting)
        hotkeys.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
        await waitFor { releases.count == 1 }
        await waitFor { !appState.hasActiveStartPreflightForTesting }

        XCTAssertEqual(checks.count, 1, "the chord reached the command start's check")
        XCTAssertEqual(preparations.count, 1)
        XCTAssertEqual(micOpens.count, 0)
        XCTAssertFalse(appState.hasEarlyMicrophoneWarmTaskForTesting, "the speculative warm was dropped")
        XCTAssertEqual(warmTeardowns.count, 1, "the warm session was torn down")
        XCTAssertFalse(appState.isInCommandModeForTesting)
        XCTAssertFalse(appState.isRecording)
    }

    // MARK: Round 22: Clear Workspace vs launch recovery, hot mic after abort

    /// Clear Workspace starts while launch recovery is paused (a dictation in
    /// transcription, a memo right before its save). The clear's capture
    /// quiescence waits for recovery, which then stops: nothing is copied,
    /// saved or shown, and no new recovery starts during the clear.
    func testClearWorkspaceQuiescesInFlightLaunchRecoveryWithoutPublishingClipboardOrHistory() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        AuthManager().logout()

        for kind in [ActiveCaptureRecovery.Kind.dictation, .memo] {
            let root = try makeTempDirectory("ResonantClearRecovery")
            defer { try? FileManager.default.removeItem(at: root) }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ResonantTests-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root, pasteboard: pasteboard)
            _ = await appState.memoManager.load(from: dataStore)

            let audioURL = root.appendingPathComponent("interrupted-\(UUID().uuidString).caf")
            try Data(repeating: 2, count: 256).write(to: audioURL)
            let entryID = UUID()
            let entryDate = Date()
            let marker = pendingMarker(
                kind: kind, entryID: entryID, entryDate: entryDate, audioURL: audioURL,
                shouldPersistAudio: false, disposition: .persist, ownerSessionID: nil
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)

            let secret = kind == .dictation ? "recovered dictation secret" : "recovered memo secret"
            let pause = Gate()
            switch kind {
            case .dictation:
                // Paused inside transcription.
                appState.transcribeInterruptedCaptureOverrideForTesting = { _ in
                    await pause.wait()
                    return secret
                }
            case .memo:
                // Paused right after the marker names the memo, before its save.
                appState.transcribeInterruptedCaptureOverrideForTesting = { _ in secret }
                appState.afterPrepareActiveCaptureForPersistenceForTesting = { await pause.wait() }
            }

            let recovery = Task { @MainActor in await appState.recoverInterruptedCaptureForTesting() }
            await waitFor { pause.isWaiting }
            let quiesced = Counter()
            let clear = Task { @MainActor in
                await appState.beginWorkspaceClearQuiescenceForTesting()
                quiesced.count += 1
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(quiesced.count, 0, "\(kind): the clear waits for the paused recovery")

            pause.open()
            let recoveryResult = await recovery.value
            await clear.value
            XCTAssertEqual(quiesced.count, 1)
            XCTAssertFalse(recoveryResult, "\(kind): recovery stopped")
            XCTAssertFalse(appState.interruptedCaptureRecoveryDidRunForTesting, "\(kind): an aborted run does not count")

            // No new recovery while the clear runs.
            appState.afterPrepareActiveCaptureForPersistenceForTesting = nil
            appState.transcribeInterruptedCaptureOverrideForTesting = { _ in secret }
            XCTAssertTrue(appState.isClearingWorkspaceForTesting)
            let duringClear = await appState.recoverInterruptedCaptureForTesting()
            XCTAssertFalse(duringClear, "\(kind): no recovery during the clear")
            appState.endWorkspaceClearForTesting()

            XCTAssertNotEqual(pasteboard.string(forType: .string), secret, "\(kind): nothing copied")
            XCTAssertNil(dataStore.dictationEntry(id: entryID), "\(kind): no dictation saved")
            let memoSaved = await memoRowExists(entryID, in: dataStore)
            XCTAssertFalse(memoSaved, "\(kind): no memo saved")
            XCTAssertTrue(appState.memoManager.memos.isEmpty)
            XCTAssertTrue(appState.feedManager.items.isEmpty, "\(kind): nothing in the feed")
            // The marker stays for the clear's own recovery cleanup.
            let markerAfter = await recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerAfter?.id, marker.id, "\(kind): the marker is left to the clear")
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        }
    }

    /// A paused hot mic comes back when a hold start stops in its check:
    /// - a follow-up scheduled (through the real scheduler) during the check
    ///   runs, is turned away without resuming, and clears its handle; the
    ///   aborted start then resumes the hot mic;
    /// - a follow-up scheduled before the start is cancelled by it;
    /// - a follow-up replaced while it slept never clears its replacement's
    ///   handle, and while the replacement is still pending the aborted start
    ///   leaves the hot mic to it (it resumes it when it declines).
    func testAbortedHoldAfterCancellingCommandFollowUpResumesPausedHotMic() async throws {
        let settings = SettingsManager.shared
        let hotMic = settings.hotMicEnabled
        defer { settings.hotMicEnabled = hotMic }
        settings.hotMicEnabled = true

        enum FollowUp: CaseIterable { case scheduledDuringCheck, scheduledBeforeStart, replacedAndPendingAtAbort }
        for followUp in FollowUp.allCases {
            let root = try makeTempDirectory("ResonantHotMicResume")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, _, _) = await makeIsolatedAppState(root: root)
            let micOpens = Counter()
            stubMicrophone(of: appState, countingOpensIn: micOpens)
            appState.commandModelReadyOverrideForTesting = followUp != .replacedAndPendingAtAbort
            appState.hotMicPausedForTesting = true
            let resumes = Counter()
            appState.resumeHotMicAfterDictationOverrideForTesting = {
                resumes.count += 1
                appState.hotMicPausedForTesting = false
            }

            if followUp == .scheduledBeforeStart {
                appState.scheduleCommandFollowUpForTesting(parentCommand: "open notes")
                XCTAssertTrue(appState.hasCommandFollowUpTaskForTesting)
            }
            appState.beforeRejectNewCapturePreflightForTesting = {
                switch followUp {
                case .scheduledBeforeStart:
                    XCTAssertFalse(appState.hasCommandFollowUpTaskForTesting, "the reserved start cancelled the follow-up")
                case .scheduledDuringCheck:
                    appState.commandFollowUpDelayForTesting = .milliseconds(10)
                    appState.scheduleCommandFollowUpForTesting(parentCommand: "open notes")
                    XCTAssertTrue(appState.hasCommandFollowUpTaskForTesting)
                    await self.waitFor { !appState.hasCommandFollowUpTaskForTesting }
                    XCTAssertEqual(resumes.count, 0, "no hot mic while a start is being checked")
                    XCTAssertEqual(appState.hotMicPausedForTesting, true)
                    XCTAssertEqual(micOpens.count, 0)
                case .replacedAndPendingAtAbort:
                    appState.commandFollowUpDelayForTesting = .milliseconds(300)
                    appState.scheduleCommandFollowUpForTesting(parentCommand: "first")
                    appState.scheduleCommandFollowUpForTesting(parentCommand: "second")
                    // Let the replaced task observe its cancellation.
                    try? await Task.sleep(for: .milliseconds(50))
                    XCTAssertTrue(appState.hasCommandFollowUpTaskForTesting, "the replaced task kept its hands off the new handle")
                }
                await appState.endMemo()
            }
            await appState.startMemo()

            if followUp == .replacedAndPendingAtAbort {
                XCTAssertEqual(resumes.count, 0, "the pending follow-up owns the hot mic for now")
                XCTAssertEqual(appState.hotMicPausedForTesting, true)
                await waitFor { resumes.count == 1 }
                await waitFor { !appState.hasCommandFollowUpTaskForTesting }
            }
            XCTAssertEqual(resumes.count, 1, "the hot mic resumed (\(followUp))")
            XCTAssertEqual(appState.hotMicPausedForTesting, false)
            XCTAssertEqual(micOpens.count, 0)
            XCTAssertFalse(appState.isInCommandModeForTesting)
            XCTAssertFalse(appState.hasActiveStartPreflightForTesting)
        }
    }

    private func isRecoveredSuccessNotice(_ state: NotchOverlayState) -> Bool {
        if case .notice(let notice) = state {
            return notice.title.hasPrefix("Recovered")
        }
        return false
    }

    /// Launch recovery is stopped by a Clear Workspace that then rolls back.
    /// The next capture's gate runs the recovery it skipped and admits the
    /// capture: the interrupted dictation or memo is saved; a capture whose
    /// retry fails again is set aside; a discard owed is finished.
    func testRolledBackClearWorkspaceAfterInterruptedRecoveryAllowsNextCaptureToRecoverAndAdmit() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        AuthManager().logout()

        enum Case: CaseIterable { case dictationRecovered, memoRecovered, retryFailsAgain, discardOwed }
        for testCase in Case.allCases {
            let root = try makeTempDirectory("ResonantRolledBackClear")
            defer { try? FileManager.default.removeItem(at: root) }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ResonantTests-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root, pasteboard: pasteboard)
            _ = await appState.memoManager.load(from: dataStore)
            let micOpens = Counter()
            stubMicrophone(of: appState, countingOpensIn: micOpens)

            let kind: ActiveCaptureRecovery.Kind = testCase == .memoRecovered ? .memo : .dictation
            let audioURL = root.appendingPathComponent("interrupted-\(UUID().uuidString).caf")
            try Data(repeating: 4, count: 256).write(to: audioURL)
            let entryID = UUID()
            let marker = pendingMarker(
                kind: kind, entryID: entryID, entryDate: Date(), audioURL: audioURL,
                shouldPersistAudio: false,
                disposition: testCase == .discardOwed ? .discard : .persist,
                ownerSessionID: nil
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)
            await appState.reserveInterruptedCaptureForTesting()

            if testCase == .discardOwed {
                // Launch recovery is skipped because the clear already began.
                await appState.beginWorkspaceClearQuiescenceForTesting()
                let skipped = await appState.recoverInterruptedCaptureForTesting()
                XCTAssertFalse(skipped)
            } else {
                // Launch recovery is stopped mid-transcription by the clear.
                let pause = Gate()
                appState.transcribeInterruptedCaptureOverrideForTesting = { _ in
                    await pause.wait()
                    return "interrupted words"
                }
                let recovery = Task { @MainActor in await appState.recoverInterruptedCaptureForTesting() }
                await waitFor { pause.isWaiting }
                let clear = Task { @MainActor in await appState.beginWorkspaceClearQuiescenceForTesting() }
                try await Task.sleep(for: .milliseconds(50))
                pause.open()
                let stopped = await recovery.value
                await clear.value
                XCTAssertFalse(stopped)
            }
            XCTAssertFalse(appState.interruptedCaptureRecoveryDidRunForTesting, "\(testCase): recovery has not had its chance")
            let markerKept = await recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerKept?.id, marker.id, "\(testCase): marker retained")

            // The clear rolls back.
            appState.endWorkspaceClearForTesting()
            let recoveredText = "recovered after rollback"
            switch testCase {
            case .retryFailsAgain:
                appState.transcribeInterruptedCaptureOverrideForTesting = { _ in throw URLError(.cannotDecodeContentData) }
            default:
                appState.transcribeInterruptedCaptureOverrideForTesting = { _ in recoveredText }
            }

            // The next capture (a memo: it needs no speech model to start).
            await appState.startMemo()

            XCTAssertTrue(appState.interruptedCaptureRecoveryDidRunForTesting, "\(testCase): recovery ran")
            XCTAssertEqual(micOpens.count, 1, "\(testCase): the new capture was admitted")
            XCTAssertTrue(appState.isRecording, "\(testCase)")
            let markerAfter = await recoveryStore.loadActiveCaptureResult()
            XCTAssertEqual(markerAfter, .missing, "\(testCase): the old marker is resolved")
            switch testCase {
            case .dictationRecovered:
                XCTAssertNotNil(dataStore.dictationEntry(id: entryID), "the interrupted dictation was saved")
                // Post-processing may capitalize it and add closing punctuation.
                XCTAssertEqual(
                    pasteboard.string(forType: .string)?.lowercased().trimmingCharacters(in: .punctuationCharacters),
                    recoveredText
                )
                XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
            case .memoRecovered:
                let memoSaved = await memoRowExists(entryID, in: dataStore)
                XCTAssertTrue(memoSaved, "the interrupted memo was saved")
                XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
            case .retryFailsAgain:
                let unrecovered = root.appendingPathComponent("recovery/unrecovered")
                let setAside = (try? FileManager.default.contentsOfDirectory(atPath: unrecovered.path)) ?? []
                XCTAssertFalse(setAside.isEmpty, "the capture was set aside for manual rescue")
                XCTAssertNil(dataStore.dictationEntry(id: entryID))
            case .discardOwed:
                XCTAssertNil(dataStore.dictationEntry(id: entryID))
                XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path), "the discard finished")
            }
            await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
            XCTAssertFalse(appState.isRecording)
        }
    }

    private func isNotice(_ state: NotchOverlayState, titled title: String) -> Bool {
        if case .notice(let notice) = state {
            return notice.title == title
        }
        return false
    }

    /// Clear Workspace begins while recovery is at one of its last steps:
    /// copying a memo's audio, about to write a dictation's stream event,
    /// inside a stream write, or clearing its marker. Recovery publishes
    /// nothing more, selects nothing, shows no success notice, and leaves the
    /// marker and recording for the clear.
    func testClearWorkspaceDuringRecoveryActivityWriteOrMarkerCleanupSuppressesPublicationSelectionAndNotice() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        AuthManager().logout()

        enum Pause: CaseIterable {
            case memoAudioCopy, dictationQueuedActivity, dictationStreamWrite
            case dictationMarkerCleanup, memoMarkerCleanup
        }
        for pausePoint in Pause.allCases {
            let root = try makeTempDirectory("ResonantClearPublication")
            defer { try? FileManager.default.removeItem(at: root) }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ResonantTests-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root, pasteboard: pasteboard)
            _ = await appState.memoManager.load(from: dataStore)
            let kind: ActiveCaptureRecovery.Kind = [.memoMarkerCleanup, .memoAudioCopy].contains(pausePoint) ? .memo : .dictation
            let audioURL = root.appendingPathComponent("interrupted-\(UUID().uuidString).caf")
            try Data(repeating: 9, count: 256).write(to: audioURL)
            let entryID = UUID()
            let marker = pendingMarker(
                kind: kind, entryID: entryID, entryDate: Date(), audioURL: audioURL,
                shouldPersistAudio: pausePoint == .memoAudioCopy, disposition: .persist, ownerSessionID: nil
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)
            await appState.reserveInterruptedCaptureForTesting()
            appState.transcribeInterruptedCaptureOverrideForTesting = { _ in "recovered secret words" }

            let pause = Gate()
            let pauses = Counter()
            let appends = Counter()
            let pauseOnce: @MainActor () async -> Void = {
                guard pauses.count == 0 else { return }
                pauses.count += 1
                await pause.wait()
            }
            switch pausePoint {
            case .memoAudioCopy:
                appState.memoManager.afterPersistAudioForTesting = pauseOnce
            case .dictationQueuedActivity:
                appState.beforeDictationActivityTaskWriteForTesting = pauseOnce
                appState.activityStreamWriter.afterAppendEventForTesting = { appends.count += 1 }
            case .dictationStreamWrite:
                appState.activityStreamWriter.afterAppendEventForTesting = pauseOnce
            case .dictationMarkerCleanup, .memoMarkerCleanup:
                appState.beforeClearOwnedActiveCaptureForTesting = pauseOnce
            }

            let recovery = Task { @MainActor in await appState.recoverInterruptedCaptureForTesting() }
            await waitFor { pause.isWaiting }
            if pausePoint == .memoAudioCopy {
                let copiedAudio = root.appendingPathComponent("audio/\(entryID.uuidString).caf")
                XCTAssertTrue(FileManager.default.fileExists(atPath: copiedAudio.path), "memo audio copied into isolated root before clear")
            }
            let clear = Task { @MainActor in await appState.beginWorkspaceClearQuiescenceForTesting() }
            try await Task.sleep(for: .milliseconds(50))
            pause.open()
            let recoveryResult = await recovery.value
            await clear.value
            appState.endWorkspaceClearForTesting()
            appState.memoManager.afterPersistAudioForTesting = nil
            appState.beforeDictationActivityTaskWriteForTesting = nil
            appState.activityStreamWriter.afterAppendEventForTesting = nil
            appState.beforeClearOwnedActiveCaptureForTesting = nil

            XCTAssertFalse(recoveryResult, "\(pausePoint): recovery stopped")
            XCTAssertNil(appState.selectedFeedItemID, "\(pausePoint): nothing selected")
            XCTAssertFalse(isRecoveredSuccessNotice(appState.notchCoordinator.state), "\(pausePoint): no success notice")
            // The clear owns the marker and the recording.
            let markerAfter = await recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerAfter?.id, marker.id, "\(pausePoint): marker kept for the clear")
            if pausePoint != .dictationMarkerCleanup {
                // (A committed dictation already released its temporary
                // recording before its marker cleanup.)
                XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "\(pausePoint): recording kept for the clear")
            }
            switch pausePoint {
            case .memoAudioCopy:
                XCTAssertTrue(appState.memoManager.memos.isEmpty, "the memo was not listed")
                let memoSaved = await memoRowExists(entryID, in: dataStore)
                XCTAssertFalse(memoSaved, "the memo was not stored")
                XCTAssertTrue(appState.feedManager.items.isEmpty)
            case .dictationQueuedActivity:
                XCTAssertEqual(appends.count, 0, "the queued stream write did not run")
                let events = root.appendingPathComponent("stream/events")
                let eventFiles = ((try? FileManager.default.contentsOfDirectory(atPath: events.path)) ?? [])
                    .filter { $0.hasSuffix(".jsonl") }
                XCTAssertEqual(eventFiles, [], "no stream event written")
                XCTAssertTrue(appState.feedManager.items.isEmpty)
            case .dictationStreamWrite:
                XCTAssertTrue(appState.feedManager.items.isEmpty, "nothing published to the feed")
            case .dictationMarkerCleanup, .memoMarkerCleanup:
                break
            }
        }
    }

    /// The marker can no longer be prepared (it went away), and Clear
    /// Workspace begins while that attempt is under way: no "Save still
    /// pending" notice is shown over the clear.
    func testFailedMarkerPreparationDuringClearShowsNoSavePendingNotice() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        AuthManager().logout()

        for kind in [ActiveCaptureRecovery.Kind.dictation, .memo] {
            let root = try makeTempDirectory("ResonantPrepFailure")
            defer { try? FileManager.default.removeItem(at: root) }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("ResonantTests-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root, pasteboard: pasteboard)
            _ = await appState.memoManager.load(from: dataStore)
            let audioURL = root.appendingPathComponent("interrupted-\(UUID().uuidString).caf")
            try Data(repeating: 7, count: 256).write(to: audioURL)
            let marker = pendingMarker(
                kind: kind, entryID: UUID(), entryDate: Date(), audioURL: audioURL,
                shouldPersistAudio: false, disposition: .persist, ownerSessionID: nil
            )
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)
            await appState.reserveInterruptedCaptureForTesting()
            // The marker disappears during transcription, so preparing it fails.
            appState.transcribeInterruptedCaptureOverrideForTesting = { _ in
                _ = await recoveryStore.clearActiveCapture()
                return "words that will not be saved"
            }
            let pause = Gate()
            appState.afterPrepareActiveCaptureAttemptForTesting = { prepared in
                if !prepared { await pause.wait() }
            }

            let recovery = Task { @MainActor in await appState.recoverInterruptedCaptureForTesting() }
            await waitFor { pause.isWaiting }
            let clear = Task { @MainActor in await appState.beginWorkspaceClearQuiescenceForTesting() }
            try await Task.sleep(for: .milliseconds(50))
            pause.open()
            let recoveryResult = await recovery.value
            await clear.value
            appState.endWorkspaceClearForTesting()
            appState.afterPrepareActiveCaptureAttemptForTesting = nil

            XCTAssertFalse(recoveryResult, "\(kind): recovery stopped")
            XCTAssertFalse(isNotice(appState.notchCoordinator.state, titled: "Save still pending"), "\(kind): no save-pending notice")
            XCTAssertFalse(isRecoveredSuccessNotice(appState.notchCoordinator.state), "\(kind): no success notice")
            XCTAssertNil(dataStore.dictationEntry(id: marker.pendingEntryID!))
            XCTAssertTrue(appState.memoManager.memos.isEmpty)
        }
    }

    /// Clear Workspace begins while a discard is deleting the saved row
    /// (directly, or through the quarantine after the owner changed). The
    /// discard stops there: the feed item, archive and stream copies, the
    /// recording and the marker are left to the clear, and nothing is moved
    /// to the discard queue.
    func testLifecycleAbortDuringCaptureDiscardStopsBeforeFeedMirrorCleanupAndQueueFallback() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        enum Path: CaseIterable { case directDiscard, quarantineAfterOwnerChange }
        for path in Path.allCases {
            AuthManager().logout()
            let root = try makeTempDirectory("ResonantDiscardAbort")
            defer { try? FileManager.default.removeItem(at: root) }
            let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
            appState.convexClient.performRequestOverride = { request in
                self.ok(request, #"{"status":"success","value":null}"#)
            }
            var ownerSessionID: UUID?
            if path == .quarantineAfterOwnerChange {
                try await signIn("a", on: appState.authManager)
                ownerSessionID = appState.authManager.activeSessionID
            }

            // A saved dictation with its feed item and both mirrors.
            let entry = DictationEntry.make(
                id: UUID(), text: "Entry the discard must not half-remove", context: .empty,
                wordCount: 7, duration: 2, mode: .dictation, date: Date()
            )
            let saved = await dataStore.save(entry)
            XCTAssertTrue(saved)
            appState.feedManager.record(entry)
            _ = await appState.archiveWriter.writeDictation(entry: entry, rawTranscript: nil, deliveredText: nil, recordingURL: nil)
            let wroteEvent = await appState.activityStreamWriter.writeRecoveredDictationEvent(entry: entry, includeContextMetadata: false)
            XCTAssertTrue(wroteEvent)
            let mirrorsBefore = mirrorFiles(under: root)
            XCTAssertTrue(mirrorsBefore.contains { $0.hasSuffix(".md") && $0.contains(entry.id.uuidString.lowercased()) })
            XCTAssertTrue(mirrorsBefore.contains { $0.hasSuffix(".jsonl") })

            let audioURL = root.appendingPathComponent("interrupted-\(UUID().uuidString).caf")
            try Data(repeating: 5, count: 256).write(to: audioURL)
            var marker = pendingMarker(
                kind: .dictation, entryID: entry.id, entryDate: entry.date, audioURL: audioURL,
                shouldPersistAudio: false,
                disposition: path == .directDiscard ? .discard : .persist,
                ownerSessionID: ownerSessionID
            )
            if path == .quarantineAfterOwnerChange {
                marker.recoveryAttempts = 3
            }
            let savedMarker = await recoveryStore.saveActiveCapture(marker)
            XCTAssertTrue(savedMarker)
            await appState.reserveInterruptedCaptureForTesting()

            let pause = Gate()
            switch path {
            case .directDiscard:
                appState.deleteDictationEntryForRollbackOverrideForTesting = { _ in
                    await pause.wait()
                    return true
                }
            case .quarantineAfterOwnerChange:
                let switched = Counter()
                appState.beforeQuarantineActiveCaptureDispositionForTesting = {
                    guard switched.count == 0 else { return }
                    switched.count += 1
                    try? await self.signIn("b", on: appState.authManager)
                }
                // A failed delete would otherwise fall back to the queue.
                appState.deleteDictationEntryForRollbackOverrideForTesting = { _ in
                    await pause.wait()
                    return false
                }
            }

            let recovery = Task { @MainActor in await appState.recoverInterruptedCaptureForTesting() }
            await waitFor { pause.isWaiting }
            let clear = Task { @MainActor in await appState.beginWorkspaceClearQuiescenceForTesting() }
            try await Task.sleep(for: .milliseconds(50))
            pause.open()
            let recoveryResult = await recovery.value
            await clear.value
            appState.endWorkspaceClearForTesting()
            appState.deleteDictationEntryForRollbackOverrideForTesting = nil
            appState.beforeQuarantineActiveCaptureDispositionForTesting = nil

            XCTAssertFalse(recoveryResult, "\(path): recovery stopped")
            XCTAssertTrue(appState.feedManager.items.contains { $0.id == entry.id }, "\(path): feed item left to the clear")
            XCTAssertEqual(mirrorFiles(under: root), mirrorsBefore, "\(path): archive and stream copies left to the clear")
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "\(path): recording left to the clear")
            let markerAfter = await recoveryStore.loadActiveCapture()
            XCTAssertEqual(markerAfter?.id, marker.id, "\(path): marker left to the clear")
            let queued = await recoveryStore.loadPendingDiscards()
            XCTAssertTrue(queued.isEmpty, "\(path): nothing moved to the discard queue")
        }
    }

    /// The Keychain has answered (settings hydrated) but the auth manager
    /// has not yet applied the stored session. A's capture must not be
    /// judged "signed out" in that gap: the capture gate waits, and once the
    /// session is restored, recovery keeps A's capture.
    func testCaptureGateWaitsWhileSettingsHydratedBeforeAuthManagerResumes() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        let settings = SettingsManager.shared
        await settings.hydratePersistedAuthStateIfNeeded()
        XCTAssertTrue(settings.hasAuthoritativeAuthHydration, "the Keychain answered")
        let sessionA = UUID()
        settings.authToken = "token-a"
        settings.refreshToken = "refresh-a"
        settings.userId = "user-a"
        settings.userEmail = "a@example.com"
        AppDefaults.suite.set(sessionA.uuidString, forKey: AuthManager.persistedSessionIDDefaultsKey)
        AppDefaults.suite.set("user-a", forKey: AuthManager.persistedSessionUserIDDefaultsKey)

        let root = try makeTempDirectory("ResonantResumeGap")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        appState.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        XCTAssertNil(appState.authManager.activeSessionID)
        XCTAssertFalse(appState.authManager.hasResolvedPersistedSession)

        let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
        try Data(repeating: 8, count: 128).write(to: audioURL)
        let memoDate = Date()
        let memo = MemoEntry(id: UUID(), text: "A's memo from before the relaunch", title: "A memo", duration: 2, date: memoDate)
        let savedRow = await dataStore.save(memo)
        XCTAssertTrue(savedRow)
        appState.feedManager.record(memo)
        let marker = pendingMarker(
            kind: .memo, entryID: memo.id, entryDate: memoDate, audioURL: audioURL,
            shouldPersistAudio: false, disposition: .persist, ownerSessionID: sessionA
        )
        let savedMarker = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(savedMarker)
        appState.activeCaptureRecoveryIDForTesting = marker.id
        appState.interruptedCaptureRecoveryDidRunForTesting = true

        let blocked = await appState.rejectNewCaptureForPendingRecoveryForTesting()

        XCTAssertTrue(blocked, "the gate waits for the session to be applied")
        let memoKept = await memoRowExists(memo.id, in: dataStore)
        XCTAssertTrue(memoKept)
        XCTAssertTrue(appState.feedManager.items.contains { $0.id == memo.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let markerWhileWaiting = await recoveryStore.loadActiveCapture()
        XCTAssertEqual(markerWhileWaiting?.id, marker.id, "marker untouched")
        XCTAssertEqual(markerWhileWaiting?.pendingDisposition, .persist)
        XCTAssertEqual(markerWhileWaiting?.ownerSessionID, sessionA)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("recovery/unrecovered").path))

        await appState.authManager.resume()
        XCTAssertEqual(appState.authManager.activeSessionID, sessionA, "A's session restored")
        let stillPending = await appState.recoverInterruptedCaptureForTesting()

        XCTAssertFalse(stillPending)
        let memoAfter = await memoRowExists(memo.id, in: dataStore)
        XCTAssertTrue(memoAfter, "A's memo kept")
        XCTAssertTrue(appState.feedManager.items.contains { $0.id == memo.id })
        let markerAfter = await recoveryStore.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing, "recovered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path), "temporary audio released after recovery")
    }

    /// Escape lands while a start's check is running the deferred recovery.
    /// A second press meanwhile is turned away (the reservation stays), so
    /// recovery runs once; when it finishes, the first start stops without
    /// opening the microphone.
    func testEscapeDuringDeferredRecoveryPreflightDoesNotAdmitSecondConcurrentRecovery() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        AuthManager().logout()
        let root = try makeTempDirectory("ResonantEscapeRecovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, dataStore, recoveryStore) = await makeIsolatedAppState(root: root)
        appState.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        let micOpens = Counter()
        stubMicrophone(of: appState, countingOpensIn: micOpens)

        let audioURL = root.appendingPathComponent("capture-\(UUID().uuidString).caf")
        try Data(repeating: 1, count: 128).write(to: audioURL)
        let memoDate = Date()
        let memo = MemoEntry(id: UUID(), text: "A's memo waiting for its account", title: "Waiting memo", duration: 2, date: memoDate)
        let savedRow = await dataStore.save(memo)
        XCTAssertTrue(savedRow)
        var marker = pendingMarker(
            kind: .memo, entryID: memo.id, entryDate: memoDate, audioURL: audioURL,
            shouldPersistAudio: false, disposition: .persist, ownerSessionID: UUID()
        )
        let savedMarker = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(savedMarker)

        // Launch: the Keychain has not answered, so recovery waits.
        appState.authHydrationIsAuthoritativeOverrideForTesting = false
        let deferred = await appState.recoverInterruptedCaptureForTesting()
        XCTAssertTrue(deferred)
        XCTAssertFalse(appState.interruptedCaptureRecoveryDidRunForTesting)

        // A's account is back, and still owns the capture.
        try await signIn("a", on: appState.authManager)
        marker.ownerSessionID = appState.authManager.activeSessionID
        let reowned = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(reowned)

        let recoveryGate = Gate()
        let recoveryEventWrites = Counter()
        appState.activityStreamWriter.afterWriteEventForTesting = {
            recoveryEventWrites.count += 1
            await recoveryGate.wait()
        }
        let first = Task { @MainActor in await appState.startDictation() }
        await waitFor { recoveryGate.isWaiting }

        await appState.cancelActiveInteraction(reason: "escape")
        XCTAssertTrue(appState.hasActiveStartPreflightForTesting, "the reservation outlives Escape")
        await appState.startDictation()
        XCTAssertEqual(recoveryEventWrites.count, 1, "no second recovery started")
        XCTAssertEqual(micOpens.count, 0)
        XCTAssertFalse(appState.isRecording)

        recoveryGate.open()
        await first.value
        appState.activityStreamWriter.afterWriteEventForTesting = nil

        XCTAssertEqual(recoveryEventWrites.count, 1, "recovery ran once")
        XCTAssertEqual(micOpens.count, 0, "the cancelled start never opened the microphone")
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecordingForTesting)
        XCTAssertFalse(appState.hasActiveStartPreflightForTesting)
        let markerAfter = await recoveryStore.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing, "recovery finished")
        let memoKept = await memoRowExists(memo.id, in: dataStore)
        XCTAssertTrue(memoKept, "A's memo kept")
        let events = try String(
            contentsOf: root.appendingPathComponent("stream/events").appendingPathComponent(
                try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("stream/events").path).first)
            ),
            encoding: .utf8
        )
        XCTAssertEqual(events.components(separatedBy: memo.id.uuidString).count - 1, 1, "one stream event, no duplicate")
    }

    // MARK: Personalization after the account changes

    @MainActor
    private final class RouterSpies {
        var receipts = 0
        var snapshots = 0
        var terminalQuality = 0
        var rawHabits = 0
    }

    private func routeRequest(
        autoSend: Bool,
        isStillCurrent: @escaping @MainActor () -> Bool
    ) -> DeliveryPersonalizationRequest {
        let outcome = PasteManager.DeliveryOutcome(
            delivered: true,
            sent: false,
            receipt: nil,
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.tinyspeck.slackmacgap",
            requestedText: "hello",
            effectiveInsertedText: "hello"
        )
        let surface = SurfaceDescriptor(
            kind: .chat, appName: "Slack", bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "General", browserURL: nil, siteHost: nil, siteName: nil,
            fieldKind: .compose, conversationLabel: nil, documentLabel: nil, projectLabel: nil
        )
        let confidence = DictationConfidenceSnapshot(
            schemaVersion: DictationConfidenceSnapshot.schemaVersion,
            overall: DictationConfidenceScore(0.99),
            recognition: DictationConfidenceScore(0.99),
            rewrite: DictationConfidenceScore(0.99),
            delivery: DictationConfidenceScore(0.99),
            learningEligible: true,
            rawTranscriptHabitEligible: true,
            learningCapabilities: [.correctionDerivedMutations, .rawTranscriptHabits],
            autoSendEligible: true,
            reasons: [],
            voicedRatioBucket: nil,
            wordsPerSecondBucket: nil,
            segmentRecoveryAttempted: nil,
            segmentRecoveryUsed: nil,
            segmenterSource: nil,
            postProcessingChanged: nil,
            postProcessingChangedStageCount: nil,
            postProcessingChangedStages: nil
        )
        let qualityTrace = DictationQualityTrace(
            dictationID: nil, mode: "dictation", model: nil,
            targetBundleId: "com.tinyspeck.slackmacgap", surfaceKind: SurfaceKind.chat.rawValue,
            pasteDeliveryMode: "automatic", autoPaste: true, autoSend: autoSend, copyToClipboard: false,
            cloudProcessingEnabled: false, lowLatencyMode: false, selectionTransformUsed: false,
            cleanup: .notApplicable, transform: .notApplicable, confidence: nil,
            boostCounts: .zero, latencies: .init(event: nil)
        )
        return DeliveryPersonalizationRequest(
            deliveryOutcome: outcome,
            autoPasteRequested: true,
            autoSendRequested: autoSend,
            copiedToClipboard: false,
            selectionTransformUsed: false,
            targetApplication: nil,
            surface: surface,
            windowTitle: "General",
            browserURL: nil,
            rawTranscript: "raw words",
            contextPacket: nil,
            personalizationExposure: nil,
            qualityTrace: qualityTrace,
            boostAudit: nil,
            confidence: confidence,
            appliedStylePolicy: .none,
            isStillCurrent: isStillCurrent
        )
    }

    /// B signs in while A's delivery outcome is being registered: the row is
    /// registered, but nothing is observed, reported or learned for A.
    func testSignOutDuringPersonalizationRegistrationSkipsObservationQualityAndHabits() async throws {
        let root = try makeTempDirectory("ResonantRouterSwitch")
        defer { try? FileManager.default.removeItem(at: root) }
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        defer { Task { await outcomeStore.quiesceForWorkspaceClear() } }

        let sessionA = UUID()
        let sessionB = UUID()
        let active = ActiveSessionBox()

        enum Scenario: CaseIterable { case pendingSwitch, autoSentSwitch, pendingControl }
        for scenario in Scenario.allCases {
            active.current = sessionA
            let spies = RouterSpies()
            let gate = Gate()
            let router = DeliveryPersonalizationRouter(dependencies: .init(
                registerOutcome: { registration in
                    await gate.wait()
                    return await outcomeStore.register(registration)
                },
                observeReceipt: { _ in spies.receipts += 1 },
                observeSnapshot: { _ in
                    spies.snapshots += 1
                    return true
                },
                recordRawTranscriptHabit: { _ in spies.rawHabits += 1 },
                recordTerminalQuality: { _, _ in spies.terminalQuality += 1 },
                cancelObserverAndWait: {},
                quiesceOutcomeStore: {},
                completeOutcomeStoreClear: {},
                resumeOutcomeStoreAfterClear: {}
            ))
            let recordsBefore = await outcomeStore.records().count
            let request = routeRequest(autoSend: scenario == .autoSentSwitch) { active.current == sessionA }
            let route = Task { @MainActor in await router.route(request) }
            await waitFor { gate.isWaiting }
            if scenario != .pendingControl {
                active.current = sessionB
            }
            gate.open()
            let routed = await route.value
            let recordsAfter = await outcomeStore.records().count
            XCTAssertEqual(recordsAfter, recordsBefore + 1, "\(scenario): the outcome row was registered")

            switch scenario {
            case .pendingSwitch:
                XCTAssertEqual(routed.registrationResult, .insertedPending)
                XCTAssertEqual(spies.receipts + spies.snapshots + spies.terminalQuality + spies.rawHabits, 0)
            case .autoSentSwitch:
                XCTAssertEqual(routed.classification, .terminalExcluded(.excludedAutoSent))
                XCTAssertEqual(spies.terminalQuality, 0)
                XCTAssertEqual(spies.rawHabits, 0)
            case .pendingControl:
                XCTAssertEqual(spies.snapshots, 1, "the same delivery is observed while A stays")
            }
        }
    }

    /// An older memo start that lost its turn (cancelled while pausing the
    /// hot mic) never clears the owner of the memo that replaced it.
    func testSupersededMemoStartDoesNotClearReplacementMemoOwner() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }
        let root = try makeTempDirectory("ResonantMemoStart")
        defer { try? FileManager.default.removeItem(at: root) }
        let (appState, _, _) = await makeIsolatedAppState(root: root)
        appState.convexClient.performRequestOverride = { request in
            self.ok(request, #"{"status":"success","value":null}"#)
        }
        try await signIn("a", on: appState.authManager)

        let gate = Gate()
        appState.pauseHotMicForMemoStartOverrideForTesting = { await gate.wait() }
        appState.startMemoRecordingOverrideForTesting = { _ in }
        let attempt1 = Task { @MainActor in await appState.startMemo() }
        await waitFor { gate.isWaiting }

        await appState.cancelRecording(reason: "superseded_test", shouldTrackCancellation: false)
        try await signIn("b", on: appState.authManager)
        let sessionB = appState.authManager.activeSessionID
        appState.pauseHotMicForMemoStartOverrideForTesting = {}
        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        XCTAssertEqual(appState.activeMemoAuthSessionIDForTesting, sessionB)

        gate.open()
        await attempt1.value

        XCTAssertEqual(appState.activeMemoAuthSessionIDForTesting, sessionB, "the replacement memo keeps its owner")
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "cleanup", shouldTrackCancellation: false)
    }

    // MARK: - Account switch while a multi-step operation refreshes

    /// Signs in A with an opaque token (so the operation refreshes first),
    /// starts `operation`, signs in B while A's refresh hangs, then lets the
    /// refresh finish. Returns how many requests reached the network.
    private func requestsSentAfterSwitchDuringRefresh(
        _ operation: @escaping @MainActor (ConvexClient) async -> Void
    ) async throws -> (requests: Int, client: ConvexClient, authManager: AuthManager) {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.ok(request, #"{"status":"success","value":null}"#)
        }
        let userA = user("a")
        try await authManager.applyAuthenticatedSession(
            ConvexAuthTokens(token: "opaque-a", refreshToken: "refresh-a")
        ) { _ in userA }
        XCTAssertNil(client.resolvedCloudBearerToken, "A has no bearer token yet, so the operation refreshes")
        client.hasCloudAccess = true

        let refreshGate = Gate()
        let tokensA2 = tokens("a2")
        authManager.refreshSessionOverride = { _ in
            await refreshGate.wait()
            return tokensA2
        }
        authManager.currentUserOverride = { _ in userA }

        let run = Task { @MainActor in await operation(client) }
        await waitUntil { refreshGate.isWaiting }
        try await signIn("b", on: authManager)
        refreshGate.open()
        await run.value
        return (requests.count, client, authManager)
    }

    func testCompletionEmailIsNotSentToTheNewAccount() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = MeetingCompletionEmailPayload(
            meetingId: "meeting-1",
            meetingTitle: "Customer call",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            durationSeconds: 600,
            detectedApp: "Zoom",
            conferencingURL: nil,
            markdownPath: nil,
            transcript: "You: Hello"
        )
        let outcome = try await requestsSentAfterSwitchDuringRefresh { client in
            do {
                _ = try await client.sendMeetingCompletionEmail(payload: payload)
                XCTFail("sent user A's meeting email under user B")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertEqual(outcome.requests, 0)
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    func testCloudWorkspaceDeleteIsNotSentToTheNewAccount() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let outcome = try await requestsSentAfterSwitchDuringRefresh { client in
            let result = await client.deleteWorkspaceCloudData()
            guard case .failure(.accountChanged) = result else {
                return XCTFail("expected accountChanged, got \(result)")
            }
        }
        XCTAssertEqual(outcome.requests, 0, "workspaceSync:deleteAll never sent")
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    /// Cloud sync switched off in the build: it returns before any refresh
    /// or request.
    func testWorkspaceSyncSendsNothingWhileCloudSyncIsOff() async {
        let client = ConvexClient(authManager: AuthManager())
        client.workspaceCloudSyncEnabledOverride = false
        let requests = Counter()
        client.performRequestOverride = { request in
            requests.count += 1
            return self.ok(request, #"{"status":"success","value":null}"#)
        }
        let result = await client.syncWorkspaceTextBatch(dictations: [Self.dictation(0)], voiceNotes: [], meetings: [])
        guard case .failure(.serverError) = result else { return XCTFail("synced while cloud sync is off: \(result)") }
        XCTAssertEqual(requests.count, 0)
    }

    /// The account changes during the sync's preflight token refresh: the
    /// sync stops with `.accountChanged`, the same outcome as a switch
    /// mid-batch, and sends nothing.
    func testWorkspaceSyncIsNotSentToTheNewAccount() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let outcome = try await requestsSentAfterSwitchDuringRefresh { client in
            client.workspaceCloudSyncEnabledOverride = true
            let result = await client.syncWorkspaceTextBatch(dictations: [Self.dictation(0)], voiceNotes: [], meetings: [])
            guard case .failure(.accountChanged) = result else {
                return XCTFail("expected accountChanged, got \(result)")
            }
        }
        XCTAssertEqual(outcome.requests, 0, "workspaceSync:syncBatch never sent")
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    private static func dictation(_ index: Int) -> [String: Any] {
        ["id": "d\(index)", "timestamp": 1_700_000_000 + Double(index), "text": "Dictation \(index)"]
    }

    /// Signs in A with a bearer token (no refresh needed), holds the first
    /// workspace request until B has signed in, then lets it answer.
    private func workspaceRequestAnsweredAfterSwitch(
        _ operation: @escaping @MainActor (ConvexClient) async -> Void
    ) async throws -> (requests: Int, client: ConvexClient, authManager: AuthManager) {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        client.workspaceCloudSyncEnabledOverride = true
        client.hasCloudAccess = true
        let requests = Counter()
        let gate = Gate()
        client.performRequestOverride = { request in
            requests.count += 1
            await gate.wait()
            switch self.path(of: request) {
            case "workspaceSync:deleteAll":
                return self.ok(request, #"{"status":"success","value":{"dictations":1,"memos":0,"meetings":0}}"#)
            default:
                return self.ok(request, #"{"status":"success","value":{"dictations":50,"memos":0,"meetings":0,"inserted":50,"updated":0}}"#)
            }
        }
        try await signIn("a", on: authManager)

        let run = Task { @MainActor in await operation(client) }
        await waitUntil { gate.isWaiting }
        try await signIn("b", on: authManager)
        gate.open()
        await run.value
        return (requests.count, client, authManager)
    }

    /// B signs in while A's first batch is out (two batches queued): the sync
    /// stops with `.accountChanged` and sends no further batch.
    func testWorkspaceSyncStopsMidBatchWhenTheAccountChanges() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let progressReports = Counter()
        let outcome = try await workspaceRequestAnsweredAfterSwitch { client in
            let dictations = (0..<60).map(Self.dictation)
            let result = await client.syncWorkspaceTextBatch(
                dictations: dictations,
                voiceNotes: [],
                meetings: [],
                progress: { completed, _ in if completed > 0 { progressReports.count += 1 } }
            )
            guard case .failure(.accountChanged) = result else {
                return XCTFail("expected accountChanged, got \(result)")
            }
        }
        XCTAssertEqual(outcome.requests, 1, "the second batch was never sent")
        XCTAssertEqual(progressReports.count, 0, "no progress reported for A's batch under B")
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    /// B signs in while A's delete is out: `.accountChanged`, not an error for B.
    func testCloudWorkspaceDeleteAnsweredAfterTheAccountChangedIsAccountChanged() async throws {
        let snapshot = takeSnapshot()
        defer { restore(snapshot) }

        let outcome = try await workspaceRequestAnsweredAfterSwitch { client in
            let result = await client.deleteWorkspaceCloudData()
            guard case .failure(.accountChanged) = result else {
                return XCTFail("expected accountChanged, got \(result)")
            }
        }
        XCTAssertEqual(outcome.requests, 1)
        XCTAssertNil(outcome.client.lastStatusSyncError)
        assertSignedInAsB(outcome.authManager)
    }

    func testAccountChangedErrorDescribesTheSwitch() {
        XCTAssertEqual(ConvexClient.accountChangedError.localizedDescription, "Stopped because the signed-in account changed.")
        guard case .accountChanged = ConvexClient.accountChangedError else {
            return XCTFail("accountChangedError is \(ConvexClient.accountChangedError)")
        }
    }
}
