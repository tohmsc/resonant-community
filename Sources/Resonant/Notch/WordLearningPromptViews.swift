import SwiftUI

enum WordLearningPromptPresentationStyle: Equatable {
    case notchMinimal(closedNotchHeight: CGFloat)
    case notchPanel
    case bottomPill
    case floatingCard

    var isPanelScale: Bool {
        self == .notchPanel
    }

    var expandsToFillWidth: Bool {
        switch self {
        case .notchMinimal, .notchPanel:
            return true
        case .bottomPill, .floatingCard:
            return false
        }
    }
}

/// The learning whisper on the surfaces that are not liquid glass: the Top
/// Notch, the Classic bottom pill and the floating popover. One monochrome
/// row, the same content as the glass whisper (`MemoryWhisper`): what was
/// heard, what is written from now on, and nothing to press unless there is
/// something to decide. A passive learn shows `Undo` only under the pointer.
struct WordLearningPromptCardView: View {
    let prompt: WordLearningPrompt
    /// Kept for the surfaces that pass it: the row shows no countdown.
    let countdown: WordLearningCountdown?
    let isHovered: Bool
    let style: WordLearningPromptPresentationStyle
    let onAction: (WordLearningPrompt.Action) -> Void
    let onHoverChange: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let whisper = prompt.whisper
        HStack(alignment: .center, spacing: rowSpacing) {
            message(whisper)
                .frame(
                    minWidth: 0,
                    maxWidth: style.expandsToFillWidth ? .infinity : nil,
                    alignment: .leading
                )

            trailingControls(whisper)
                .layoutPriority(1)
        }
        .frame(minHeight: buttonHeight)
        .padding(cardEdgeInsets)
        .frame(maxWidth: maxCardWidth, alignment: .leading)
        .overlay {
            AlwaysActiveHoverOverlay { hovered, _ in
                onHoverChange(hovered)
            }
        }
        .onDisappear {
            onHoverChange(false)
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.16), value: prompt.feedback)
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }

    // MARK: - Subviews

    @ViewBuilder
    private func message(_ whisper: MemoryWhisper) -> some View {
        HStack(spacing: 5) {
            if let symbol = whisper.symbol {
                Image(systemName: symbol)
                    .font(.system(size: textSize - 1, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(width: 13)
                    .accessibilityHidden(true)
            }
            if let lead = whisper.lead {
                Text(lead)
                    .font(.system(size: textSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "arrow.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.40))
                    .accessibilityHidden(true)
            }
            Text(whisper.text)
                .font(.system(size: textSize, weight: .semibold))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)
                .truncationMode(.tail)

            if let detail = trailingDetail(whisper) {
                Text(detail)
                    .font(.system(size: textSize - 1, weight: .medium))
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(prompt.accessibilityAnnouncement)
    }

    /// The words behind "Learned 3 words": the one case the row cannot say
    /// in a pair.
    private func trailingDetail(_ whisper: MemoryWhisper) -> String? {
        guard whisper.signal == .wordLearned, whisper.lead == nil,
              case .autoLearned(let pairs) = prompt.kind, pairs.count > 1 else {
            return nil
        }
        return prompt.detailText
    }

    @ViewBuilder
    private func trailingControls(_ whisper: MemoryWhisper) -> some View {
        if let status = whisper.status {
            Text(status)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .fixedSize()
        } else if !whisper.standingActions.isEmpty {
            HStack(spacing: 5) {
                ForEach(whisper.standingActions, id: \.self) { action in
                    actionButton(action, whisper: whisper, isPrimary: action == .keep)
                }
            }
        } else if !whisper.hoverActions.isEmpty {
            // Room is always held, so the row does not move when the pointer
            // arrives; the buttons themselves only exist under it.
            HStack(spacing: 5) {
                ForEach(whisper.hoverActions, id: \.self) { action in
                    actionButton(action, whisper: whisper, isPrimary: false)
                }
            }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
        }
    }

    private func actionButton(
        _ action: MemoryWhisper.Action,
        whisper: MemoryWhisper,
        isPrimary: Bool
    ) -> some View {
        Button {
            onAction(action.promptAction)
        } label: {
            Text(action.label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isPrimary ? Color.black.opacity(0.90) : Color.white.opacity(0.88))
                .padding(.horizontal, 9)
                .frame(height: buttonHeight)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(isPrimary ? 0.94 : 0.10))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(isPrimary ? 0 : 0.18), lineWidth: 0.5)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .clickableCursor()
        .accessibilityLabel(Self.accessibilityLabel(for: action, whisper: whisper))
    }

    static func accessibilityLabel(for action: MemoryWhisper.Action, whisper: MemoryWhisper) -> String {
        let subject = whisper.text.hasSuffix("?") ? String(whisper.text.dropLast()) : whisper.text
        switch action {
        case .undo: return "Undo"
        case .keep: return "Keep \(subject)"
        case .skip: return "Skip \(subject)"
        }
    }

    // MARK: - Styling metrics

    private var textSize: CGFloat {
        style.isPanelScale ? 13 : 12
    }

    private var buttonHeight: CGFloat {
        style.isPanelScale ? 24 : 21
    }

    private var rowSpacing: CGFloat {
        style.isPanelScale ? 13 : 8
    }

    private var maxCardWidth: CGFloat? {
        switch style {
        case .notchMinimal, .notchPanel:
            return .infinity
        case .bottomPill:
            return 472
        case .floatingCard:
            return 376
        }
    }

    private var cardEdgeInsets: EdgeInsets {
        switch style {
        case .notchMinimal(let closedNotchHeight):
            return EdgeInsets(
                top: closedNotchHeight + 8,
                leading: 8,
                bottom: 10,
                trailing: 6
            )
        case .notchPanel:
            return EdgeInsets(top: 16, leading: 18, bottom: 14, trailing: 18)
        case .bottomPill:
            return EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        case .floatingCard:
            return EdgeInsets(top: 8, leading: 13, bottom: 8, trailing: 8)
        }
    }
}
