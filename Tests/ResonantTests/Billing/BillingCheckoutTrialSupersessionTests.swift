import AppKit
import XCTest
@testable import Resonant

/// A trial started for one account must never report its outcome (success,
/// "unresolved", or failure) to another account that signed in meanwhile.
/// Runs headless: the checkout window is a recorder, not AppKit.
@MainActor
final class BillingCheckoutTrialSupersessionTests: XCTestCase {

    // MARK: - Stubs

    private final class StubSubscriptionAccess: SubscriptionAccessing {
        var snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .free(hasUsedTrial: false),
            dailyFreeUses: DailyFreeUseAllowance(limit: 3, remaining: 3)
        )

        func refresh() {}
        func decision(for feature: ProFeature) -> PremiumFeatureAccessDecision { .unlimited }
        func recordSuccessfulUse(feature: ProFeature, source: String) -> Int? { nil }
    }

    @MainActor
    private final class RecordingAnalytics: BillingAnalyticsCapturing {
        var events: [String] = []

        func captureBillingEvent(_ event: String, properties: [String: Any]) {
            events.append(event)
        }

        func marketingAttributionQueryItems() -> [URLQueryItem] { [] }
    }

    @MainActor
    private final class StubHost: BillingCheckoutHost {
        let authManager: AuthManager
        let convexClient: ConvexClient
        let subscription = StubSubscriptionAccess()
        var subscriptionAccess: any SubscriptionAccessing { subscription }
        let analytics = RecordingAnalytics()
        var billingAnalytics: any BillingAnalyticsCapturing { analytics }

        init(authManager: AuthManager, convexClient: ConvexClient) {
            self.authManager = authManager
            self.convexClient = convexClient
        }

        var initiatedLoginSources: [String] = []

        func refreshPremiumFeatureAccess() {}
        func initiateLogin(source: String) { initiatedLoginSources.append(source) }
    }

    @MainActor
    private final class RecordingPresenter: BillingCheckoutPresenting {
        enum Screen: Equatable {
            case browserOpened, offer, syncing, success, pending
        }

        var screens: [Screen] = []
        var isPresented = false
        var dismissCount = 0
        var onClose: (@MainActor () -> Void)?
        /// The window's buttons, as last presented.
        var lastActions: BillingCheckoutWindowActions?

        /// The user closes the window (close button, Cmd-W).
        func simulateNativeClose() {
            isPresented = false
            onClose?()
        }

        func present(model: BillingCheckoutViewModel, actions: BillingCheckoutWindowActions) {
            lastActions = actions
            show(.offer)
        }

        func showBrowserOpened(model: BillingCheckoutViewModel) { show(.browserOpened) }
        func showOffer(model: BillingCheckoutViewModel) { show(.offer) }
        func showSyncing(model: BillingCheckoutViewModel) { show(.syncing) }
        func showSuccess(model: BillingCheckoutViewModel) { show(.success) }
        func showPending(model: BillingCheckoutViewModel) { show(.pending) }

        func dismiss() {
            dismissCount += 1
            isPresented = false
        }

        func activateApp() {}

        private func show(_ screen: Screen) {
            isPresented = true
            screens.append(screen)
        }
    }

    /// The `trials:startTrial` mutations sent, by account.
    @MainActor
    private final class TrialRequests {
        private(set) var accounts: [String] = []

        func record(_ request: URLRequest) {
            let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
            accounts.append(bearer.contains("header-b") ? "b" : bearer.contains("header-a") ? "a" : "?")
        }

        func count(for account: String) -> Int {
            accounts.filter { $0 == account }.count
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

    // MARK: - Stored state

    /// Auth settings and the cached plan a status sync may touch.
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
    ]

    private var savedSettings: [String?] = []
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        let settings = SettingsManager.shared
        savedSettings = [
            settings.authToken, settings.cloudAuthToken, settings.refreshToken, settings.userId,
            settings.userEmail, settings.userDisplayName, settings.userAvatarURL,
        ]
        savedDefaults = [:]
        for key in Self.defaultsKeys {
            if let value = AppDefaults.suite.object(forKey: key) {
                savedDefaults[key] = value
            }
            AppDefaults.suite.removeObject(forKey: key)
        }
        settings.authToken = nil
        settings.cloudAuthToken = nil
        settings.refreshToken = nil
        settings.userId = nil
        settings.userEmail = nil
        settings.userDisplayName = nil
        settings.userAvatarURL = nil
    }

    override func tearDown() async throws {
        AuthManager().logout()
        let settings = SettingsManager.shared
        settings.authToken = savedSettings[0]
        settings.cloudAuthToken = savedSettings[1]
        settings.refreshToken = savedSettings[2]
        settings.userId = savedSettings[3]
        settings.userEmail = savedSettings[4]
        settings.userDisplayName = savedSettings[5]
        settings.userAvatarURL = savedSettings[6]
        for key in Self.defaultsKeys {
            AppDefaults.suite.set(savedDefaults[key], forKey: key)
        }
    }

    // MARK: - Helpers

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

    private func signIn(_ name: String, on authManager: AuthManager) async throws {
        let user = ConvexAuthUser(_id: "user-\(name)", email: "\(name)@example.com", name: name)
        // JWT-shaped, so the client treats it as a Convex bearer token.
        let tokens = ConvexAuthTokens(token: "header-\(name).payload-\(name).signature-\(name)", refreshToken: "refresh-\(name)")
        try await authManager.applyAuthenticatedSession(tokens) { _ in user }
    }

    private nonisolated static func path(of request: URLRequest) -> String? {
        guard let body = request.httpBody,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return json["path"] as? String
    }

    private nonisolated static func ok(_ request: URLRequest, _ json: String) -> (Data, HTTPURLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    private static let trialStarted = #"{"status":"success","value":{"success":true,"reason":null,"trialStartedAt":1,"trialEndsAt":2}}"#
    private static let trialQuota = #"{"status":"success","value":{"isTrial":true,"isSubscribed":false,"subscriptionTier":"trial","hasUsedTrial":true,"trialDaysRemaining":7}}"#
    private static let usage = #"{"status":"success","value":{"dictationCount":0,"wordCount":0,"limit":5000}}"#

    private struct Harness {
        let authManager: AuthManager
        let host: StubHost
        let presenter: RecordingPresenter
        let module: BillingCheckoutModule
    }

    /// User A is signed in and the trial-start path is wired to `answer`.
    private func makeHarness(
        answer: @escaping @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> Harness {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        client.performRequestOverride = answer
        try await signIn("a", on: authManager)
        let host = StubHost(authManager: authManager, convexClient: client)
        let presenter = RecordingPresenter()
        let module = BillingCheckoutModule(windowController: presenter)
        module.attach(host: host)
        return Harness(authManager: authManager, host: host, presenter: presenter, module: module)
    }

    /// Signed in after billing checkout as a free user who hasn't used the
    /// trial: the module starts the trial.
    private func startTrialAfterSignIn(_ harness: Harness) -> Task<Void, Never> {
        let module = harness.module
        return Task { @MainActor in
            await module.handleSignInCompleted(source: "billing_checkout")
        }
    }

    private func assertReportedNothing(_ harness: Harness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(harness.module.trialActivationFailed, "a superseded trial is not a failed one", file: file, line: line)
        XCTAssertEqual(harness.presenter.screens, [.syncing], "no offer or success shown for the new account", file: file, line: line)
        for event in ["trial_started", "trial_start_unresolved", "trial_start_failed"] {
            XCTAssertFalse(harness.host.analytics.events.contains(event), "captured \(event)", file: file, line: line)
        }
    }

    private func assertSignedInAsB(_ authManager: AuthManager, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(authManager.isLoggedIn, file: file, line: line)
        XCTAssertEqual(authManager.userId, "user-b", file: file, line: line)
        XCTAssertNil(authManager.sessionExpiredMessage, file: file, line: line)
    }

    // MARK: - Tests

    /// B signs in while A's `trials:startTrial` is out.
    func testAccountSwitchDuringTrialStartReportsNothing() async throws {
        let gate = Gate()
        let harness = try await makeHarness { request in
            await gate.wait()
            return Self.ok(request, Self.trialStarted)
        }

        let run = startTrialAfterSignIn(harness)
        await waitUntil { gate.isWaiting }
        XCTAssertEqual(harness.presenter.screens, [.syncing])
        try await signIn("b", on: harness.authManager)
        gate.open()
        await run.value

        assertReportedNothing(harness)
        assertSignedInAsB(harness.authManager)
        XCTAssertEqual(harness.presenter.dismissCount, 1, "A's progress screen was retired")
        XCTAssertFalse(harness.presenter.isPresented)
    }

    /// A's trial started; B signs in while the status sync that follows is
    /// fetching A's plan.
    func testAccountSwitchDuringTrialStatusSyncReportsNothing() async throws {
        let quotaGate = Gate()
        let harness = try await makeHarness { request in
            switch Self.path(of: request) {
            case "trials:startTrial":
                return Self.ok(request, Self.trialStarted)
            case "usage:getQuotaLimits":
                await quotaGate.wait()
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }

        let run = startTrialAfterSignIn(harness)
        await waitUntil { quotaGate.isWaiting }
        try await signIn("b", on: harness.authManager)
        quotaGate.open()
        await run.value

        assertReportedNothing(harness)
        assertSignedInAsB(harness.authManager)
        XCTAssertFalse(harness.host.convexClient.isTrial, "A's trial was never applied")
    }

    /// The trial's task is cancelled while its request is out, and the
    /// request then fails: nothing is reported as a failure.
    func testCancelledTrialStartReportsNothing() async throws {
        let gate = Gate()
        let harness = try await makeHarness { _ in
            await gate.wait()
            throw URLError(.cancelled)
        }

        let run = startTrialAfterSignIn(harness)
        await waitUntil { gate.isWaiting }
        run.cancel()
        gate.open()
        await run.value

        assertReportedNothing(harness)
    }

    // MARK: - Progress screens and sign-ins from elsewhere

    /// Answers `trials:startTrial` (the first one waits on `firstTrial`, the
    /// second on `secondTrial`, if given; otherwise at once) and the status
    /// sync after it.
    private func answerTrials(
        _ trialRequests: TrialRequests,
        firstTrial: Gate? = nil,
        secondTrial: Gate? = nil
    ) -> @MainActor (URLRequest) async throws -> (Data, HTTPURLResponse) {
        { request in
            switch Self.path(of: request) {
            case "trials:startTrial":
                trialRequests.record(request)
                if trialRequests.accounts.count == 1, let firstTrial {
                    await firstTrial.wait()
                } else if trialRequests.accounts.count == 2, let secondTrial {
                    await secondTrial.wait()
                }
                return Self.ok(request, Self.trialStarted)
            case "usage:getQuotaLimits":
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }
    }

    /// A's trial is out; A signs out and B signs in from settings. A's
    /// "Starting your Pro trial" screen is retired, no trial starts for B,
    /// and A's late answer stays quiet.
    func testSignInFromSettingsAfterSignOutRetiresTheStaleTrialAndStartsNone() async throws {
        let trialRequests = TrialRequests()
        let gate = Gate()
        let harness = try await makeHarness(answer: answerTrials(trialRequests, firstTrial: gate))

        let run = startTrialAfterSignIn(harness)
        await waitUntil { gate.isWaiting }
        harness.authManager.logout()
        try await signIn("b", on: harness.authManager)
        await harness.module.handleSignInCompleted(source: "settings")

        XCTAssertGreaterThanOrEqual(harness.presenter.dismissCount, 1, "A's progress screen was retired")
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertEqual(trialRequests.count(for: "b"), 0, "no trial started for B")

        gate.open()
        await run.value

        assertReportedNothing(harness)
        XCTAssertEqual(trialRequests.accounts, ["a"])
        XCTAssertEqual(harness.presenter.dismissCount, 1, "A's late answer dismissed nothing more")
        XCTAssertFalse(harness.presenter.isPresented)
        assertSignedInAsB(harness.authManager)
    }

    /// A's trial is out and A signs out; nobody signs in. When A's request
    /// comes back, its progress screen is dismissed and nothing is reported.
    func testSignOutDuringTrialStartDismissesItsProgressScreen() async throws {
        let trialRequests = TrialRequests()
        let gate = Gate()
        let harness = try await makeHarness(answer: answerTrials(trialRequests, firstTrial: gate))

        let run = startTrialAfterSignIn(harness)
        await waitUntil { gate.isWaiting }
        harness.authManager.logout()
        gate.open()
        await run.value

        assertReportedNothing(harness)
        XCTAssertEqual(harness.presenter.dismissCount, 1)
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertFalse(harness.authManager.isLoggedIn)
    }

    /// The paywall offer is open and B, eligible for the trial, signs in from
    /// settings: the window refreshes to B's offer and no trial starts.
    func testSignInFromSettingsWithThePaywallOpenOnlyRefreshesTheOffer() async throws {
        let trialRequests = TrialRequests()
        // Never waits: a trial started by mistake fails the test, not hangs it.
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        harness.authManager.logout()

        harness.module.presentPaywall(source: .proTab)
        XCTAssertEqual(harness.presenter.screens, [.offer])
        try await signIn("b", on: harness.authManager)
        await harness.module.handleSignInCompleted(source: "settings")

        XCTAssertTrue(trialRequests.accounts.isEmpty, "no trial started")
        XCTAssertEqual(harness.presenter.screens, [.offer, .offer], "the open offer was refreshed")
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertFalse(harness.module.trialActivationFailed)
        for event in ["trial_started", "trial_start_unresolved", "trial_start_failed"] {
            XCTAssertFalse(harness.host.analytics.events.contains(event), "captured \(event)")
        }
    }

    /// A's trial is out when B signs in through billing checkout and starts
    /// B's own trial. A's late, superseded answer never dismisses B's window.
    func testStaleTrialNeverDismissesTheNewAccountsBillingFlow() async throws {
        let trialRequests = TrialRequests()
        let gateA = Gate()
        let gateB = Gate()
        let harness = try await makeHarness(answer: answerTrials(trialRequests, firstTrial: gateA, secondTrial: gateB))

        let runA = startTrialAfterSignIn(harness)
        await waitUntil { gateA.isWaiting }
        try await signIn("b", on: harness.authManager)
        let runB = startTrialAfterSignIn(harness)
        await waitUntil { gateB.isWaiting }
        XCTAssertEqual(trialRequests.accounts, ["a", "b"])

        gateA.open()
        await runA.value
        XCTAssertEqual(harness.presenter.dismissCount, 0, "A's late answer left B's window alone")
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.screens, [.syncing, .syncing])
        XCTAssertTrue(harness.host.analytics.events.isEmpty, "nothing reported for A")

        gateB.open()
        await runB.value
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.screens.last, .offer, "B's own flow reached its result")
        XCTAssertEqual(harness.host.analytics.events, ["trial_start_unresolved"], "only B's outcome")
        assertSignedInAsB(harness.authManager)
    }

    // MARK: - Stale hand-offs and replaced screens

    /// A's sign-in hand-off arrives only after A signed out and B signed in:
    /// it is A's, so it starts nothing and shows nothing.
    func testStaleBillingSignInCompletionForEndedSessionStartsNoTrial() async throws {
        let trialRequests = TrialRequests()
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        let sessionA = try XCTUnwrap(harness.authManager.activeSessionID)
        harness.authManager.logout()
        try await signIn("b", on: harness.authManager)
        let sessionB = harness.authManager.activeSessionID

        await harness.module.handleSignInCompleted(source: "billing_checkout", expectedSessionID: sessionA)

        XCTAssertTrue(trialRequests.accounts.isEmpty, "no trial started")
        XCTAssertTrue(harness.host.analytics.events.isEmpty)
        XCTAssertTrue(harness.presenter.screens.isEmpty)
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertFalse(harness.module.trialActivationFailed)
        XCTAssertEqual(harness.authManager.activeSessionID, sessionB)
        assertSignedInAsB(harness.authManager)
    }

    /// A's trial is out when A opens a fresh paywall. When the older trial
    /// comes back (unresolved, or failed), it neither overwrites the fresh
    /// offer nor switches it to the checkout fallback.
    func testFreshPaywallPreventsEarlierTrialFromOverwritingOfferOrSettingFallback() async throws {
        for fails in [false, true] {
            let gate = Gate()
            let harness = try await makeHarness { request in
                switch Self.path(of: request) {
                case "trials:startTrial":
                    await gate.wait()
                    if fails { throw URLError(.timedOut) }
                    return Self.ok(request, Self.trialStarted)
                case "usage:getQuotaLimits":
                    return Self.ok(request, Self.trialQuota)
                default:
                    return Self.ok(request, Self.usage)
                }
            }

            let run = startTrialAfterSignIn(harness)
            await waitUntil { gate.isWaiting }
            harness.module.presentPaywall(source: .proTab)
            gate.open()
            await run.value

            XCTAssertFalse(harness.module.trialActivationFailed, "fails: \(fails)")
            XCTAssertEqual(harness.presenter.screens, [.syncing, .offer], "fails: \(fails)")
            XCTAssertEqual(harness.presenter.dismissCount, 0, "fails: \(fails)")
            XCTAssertTrue(harness.presenter.isPresented, "fails: \(fails)")
            XCTAssertEqual(harness.host.analytics.events, ["paywall_viewed"], "fails: \(fails)")
            harness.authManager.logout()
        }
    }

    /// A's checkout sync is fetching A's plan when A opens a fresh paywall.
    /// When the fetch returns (now showing Pro), the old sync stops: no
    /// success or pending screen over the paywall, no dismissal, no sync
    /// analytics.
    func testFreshPaywallPreventsEarlierCheckoutPollFromOverwritingWithPendingOrSuccess() async throws {
        let quotaGate = Gate()
        let harness = try await makeHarness { request in
            switch Self.path(of: request) {
            case "usage:getQuotaLimits":
                await quotaGate.wait()
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }

        let module = harness.module
        let returnURL = try XCTUnwrap(URL(string: "resonant://billing/return?checkoutId=checkout-1"))
        let run = Task { @MainActor in await module.handleReturnURL(returnURL) }
        await waitUntil { quotaGate.isWaiting }
        XCTAssertEqual(harness.presenter.screens, [.syncing])

        harness.module.presentPaywall(source: .proTab)
        // Had the old sync gone on, it would now see Pro and show success.
        harness.host.subscription.snapshot = SubscriptionAccessSnapshot(
            isLoggedIn: true,
            entitlement: .pro,
            dailyFreeUses: .unavailable
        )
        quotaGate.open()
        let handled = await run.value

        XCTAssertTrue(handled)
        XCTAssertEqual(harness.presenter.screens, [.syncing, .offer], "no success or pending over the paywall")
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.host.analytics.events, ["checkout_returned_to_app", "paywall_viewed"])
    }

    // MARK: - The user closes the window

    private static let proSnapshot = SubscriptionAccessSnapshot(
        isLoggedIn: true,
        entitlement: .pro,
        dailyFreeUses: .unavailable
    )

    /// The user closes the window while the trial starts. When the trial
    /// comes back (now Pro), nothing reopens the window or reports it.
    func testNativeCloseDuringTrialStartStopsTheRun() async throws {
        let gate = Gate()
        let harness = try await makeHarness { request in
            switch Self.path(of: request) {
            case "trials:startTrial":
                await gate.wait()
                return Self.ok(request, Self.trialStarted)
            case "usage:getQuotaLimits":
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }

        let run = startTrialAfterSignIn(harness)
        await waitUntil { gate.isWaiting }
        harness.presenter.simulateNativeClose()
        // Had the run gone on, it would now see Pro and show success.
        harness.host.subscription.snapshot = Self.proSnapshot
        gate.open()
        await run.value

        XCTAssertEqual(harness.presenter.screens, [.syncing], "the closed window was not reopened")
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertFalse(harness.module.trialActivationFailed)
        XCTAssertTrue(harness.host.analytics.events.isEmpty, "\(harness.host.analytics.events)")
    }

    /// The user closes the window while the checkout sync polls. When the
    /// poll comes back (now Pro), the sync stops without reporting success.
    func testNativeCloseDuringCheckoutSyncStopsThePoll() async throws {
        let quotaGate = Gate()
        let harness = try await makeHarness { request in
            switch Self.path(of: request) {
            case "usage:getQuotaLimits":
                await quotaGate.wait()
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }

        let module = harness.module
        let returnURL = try XCTUnwrap(URL(string: "resonant://billing/return?checkoutId=checkout-1"))
        let run = Task { @MainActor in await module.handleReturnURL(returnURL) }
        await waitUntil { quotaGate.isWaiting }
        harness.presenter.simulateNativeClose()
        harness.host.subscription.snapshot = Self.proSnapshot
        quotaGate.open()
        let handled = await run.value

        XCTAssertTrue(handled)
        XCTAssertEqual(harness.presenter.screens, [.syncing], "no success or pending after the close")
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertEqual(harness.host.analytics.events, ["checkout_returned_to_app"])
    }

    /// The real window controller reports a user close of its own window,
    /// once, and nothing else: not other windows, not `dismiss()`.
    func testWindowControllerReportsOnlyAUserCloseOfItsOwnWindow() throws {
        _ = NSApplication.shared
        let controller = BillingCheckoutWindowController()
        var closes = 0
        controller.onClose = { closes += 1 }

        let unrelated = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: true)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: unrelated))
        XCTAssertEqual(closes, 0, "no window of its own yet")

        let snapshot = SubscriptionAccessSnapshot(isLoggedIn: false, entitlement: .free(hasUsedTrial: false), dailyFreeUses: .unavailable)
        let model = BillingCheckoutViewModel(
            mode: .offer(source: .proTab),
            isLoggedIn: false,
            paywall: snapshot.billingPaywall,
            success: snapshot.billingSuccess
        )
        let actions = BillingCheckoutWindowActions(
            startCheckout: { _, _ in false },
            startTrial: { _ in },
            checkAgain: { _ in },
            signIn: { _ in },
            openBillingPage: {},
            dismiss: {}
        )

        controller.present(model: model, actions: actions)
        let window = try XCTUnwrap(controller.presentedWindow)
        XCTAssertTrue(controller.isPresented)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: unrelated))
        XCTAssertEqual(closes, 0, "another window's close is ignored")

        window.close() // what the close button and Cmd-W do
        XCTAssertEqual(closes, 1)
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.presentedWindow)

        controller.present(model: model, actions: actions)
        XCTAssertTrue(controller.isPresented)
        controller.dismiss()
        XCTAssertEqual(closes, 1, "dismiss() is not a user close")
        XCTAssertFalse(controller.isPresented)
    }

    // MARK: - Closing the paywall during its sign-in

    /// Opens the paywall and presses its Sign In button.
    private func signInFromPaywall(_ harness: Harness) throws {
        harness.module.presentPaywall(source: .proTab)
        let actions = try XCTUnwrap(harness.presenter.lastActions)
        actions.signIn(.proTab)
        XCTAssertEqual(harness.host.initiatedLoginSources, ["billing_checkout"])
    }

    /// The user closes the paywall (close button) while its sign-in runs:
    /// finishing the sign-in starts no trial and reopens nothing.
    func testNativeCloseDuringPaywallSignInCancelsTrialHandoff() async throws {
        let trialRequests = TrialRequests()
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        let sessionID = harness.authManager.activeSessionID

        try signInFromPaywall(harness)
        harness.presenter.simulateNativeClose()
        await harness.module.handleSignInCompleted(source: "billing_checkout", expectedSessionID: sessionID)

        XCTAssertTrue(trialRequests.accounts.isEmpty, "no trial started")
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.screens, [.offer])
        XCTAssertEqual(harness.host.analytics.events, ["paywall_viewed"])
    }

    /// Same, closed with the window's own Close button.
    func testDismissActionDuringPaywallSignInCancelsTrialHandoff() async throws {
        let trialRequests = TrialRequests()
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        let sessionID = harness.authManager.activeSessionID

        try signInFromPaywall(harness)
        try XCTUnwrap(harness.presenter.lastActions).dismiss()
        await harness.module.handleSignInCompleted(source: "billing_checkout", expectedSessionID: sessionID)

        XCTAssertTrue(trialRequests.accounts.isEmpty, "no trial started")
        XCTAssertFalse(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.dismissCount, 1)
        XCTAssertEqual(harness.presenter.screens, [.offer])
        XCTAssertEqual(harness.host.analytics.events, ["paywall_viewed"])
    }

    /// A cancelled paywall sign-in does not block a later direct trial
    /// sign-in (from the Account tab): that one starts the trial.
    func testDirectTrialSignInFromSettingsStillStartsTrialAfterCancelledPaywallSignIn() async throws {
        let trialRequests = TrialRequests()
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        let subscription = harness.host.subscription
        // The trial starts, and the plan then shows Pro.
        harness.host.convexClient.performRequestOverride = { request in
            switch Self.path(of: request) {
            case "trials:startTrial":
                trialRequests.record(request)
                subscription.snapshot = Self.proSnapshot
                return Self.ok(request, Self.trialStarted)
            case "usage:getQuotaLimits":
                return Self.ok(request, Self.trialQuota)
            default:
                return Self.ok(request, Self.usage)
            }
        }
        let sessionID = harness.authManager.activeSessionID

        try signInFromPaywall(harness)
        harness.presenter.simulateNativeClose()
        harness.module.prepareTrialStartAfterSignIn(source: .accountTab)
        await harness.module.handleSignInCompleted(source: "billing_checkout", expectedSessionID: sessionID)

        XCTAssertEqual(trialRequests.accounts, ["a"], "the trial started")
        XCTAssertEqual(harness.presenter.screens, [.offer, .syncing, .success])
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.host.analytics.events, ["paywall_viewed", "trial_started"])
    }

    /// The user closes the paywall mid sign-in, then reopens it without
    /// pressing Sign In again. The earlier sign-in finishing refreshes the
    /// open offer and starts no trial.
    func testReopeningPaywallAfterCancelledPaywallSignInRefreshesOfferWithoutStartingTrial() async throws {
        let trialRequests = TrialRequests()
        let harness = try await makeHarness(answer: answerTrials(trialRequests))
        let sessionID = harness.authManager.activeSessionID

        try signInFromPaywall(harness)
        harness.presenter.simulateNativeClose()
        harness.module.presentPaywall(source: .proTab)
        await harness.module.handleSignInCompleted(source: "billing_checkout", expectedSessionID: sessionID)

        XCTAssertTrue(trialRequests.accounts.isEmpty, "no trial started")
        XCTAssertTrue(harness.presenter.isPresented)
        XCTAssertEqual(harness.presenter.screens, [.offer, .offer, .offer], "the reopened offer was refreshed")
        XCTAssertEqual(harness.presenter.dismissCount, 0)
        XCTAssertEqual(harness.host.analytics.events, ["paywall_viewed", "paywall_viewed"])
    }

    /// Control: the same failure for the account still signed in is a real
    /// failure; the offer falls back to checkout and the failure is captured.
    func testTrialStartFailureForTheCurrentAccountIsReported() async throws {
        let harness = try await makeHarness { _ in throw URLError(.timedOut) }

        await startTrialAfterSignIn(harness).value

        XCTAssertTrue(harness.module.trialActivationFailed)
        XCTAssertEqual(harness.presenter.screens, [.syncing, .offer])
        XCTAssertEqual(harness.host.analytics.events, ["trial_start_failed"])
    }
}
