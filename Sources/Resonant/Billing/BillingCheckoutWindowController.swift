import AppKit
import SwiftUI

@MainActor
final class BillingCheckoutWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var actions: BillingCheckoutWindowActions?
    /// Called when the user closes the window (close button, Cmd-W); not
    /// for `dismiss()`, whose caller already knows.
    var onClose: (@MainActor () -> Void)?

    override init() {
        super.init()
    }

    /// The window on screen, if any.
    var presentedWindow: NSWindow? { window }

    func present(model: BillingCheckoutViewModel, actions: BillingCheckoutWindowActions) {
        self.actions = actions
        show(model: model)
    }

    func showBrowserOpened(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showOffer(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showSyncing(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showSuccess(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func showPending(model: BillingCheckoutViewModel) {
        show(model: model)
    }

    func dismiss() {
        guard let window else { return }
        // Closed by the app: detach first so it never reports as a user close.
        window.delegate = nil
        self.window = nil
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, (notification.object as? NSWindow) === window else { return }
        window.delegate = nil
        self.window = nil
        onClose?()
    }

    var isPresented: Bool {
        window?.isVisible == true
    }

    private func show(model: BillingCheckoutViewModel) {
        guard let actions else { return }

        if let window {
            window.contentView = makeHostingView(model: model, actions: actions)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Resonant Pro"
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = makeHostingView(model: model, actions: actions)
        window.delegate = self

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeHostingView(
        model: BillingCheckoutViewModel,
        actions: BillingCheckoutWindowActions
    ) -> NSHostingView<AnyView> {
        let host = NSHostingView(
            rootView: AnyView(
                BillingCheckoutView(
                    model: model,
                    actions: actions
                )
                .tint(SettingsPalette.accent)
            )
        )
        host.sizingOptions = []
        return host
    }
}

private struct BillingCheckoutView: View {
    let model: BillingCheckoutViewModel
    let actions: BillingCheckoutWindowActions

    @State private var selectedPlan: BillingCheckoutPlan = .yearly
    @State private var errorMessage: String?
    @State private var isOpeningCheckout = false

    private var isLoggedIn: Bool { model.isLoggedIn }
    private var paywall: BillingPaywallPresentation { model.paywall }

    var body: some View {
        VStack(spacing: 0) {
            switch model.mode {
            case .offer(let source):
                offerView(source: source)
            case .browserOpened:
                statusView(
                    icon: "safari",
                    title: "Checkout opened",
                    message: "Finish secure checkout in your browser. Resonant will unlock Pro as soon as Polar confirms the subscription.",
                    isWorking: false,
                    primaryLabel: "Open billing page",
                    primaryAction: actions.openBillingPage
                )
            case .activatingTrial:
                statusView(
                    icon: "sparkles",
                    title: "Starting your Pro trial",
                    message: "Hang tight while Resonant switches your account to Pro.",
                    isWorking: true
                )
            case .syncing:
                statusView(
                    icon: "arrow.triangle.2.circlepath",
                    title: "Finishing setup",
                    message: "Checking your subscription and unlocking Pro in Resonant.",
                    isWorking: true
                )
            case .success:
                successView
            case .pending(let checkoutID):
                statusView(
                    icon: "clock",
                    title: "Still waiting on Polar",
                    message: "Payment may still be processing. You can check again now or use Restore access from the Pro tab.",
                    isWorking: false,
                    primaryLabel: "Check again",
                    primaryAction: {
                        Task { await actions.checkAgain(checkoutID) }
                    }
                )
            }
        }
        .frame(width: 460, height: 520)
        .background(SettingsPalette.warmBackdrop)
    }

    private func offerView(source: BillingPaywallSource) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            if isLoggedIn {
                if paywall.showsPlanPicker {
                    planPicker
                }
                benefits

                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    performPrimaryAction(source: source)
                } label: {
                    HStack(spacing: 8) {
                        if isOpeningCheckout {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(paywall.primaryActionLabel)
                            .font(.system(size: 13, weight: .semibold))
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ResonantBrand.greenFill)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isOpeningCheckout)

                Text(paywall.footerMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                signInRequired(source: source)
            }

            Spacer(minLength: 0)
        }
        .padding(26)
    }

    private func performPrimaryAction(source: BillingPaywallSource) {
        errorMessage = nil
        isOpeningCheckout = true

        switch paywall.primaryAction {
        case .startTrial:
            Task { @MainActor in
                await actions.startTrial(source)
                isOpeningCheckout = false
            }
        case .checkout:
            let didOpen = actions.startCheckout(selectedPlan, source)
            if !didOpen {
                errorMessage = "Could not open checkout. Try again or open billing from the account page."
            }
            isOpeningCheckout = false
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(SettingsPalette.infoFill))

                Text("Resonant Pro")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
            }

            Text(paywall.headerMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var planPicker: some View {
        VStack(spacing: 10) {
            ForEach(BillingCheckoutPlan.allCases) { plan in
                planButton(for: plan)
            }
        }
    }

    private func planButton(for plan: BillingCheckoutPlan) -> some View {
        let isSelected = selectedPlan == plan
        return Button {
            selectedPlan = plan
        } label: {
            planRow(for: plan, isSelected: isSelected)
                .padding(12)
                .background(planBackground(isSelected: isSelected))
                .overlay(planBorder(isSelected: isSelected))
        }
        .buttonStyle(.plain)
    }

    private func planRow(for plan: BillingCheckoutPlan, isSelected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isSelected ? ResonantBrand.green : Color(nsColor: .tertiaryLabelColor))

            planDescription(for: plan)

            Spacer()

            Text(plan.priceText)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
        }
    }

    private func planDescription(for plan: BillingCheckoutPlan) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(plan.title)
                    .font(.system(size: 13, weight: .semibold))
                planBadge(plan.badgeText)
            }

            Text(plan.detailText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func planBadge(_ badge: String?) -> some View {
        if let badge {
            Text(badge)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(ResonantBrand.amberDark)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(ResonantBrand.amber.opacity(0.12)))
        }
    }

    private func planBackground(isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isSelected ? SettingsPalette.infoFill.opacity(0.55) : SettingsPalette.mutedCardBackground.opacity(0.55))
    }

    private func planBorder(isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .stroke(isSelected ? SettingsPalette.infoBorder : SettingsPalette.border.opacity(0.18), lineWidth: 1)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 9) {
            benefit("envelope.fill", "Unlimited polished emails")
            benefit("arrow.triangle.2.circlepath", "Unlimited selection transforms")
            benefit("person.2.wave.2.fill", "Meeting summaries and action items")
            benefit("wand.and.rays", "Cloud cleanup without daily caps")
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsPalette.cardGradient)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.24), lineWidth: 1)
        )
    }

    private func benefit(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ResonantBrand.green)
                .frame(width: 18)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
    }

    private func signInRequired(source: BillingPaywallSource) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign in before checkout so Polar can attach Pro to your Resonant account.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                actions.signIn(source)
            } label: {
                Text("Sign in to continue")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ResonantBrand.greenFill)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsPalette.cardGradient)
        )
    }

    private func statusView(
        icon: String,
        title: String,
        message: String,
        isWorking: Bool,
        primaryLabel: String? = nil,
        primaryAction: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 18) {
            Spacer()

            ZStack {
                Circle()
                    .fill(SettingsPalette.infoFill)
                    .frame(width: 64, height: 64)
                if isWorking {
                    ProgressView()
                        .controlSize(.regular)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(SettingsPalette.infoText)
                }
            }

            VStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let primaryLabel, let primaryAction {
                Button(action: primaryAction) {
                    Text(primaryLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 220)
                        .padding(.vertical, 11)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(ResonantBrand.greenFill)
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }

            Spacer()
        }
        .padding(30)
    }

    private var successView: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 4)

            ZStack {
                Circle()
                    .fill(ResonantBrand.green.opacity(0.14))
                    .frame(width: 78, height: 78)
                Circle()
                    .stroke(ResonantBrand.green.opacity(0.22), lineWidth: 1)
                    .frame(width: 96, height: 96)
                Image(systemName: "sparkles")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(ResonantBrand.green)
            }

            VStack(spacing: 8) {
                Text(successTitle)
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Text(successMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                successBenefit("envelope.fill", "Polished email formatting")
                successBenefit("wand.and.stars", "Clean rewrites from rough thoughts")
                successBenefit("person.2.wave.2.fill", "Meeting summaries and action items")
                successBenefit("arrow.triangle.2.circlepath", "Selection transforms without daily caps")
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(SettingsPalette.cardGradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.24), lineWidth: 1)
            )

            Button(action: actions.dismiss) {
                Text("Start using Pro")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 220)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ResonantBrand.greenFill)
                    )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .padding(30)
    }

    private var successTitle: String {
        model.success.title
    }

    private var successMessage: String {
        model.success.message
    }

    private func successBenefit(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ResonantBrand.green)
                .frame(width: 20)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
    }
}
