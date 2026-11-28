import AppKit
import Defaults
import Foundation
import SwiftUI

extension Defaults.Keys {
    static let enjoymentPromptLastShownAt = Key<Date?>(
        "enjoymentPromptLastShownAt",
        default: nil,
        suite: AppDefaults.suite
    )
    static let enjoymentPromptDismissedCount = Key<Int>(
        "enjoymentPromptDismissedCount",
        default: 0,
        suite: AppDefaults.suite
    )
    static let enjoymentPromptCompletedAt = Key<Date?>(
        "enjoymentPromptCompletedAt",
        default: nil,
        suite: AppDefaults.suite
    )
    static let enjoymentPromptDeclinedAt = Key<Date?>(
        "enjoymentPromptDeclinedAt",
        default: nil,
        suite: AppDefaults.suite
    )
}

/// Captures whether the user is enjoying Resonant after they've spent enough
/// time in the app, then routes "yes" answers toward the Pro upsell and "not
/// really" answers toward categorized feedback. Skipped entirely for active
/// subscribers.
@MainActor
final class EnjoymentPromptWindowController {

    /// Re-show window if at least this many days passed since last presentation.
    static let cooldownDays: Int = 30
    /// After three "Maybe later" dismissals we stop pestering.
    static let maxDismissals: Int = 3
    /// Need this many completed dictations before the prompt is allowed to fire.
    static let dictationThreshold: Int = 5
    /// Need this many days since first launch (lets day-1 users settle in).
    static let installAgeDaysThreshold: Int = 2

    private var window: NSWindow?

    func shouldPresent(now: Date = Date(), appState: AppState) -> Bool {
        // Resonant is free, offline, and open source — never interrupt users with a Pro upsell.
        return false
    }

    func present(appState: AppState, source: String) {
        Defaults[.enjoymentPromptLastShownAt] = Date()
        appState.analyticsManager.capture("enjoyment_prompt_shown", properties: [
            "source": source,
            "total_dictations": appState.statsTracker.totalDictations
        ])

        if let window {
            window.contentView = makeHostingView(appState: appState)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 340),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Enjoying Resonant?"
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = makeHostingView(appState: appState)

        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func dismiss() {
        window?.close()
    }

    private func makeHostingView(appState: AppState) -> NSHostingView<AnyView> {
        let host = NSHostingView(
            rootView: AnyView(
                EnjoymentPromptView(
                    onDismiss: { [weak self] in self?.dismiss() }
                )
                .environment(appState)
                .tint(SettingsPalette.accent)
            )
        )
        host.sizingOptions = []
        return host
    }

    private func installAgeDays(now: Date) -> Int? {
        guard let installDateString = Defaults[.analyticsInstallDate] else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let installDate = formatter.date(from: installDateString) else { return nil }
        return max(0, Int(floor(now.timeIntervalSince(installDate) / 86_400)))
    }
}

private struct EnjoymentPromptView: View {

    enum Stage {
        case ask
        case enjoying
        case notEnjoying
    }

    @Environment(AppState.self) private var appState
    @State private var stage: Stage = .ask
    @State private var feedbackReason: FeedbackReason = .accuracy

    let onDismiss: () -> Void

    private let accent = SettingsPalette.semanticBlue

    var body: some View {
        VStack(spacing: 0) {
            switch stage {
            case .ask:
                askPage
            case .enjoying:
                upgradePage
            case .notEnjoying:
                feedbackPage
            }
        }
        .padding(28)
        .frame(width: 440, height: 340)
        .background {
            ZStack {
                VibrancyBackground()
                SettingsPalette.windowBackground.opacity(0.65)
            }
            .ignoresSafeArea()
        }
    }

    // MARK: - Stages

