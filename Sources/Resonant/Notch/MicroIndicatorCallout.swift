import AppKit
import Observation
import SwiftUI

// MARK: - What the callout says (pure, unit-tested)

/// The card that comes out of a floating micro indicator (Glass Orb, Caret
/// Dot, Bezel Slit, Left Margin Sliver, Corner Chamfer, Window Corner Pip):
/// the live words while you speak (Glass Orb), and any dictation error, so
/// neither appears at the notch, the pointer or inside the text field.
enum MicroIndicatorCalloutContent: Equatable {
    case live(String)
    case issue(message: String, subtype: NotchOverlayState.ErrorSubtype)
    case modelTransfer(IndicatorModelTransferState)

    static func resolve(
        state: NotchOverlayState,
        style: DictationIndicatorStyle,
        liveText: String?,
        modelTransfer: IndicatorModelTransferState? = nil
    ) -> MicroIndicatorCalloutContent? {
        guard style.usesFloatingMicroPanel else { return nil }
        switch state {
        case .error(let message, let subtype):
            return .issue(message: message, subtype: subtype)
        case .recording:
            // The tiny styles have no room to read from; the orb carries words.
            guard style == .glassOrb,
                  let text = liveText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return .live(text)
        case .idle:
            if let modelTransfer {
                return .modelTransfer(modelTransfer)
            }
            return nil
        case .processing, .done, .notice, .hotMic, .command:
            return nil
        }
    }

    var isInteractive: Bool {
        if case .issue = self { return true }
        return false
    }

    func isInteractive(for issue: NotchIssuePresentation?) -> Bool {
        switch self {
        case .issue:
            return issue?.actionLabel != nil
        case .live, .modelTransfer:
            return false
        }
    }
}

/// Where the callout goes when the passive mic warning is also up. The
/// warning keeps its place next to the indicator; the callout stacks beyond
/// it on the same side, so the two never overlap.
enum MicroIndicatorCalloutPlacement {
    static func anchor(indicator: CGRect, passiveMicCard: CGRect?) -> CGRect {
        guard let passiveMicCard, !passiveMicCard.isEmpty, !indicator.isEmpty else { return indicator }
        return indicator.union(passiveMicCard)
    }
}

// MARK: - Views

struct MicroIndicatorLiveCaptionView: View {
    let text: String
    static let maxTextWidth: CGFloat = 260

    var body: some View {
        let visible = BottomDictationPill.visibleLiveText(text, maxWidth: Self.maxTextWidth, maxLines: 2)
        Text(visible)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
            .multilineTextAlignment(.leading)
            .lineLimit(2)
            .truncationMode(.head)
            .frame(maxWidth: Self.maxTextWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(IndicatorCardBackground())
            .accessibilityLabel("Live transcript: \(text)")
    }
}

struct MicroIndicatorIssueView: View {
    let issue: NotchIssuePresentation
    var onAction: () -> Void = {}

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: issue.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(issue.tint)
                .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let detail = issue.detail {
                    Text(detail)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 240, alignment: .leading)
            if let action = issue.actionLabel {
                Button(action: onAction) {
                    Text(action)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.14))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .fixedSize(horizontal: true, vertical: true)
        .background(IndicatorCardBackground())
        .accessibilityElement(children: .combine)
    }
}

struct MicroIndicatorModelTransferView: View {
    let transfer: IndicatorModelTransferState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if transfer.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                }
                Text(transfer.statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let progress = transfer.progress {
                    Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.62))
                }
            }
            if let progress = transfer.progress {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.84))
                                .frame(width: max(3, geo.size.width * CGFloat(min(max(progress, 0), 1))))
                        }
                    }
                    .clipShape(Capsule(style: .continuous))
            }
            if let detail = transfer.detailText {
                Text(detail)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
        }
        .frame(minWidth: 200, maxWidth: 280, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            ZStack {
                DarkHudMaterialBackground(cornerRadius: 12)
                Color.black.opacity(0.38)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
        .accessibilityElement(children: .combine)
    }
}

private struct MicroIndicatorCalloutRootView: View {
    let content: MicroIndicatorCalloutContent
    let issue: NotchIssuePresentation?
    let shadowBleed: CGFloat
    let onAction: () -> Void

    var body: some View {
        Group {
            switch content {
            case .live(let text):
                MicroIndicatorLiveCaptionView(text: text)
            case .issue:
                if let issue {
                    MicroIndicatorIssueView(issue: issue, onAction: onAction)
                }
            case .modelTransfer(let transfer):
                MicroIndicatorModelTransferView(transfer: transfer)
            }
        }
        .environment(\.colorScheme, .dark)
        .padding(shadowBleed)
    }
}

