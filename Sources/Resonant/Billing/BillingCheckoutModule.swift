import AppKit
import Foundation

@MainActor
final class BillingCheckoutModule {
    private let analytics = BillingCheckoutAnalytics()
    private let windowController: any BillingCheckoutPresenting
    private weak var host: (any BillingCheckoutHost)?
    private var activeSource: BillingPaywallSource?
    /// Once in-app trial activation fails, offers fall back to the Polar
    /// browser checkout so the trial button never becomes a dead loop.
    private(set) var trialActivationFailed = false
    /// The trial activation or checkout sync whose progress screen
    /// ("Starting your Pro trial", "Syncing") is up. Only that run may
    /// retire the screen, so a stale run never closes a newer window.
    private var activeProgressToken: UUID?

    /// Whether an in-flight `"billing_checkout"` sign-in was started from
    /// the open paywall window, so closing that window cancels the trial
    /// hand-off without affecting direct trial sign-ins (Settings,
    /// onboarding).
    private enum PendingBillingSignIn: Equatable {
        case none
        case paywallOpen
        case paywallCancelled
    }
    private var pendingBillingSignIn: PendingBillingSignIn = .none

    convenience init() {
        self.init(windowController: BillingCheckoutWindowController())
    }

    /// - Parameter windowController: the checkout window; tests supply a
    ///   recorder.
    init(windowController: any BillingCheckoutPresenting) {
        self.windowController = windowController
        windowController.onClose = { [weak self] in
            self?.handleWindowClosedByUser()
        }
    }

    /// The user closed the window (close button, Cmd-W, or its own Close).
    /// A run still in flight no longer owns a screen, so it stops without
    /// reopening the window or reporting its outcome; a sign-in started from
    /// the paywall no longer starts a trial when it finishes.
    private func handleWindowClosedByUser() {
        activeProgressToken = nil
        if pendingBillingSignIn == .paywallOpen {
            pendingBillingSignIn = .paywallCancelled
        }
    }

    func attach(appState: AppState) {
        attach(host: appState)
    }

    func attach(host: any BillingCheckoutHost) {
        self.host = host
    }

    /// Whether the run `token`, started for `sessionID`, may still report:
    /// its task is running, the same account is signed in, and its progress
    /// screen was not replaced (a fresh paywall, the browser checkout, a
    /// newer run, or the window was closed). A run that fails this stops
    /// quietly instead of overwriting what is on screen now or reporting
    /// its outcome (or failure) to whoever is signed in now.
    private func isStillCurrent(
        _ sessionID: UUID?,
        token: UUID,
        on host: any BillingCheckoutHost
    ) -> Bool {
        !Task.isCancelled
            && host.authManager.activeSessionID == sessionID
            && activeProgressToken == token
    }

    /// A run that was superseded or cancelled takes down its own progress
    /// screen (nothing else would) unless a newer screen replaced it.
    private func retireProgressIfCurrent(_ token: UUID) {
        guard activeProgressToken == token else { return }
        activeProgressToken = nil
        windowController.dismiss()
    }

    /// A run finished and is about to show its result.
    private func finishProgress(_ token: UUID) {
        if activeProgressToken == token {
            activeProgressToken = nil
        }
    }

    func presentPaywall(source: BillingPaywallSource) {
        guard let host else { return }
        let subscription = host.subscriptionAccess.snapshot
        activeSource = source
        activeProgressToken = nil
        // A fresh paywall gets a fresh shot at the card-free trial: one
        // transient failure must not downgrade every later offer this session
        // to card-required checkout. Failing again re-engages the fallback.
        trialActivationFailed = false

        analytics.capturePaywallViewed(
            analyticsManager: host.billingAnalytics,
            source: source,
            tier: subscription.entitlement.rawTier,
            hasUsedTrial: subscription.hasUsedTrial
        )

        windowController.present(
            model: viewModel(mode: .offer(source: source)),
            actions: makeWindowActions()
        )
    }

    func openAccountBillingPage() {
        NSWorkspace.shared.open(urlBuilder.accountBillingURL)
    }

    /// A direct trial sign-in (Settings, onboarding): its hand-off always
    /// starts the trial, whatever happened to an earlier paywall sign-in.
    func prepareTrialStartAfterSignIn(source: BillingPaywallSource) {
        activeSource = source
        pendingBillingSignIn = .none
    }