    private var askPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(accent)
                Text("Are you enjoying Resonant?")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("You've recorded \(appState.statsTracker.totalDictations.formatted()) dictations. We'd love to know how it's going.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button {
                    appState.analyticsManager.capture("enjoyment_prompt_answer", properties: [
                        "answer": "not_really"
                    ])
                    Defaults[.enjoymentPromptDeclinedAt] = Date()
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        stage = .notEnjoying
                    }
                } label: {
                    Text("Not really")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    appState.analyticsManager.capture("enjoyment_prompt_answer", properties: [
                        "answer": "yes"
                    ])
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        stage = .enjoying
                    }
                } label: {
                    Text("Yes!")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var upgradePage: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Resonant Pro")
                        .font(.system(size: 22, weight: .semibold, design: .rounded))
                }
                Text("Unlock everything that makes Resonant feel magical.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                proPerk(icon: "wand.and.rays", title: "Cloud cleanup, transforms, and journal summaries")
                proPerk(icon: "person.2.wave.2.fill", title: "Meeting summaries with TL;DR and action items")
                proPerk(icon: "sparkles", title: "Pro transcription models for higher-accuracy meetings")
                proPerk(icon: "arrow.up.forward.app.fill", title: "Meeting webhooks for Slack, Notion, and your own tools")
            }

            Spacer(minLength: 0)

            Button {
                appState.analyticsManager.capture("enjoyment_prompt_share_started")
                NSWorkspace.shared.open(shareMailURL)
                onDismiss()
            } label: {
                Label("Share Resonant with a friend", systemImage: "square.and.arrow.up")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    Defaults[.enjoymentPromptDismissedCount] += 1
                    appState.analyticsManager.capture("enjoyment_prompt_upgrade_response", properties: [
                        "response": "maybe_later",
                        "dismissed_count": Defaults[.enjoymentPromptDismissedCount]
                    ])
                    onDismiss()
                } label: {
                    Text("Maybe later")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    Defaults[.enjoymentPromptCompletedAt] = Date()
                    appState.analyticsManager.capture("enjoyment_prompt_upgrade_response", properties: [
                        "response": "open_checkout"
                    ])
                    appState.presentBillingCheckout(source: .enjoymentPrompt)
                    onDismiss()
                } label: {
                    Text(appState.subscriptionAccess.snapshot.billingPaywall.primaryActionLabel)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var feedbackPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "envelope")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(accent)
                Text("Thanks for the honesty.")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("We read every reply. Tell us what's not working and we'll dig in.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("What should improve first?")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Reason", selection: $feedbackReason) {
                    ForEach(FeedbackReason.allCases) { reason in
                        Text(reason.label).tag(reason)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button {
                    Defaults[.enjoymentPromptDismissedCount] += 1
                    appState.analyticsManager.capture("enjoyment_prompt_feedback_response", properties: [
                        "response": "not_now",
                        "reason": feedbackReason.rawValue
                    ])
                    onDismiss()
                } label: {
                    Text("Not now")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    appState.analyticsManager.capture("enjoyment_prompt_feedback_response", properties: [
                        "response": "send_feedback",
                        "reason": feedbackReason.rawValue
                    ])
                    NSWorkspace.shared.open(feedbackMailURL(reason: feedbackReason))
                    onDismiss()
                } label: {
                    Text("Send feedback")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func proPerk(icon: String, title: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 18, height: 18)
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var shareMailURL: URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Try Resonant for Mac dictation"),
            URLQueryItem(
                name: "body",
                value: "I've been using Resonant for private voice dictation on Mac. You can try it here:\n\nhttps://www.onresonant.com"
            )
        ]
        return components.url ?? URL(string: "https://www.onresonant.com")!
    }

    private func feedbackMailURL(reason: FeedbackReason) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "team@onresonant.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Resonant feedback: \(reason.label)"),
            URLQueryItem(name: "body", value: "What should improve first: \(reason.label)\n\n")
        ]
        return components.url ?? URL(string: "mailto:team@onresonant.com")!
    }
}

private extension Int {
    func formatted() -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: self)) ?? "\(self)"
    }
}

private enum FeedbackReason: String, CaseIterable, Identifiable {
    case accuracy
    case speed
    case setup
    case price
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .accuracy: "Accuracy"
        case .speed: "Speed"
        case .setup: "Setup"
        case .price: "Price"
        case .other: "Other"
        }
    }
}