// MARK: - Controller

/// Owns the callout panel for `MicroDictationIndicatorController`. The card
/// sits on the indicator's open side (`MicroMicDisplayPolicy.tooltipEdge`) and
/// grows out of it.
@MainActor
final class MicroIndicatorCalloutController {
    static let shadowBleed: CGFloat = 10

    private var panel: NonActivatingPillPanel?
    private var hostingView: FirstMouseHostingView<MicroIndicatorCalloutRootView>?
    private var current: MicroIndicatorCalloutContent?
    private var lastFrame: CGRect = .zero

    var panelForTesting: NSPanel? { panel }

    func sync(
        _ content: MicroIndicatorCalloutContent?,
        anchor: CGRect,
        edge: FloatingTooltipEdge,
        issue: NotchIssuePresentation?,
        onAction: @escaping () -> Void
    ) {
        guard let content, !anchor.isEmpty else {
            hide()
            return
        }
        if case .issue = content, issue == nil {
            hide()
            return
        }
        let root = MicroIndicatorCalloutRootView(
            content: content,
            issue: issue,
            shadowBleed: Self.shadowBleed,
            onAction: onAction
        )
        let panel = ensurePanel(root)
        hostingView?.rootView = root
        panel.ignoresMouseEvents = !content.isInteractive(for: issue)

        let fitted = hostingView?.fittingSize ?? .zero
        let panelSize = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        let cardSize = CGSize(
            width: max(0, panelSize.width - Self.shadowBleed * 2),
            height: max(0, panelSize.height - Self.shadowBleed * 2)
        )
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        let clampRect = (screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
        let origin = FloatingTooltipPlacement.cardOrigin(
            cardSize: cardSize,
            anchor: anchor,
            edge: edge,
            clampRect: clampRect
        )
        let frame = CGRect(
            x: origin.x - Self.shadowBleed,
            y: origin.y - Self.shadowBleed,
            width: panelSize.width,
            height: panelSize.height
        )
        hostingView?.frame = NSRect(origin: .zero, size: panelSize)

        let isNew = current == nil || !panel.isVisible
        let kindChanged: Bool = {
            switch (current, content) {
            case (.live, .live), (.issue, .issue), (.modelTransfer, .modelTransfer): return false
            default: return true
            }
        }()
        current = content
        if frame != lastFrame || !panel.isVisible {
            lastFrame = frame
            panel.setFrame(frame, display: true)
        }
        if isNew || kindChanged {
            emerge(panel, from: anchor)
        }
    }

    /// The card on screen (without its shadow margin), or nil.
    var visibleCardFrame: CGRect? {
        guard current != nil, let panel, panel.isVisible else { return nil }
        return lastFrame.insetBy(dx: Self.shadowBleed, dy: Self.shadowBleed)
    }

    func hide() {
        current = nil
        guard let panel, panel.isVisible else { return }
        panel.ignoresMouseEvents = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor [weak self, weak panel] in
                guard let self, self.current == nil else { return }
                panel?.orderOut(nil)
            }
        })
    }

    func teardown() {
        current = nil
        panel?.close()
        panel = nil
        hostingView = nil
    }

    /// Comes out of the indicator: starts a few points toward it, fully
    /// transparent, and settles into place. Reduce Motion just shows it.
    private func emerge(_ panel: NSPanel, from anchor: CGRect) {
        let target = panel.frame
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: IndicatorOverlayWindowSupport.calloutWindowLevel
            )
            return
        }
        let dx = anchor.midX - target.midX
        let dy = anchor.midY - target.midY
        let length = max(1, hypot(dx, dy))
        let travel: CGFloat = 8
        let start = target.offsetBy(dx: dx / length * travel, dy: dy / length * travel)
        panel.alphaValue = 0
        panel.setFrame(start, display: false)
        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.calloutWindowLevel
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
    }

    private func ensurePanel(_ root: MicroIndicatorCalloutRootView) -> NonActivatingPillPanel {
        if let panel { return panel }
        let host = FirstMouseHostingView(rootView: root)
        host.sizingOptions = []
        let panel = NonActivatingPillPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.calloutWindowLevel
        )
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.tabbingMode = .disallowed
        panel.contentView = host
        self.panel = panel
        self.hostingView = host
        return panel
    }
}