    /// A sign-in finished. Only a sign-in started from billing checkout
    /// goes on to start the trial; any other sign-in never does, and only
    /// refreshes a checkout window that is already open.
    ///
    /// - Parameter expectedSessionID: the session the sign-in created. If it
    ///   has already ended (signed out or replaced), this hand-off is stale
    ///   and does nothing.
    func handleSignInCompleted(source: String, expectedSessionID: UUID? = nil) async {
        guard let host else {
            return
        }
        if let expectedSessionID {
            guard host.authManager.activeSessionID == expectedSessionID else { return }
        }

        // Consumed by this (current) hand-off. A paywall sign-in whose window
        // was closed meanwhile is treated as an ordinary sign-in.
        let priorPaywallSignIn = pendingBillingSignIn
        pendingBillingSignIn = .none

        guard source == "billing_checkout", priorPaywallSignIn != .paywallCancelled else {
            // Not a billing sign-in (or its paywall was closed): never start
            // a trial, only bring an open window up to date.
            if activeProgressToken != nil {
                // The previous account's trial or checkout sync is still on
                // screen: retire it rather than start anything for this one.
                activeProgressToken = nil
                windowController.dismiss()
                return
            }
            guard windowController.isPresented else {
                return
            }
            host.refreshPremiumFeatureAccess()
            trialActivationFailed = false
            let subscription = host.subscriptionAccess.snapshot
            if subscription.hasUnlimitedAccess {
                windowController.showSuccess(model: viewModel(mode: .success))
            } else {
                windowController.showOffer(model: viewModel(mode: .offer(source: activeSource ?? .proTab)))
            }
            return
        }

        // A fresh billing sign-in: no earlier run's screen or failure carries over.
        activeProgressToken = nil
        trialActivationFailed = false
        let source = activeSource ?? .proTab
        host.refreshPremiumFeatureAccess()
        let subscription = host.subscriptionAccess.snapshot

        switch BillingCheckoutPostSignInAction.resolve(for: subscription) {
        case .showSuccess:
            windowController.present(
                model: viewModel(mode: .success),
                actions: makeWindowActions()
            )
        case .startTrial:
            await startTrial(
                source: source,
                expectedSessionID: expectedSessionID ?? host.authManager.activeSessionID
            )
        case .showOffer:
            // Terminal event for the sign-in→trial gap: without it the funnel
            // goes dark between auth_signed_in and trial_started.
            host.billingAnalytics.captureBillingEvent("trial_offer_shown", properties: [
                "source": source.rawValue,
                "tier": subscription.entitlement.rawTier
            ])
            windowController.present(
                model: viewModel(mode: .offer(source: source)),
                actions: makeWindowActions()
            )
        }
    }

    func handleReturnURL(_ url: URL) async -> Bool {
        guard BillingCheckoutReturnURL.matches(url) else {
            return false
        }

        guard let host else {
            return true
        }

        let checkoutID = BillingCheckoutReturnURL.checkoutID(in: url)
        analytics.captureCheckoutReturned(
            analyticsManager: host.billingAnalytics,
            path: url.path,
            checkoutID: checkoutID
        )
        await finishCheckout(checkoutID: checkoutID)
        return true
    }

    private func startCheckout(plan: BillingCheckoutPlan, source: BillingPaywallSource) -> Bool {
        guard let host else {
            return false
        }

        guard let checkoutURL = urlBuilder.checkoutURL(
            plan: plan,
            source: source,
            customerEmail: host.authManager.userEmail,
            userID: host.authManager.userId,
            marketingAttributionQueryItems: host.billingAnalytics.marketingAttributionQueryItems()
        ) else {
            analytics.captureCheckoutOpenFailed(
                analyticsManager: host.billingAnalytics,
                plan: plan,
                source: source,
                reason: "invalid_url"
            )
            return false
        }

        analytics.captureCheckoutStarted(
            analyticsManager: host.billingAnalytics,
            plan: plan,
            source: source
        )

        let didOpen = NSWorkspace.shared.open(checkoutURL)
        if didOpen {
            // The browser checkout replaces any trial or sync still running.
            activeProgressToken = nil
            windowController.showBrowserOpened(model: viewModel(mode: .browserOpened))
        } else {
            analytics.captureCheckoutOpenFailed(
                analyticsManager: host.billingAnalytics,
                plan: plan,
                source: source,
                reason: "workspace_open_failed"
            )
        }
        return didOpen
    }

    private func finishCheckout(checkoutID: String?) async {
        guard let host else {
            return
        }

        // Credits the account that checked out. If it is signed out or
        // replaced while polling, stop: never credit or time out on another.
        let sessionID = host.authManager.activeSessionID
        let token = UUID()
        activeProgressToken = token
        windowController.activateApp()
        windowController.showSyncing(model: viewModel(mode: .syncing(checkoutID: checkoutID)))

        for attempt in 1...10 {
            await host.convexClient.syncStatus()
            guard isStillCurrent(sessionID, token: token, on: host) else {
                retireProgressIfCurrent(token)
                return
            }
            host.refreshPremiumFeatureAccess()
            let subscription = host.subscriptionAccess.snapshot

            if subscription.hasUnlimitedAccess {
                analytics.captureSubscriptionSyncSucceeded(
                    analyticsManager: host.billingAnalytics,
                    checkoutID: checkoutID,
                    attempt: attempt,
                    tier: subscription.entitlement.rawTier
                )
                finishProgress(token)
                windowController.showSuccess(model: viewModel(mode: .success))
                return
            }

            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard isStillCurrent(sessionID, token: token, on: host) else {
                retireProgressIfCurrent(token)
                return
            }
        }

        // The last check (after the final sleep) still holds: no await since.
        analytics.captureSubscriptionSyncTimeout(
            analyticsManager: host.billingAnalytics,
            checkoutID: checkoutID
        )
        finishProgress(token)
        windowController.showPending(model: viewModel(mode: .pending(checkoutID: checkoutID)))
    }

    /// - Parameter expectedSessionID: the session the trial is for, if the
    ///   caller knows it; nothing starts if that session has ended.
    private func startTrial(source: BillingPaywallSource, expectedSessionID: UUID? = nil) async {
        guard let host else {
            return
        }

        // The trial is for the account signed in now (and the one expected,
        // if given). If that account is signed out or replaced meanwhile,
        // stop quietly: its outcome is not the new account's success or
        // failure.
        guard let sessionID = host.authManager.activeSessionID else { return }
        if let expectedSessionID {
            guard sessionID == expectedSessionID else { return }
        }
        activeSource = source
        let token = UUID()
        activeProgressToken = token
        windowController.activateApp()
        windowController.showSyncing(model: viewModel(mode: .activatingTrial))

        do {
            try await host.convexClient.startTrial()
            guard isStillCurrent(sessionID, token: token, on: host) else {
                retireProgressIfCurrent(token)
                return
            }
            host.refreshPremiumFeatureAccess()
            let subscription = host.subscriptionAccess.snapshot

            if subscription.hasUnlimitedAccess {
                host.billingAnalytics.captureBillingEvent("trial_started", properties: [
                    "source": source.rawValue,
                    "tier": subscription.entitlement.rawTier
                ])
                finishProgress(token)
                windowController.showSuccess(model: viewModel(mode: .success))
                return
            }

            host.billingAnalytics.captureBillingEvent("trial_start_unresolved", properties: [
                "source": source.rawValue,
                "tier": subscription.entitlement.rawTier
            ])
            trialActivationFailed = true
            finishProgress(token)
            windowController.showOffer(model: viewModel(mode: .offer(source: source)))
        } catch is CancellationError {
            // Superseded (account switch) or cancelled: nothing to report,
            // and its progress screen must not linger for another account.
            retireProgressIfCurrent(token)
            return
        } catch {
            guard isStillCurrent(sessionID, token: token, on: host) else {
                retireProgressIfCurrent(token)
                return
            }
            host.billingAnalytics.captureBillingEvent("trial_start_failed", properties: [
                "source": source.rawValue,
                "error": error.localizedDescription
            ])
            trialActivationFailed = true
            finishProgress(token)
            windowController.showOffer(model: viewModel(mode: .offer(source: source)))
        }
    }

    private var urlBuilder: BillingCheckoutURLBuilder {
        BillingCheckoutURLBuilder(
            authBaseURL: AppRuntime.appEnvironment.authBaseURL(),
            callbackScheme: AuthManager.preferredCallbackScheme
        )
    }

    private func viewModel(mode: BillingCheckoutViewMode) -> BillingCheckoutViewModel {
        let subscription = host?.subscriptionAccess.snapshot ?? SubscriptionAccessSnapshot(
            isLoggedIn: false,
            entitlement: .free(hasUsedTrial: false),
            dailyFreeUses: .unavailable
        )

        var paywall = subscription.billingPaywall
        if trialActivationFailed, paywall.primaryAction == .startTrial {
            paywall = subscription.billingPaywallCheckoutFallback
        }

        return BillingCheckoutViewModel(
            mode: mode,
            isLoggedIn: host?.authManager.isLoggedIn ?? false,
            paywall: paywall,
            success: subscription.billingSuccess
        )
    }

    private func makeWindowActions() -> BillingCheckoutWindowActions {
        BillingCheckoutWindowActions(
            startCheckout: { [weak self] plan, source in
                self?.startCheckout(plan: plan, source: source) ?? false
            },
            startTrial: { [weak self] source in
                await self?.startTrial(source: source)
            },
            checkAgain: { [weak self] checkoutID in
                await self?.finishCheckout(checkoutID: checkoutID)
            },
            signIn: { [weak self] source in
                self?.activeSource = source
                self?.pendingBillingSignIn = .paywallOpen
                self?.host?.initiateLogin(source: "billing_checkout")
            },
            openBillingPage: { [weak self] in
                guard let self else { return }
                NSWorkspace.shared.open(self.urlBuilder.accountBillingURL)
            },
            dismiss: { [weak self] in
                // A closed window stays closed: no run still in flight
                // may bring it back, and no paywall sign-in starts a trial.
                self?.handleWindowClosedByUser()
                self?.windowController.dismiss()
            }
        )
    }
}
