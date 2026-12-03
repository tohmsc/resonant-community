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

/// Interactive word-learning card rendered across the Top Notch, Bottom Pill,
/// and floating indicator popovers.
struct WordLearningPromptCardView: View {
    let prompt: WordLearningPrompt
    let countdown: WordLearningCountdown?
    let isHovered: Bool
    let style: WordLearningPromptPresentationStyle
    let onAction: (WordLearningPrompt.Action) -> Void
    let onHoverChange: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: rowSpacing) {
            leadingBadge

            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.title)
                    .font(.system(size: style.isPanelScale ? 14 : 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                    .truncationMode(.tail)

                subtitleView
            }
            .frame(
                minWidth: 0,
                maxWidth: style.expandsToFillWidth ? .infinity : nil,
                alignment: .leading
            )

            trailingControls
                .layoutPriority(1)
        }
        .padding(.bottom, contentSpacing + 2)
        .overlay(alignment: .bottom) {
            if prompt.feedback.isActive, let countdown {
                WordLearningCountdownBar(
                    countdown: countdown,
                    accentColor: accentColor,
                    isHovered: isHovered,
                    reduceMotion: reduceMotion
                )
            } else if !prompt.feedback.isActive {
                Capsule(style: .continuous)
                    .fill(accentColor.opacity(0.55))
                    .frame(height: 2)
                    .accessibilityHidden(true)
            }
        }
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
        .animation(.easeOut(duration: 0.16), value: prompt.feedback)
    }

    // MARK: - Subviews

    @ViewBuilder
    private var leadingBadge: some View {
        let size: CGFloat = style.isPanelScale ? 32 : 26
        let iconSize: CGFloat = style.isPanelScale ? 14 : 12
        ZStack {
            Circle()
                .fill(accentColor.opacity(0.18))
                .overlay {
                    Circle()
                        .strokeBorder(accentColor.opacity(0.30), lineWidth: 0.5)
                }
            Image(systemName: iconName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(accentColor)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var subtitleView: some View {
        if let pair = prompt.singlePair {
            HStack(spacing: 5) {
                Text(pair.spoken)
                    .font(.system(size: style.isPanelScale ? 12 : 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.52))
                    .strikethrough(prompt.isSuggestion, color: .white.opacity(0.35))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "arrow.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.40))
                    .accessibilityHidden(true)

                Text(pair.written)
                    .font(.system(size: style.isPanelScale ? 12 : 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.11))
                    )
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(pair.spoken) to \(pair.written)")
        } else if let detail = prompt.detailText {
            Text(detail)
                .font(.system(size: style.isPanelScale ? 12 : 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch prompt.feedback {
        case .active:
            switch prompt.kind {
            case .confirmSuggestion(let pair):
                HStack(spacing: 6) {
                    Button {
                        onAction(.confirm)
                    } label: {
                        Text("Learn")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.black.opacity(0.90))
                            .padding(.horizontal, 10)
                            .frame(height: buttonHeight)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.white.opacity(0.94))
                            )
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .clickableCursor()
                    .accessibilityLabel("Learn \(pair.written)")
                    .accessibilityHint("Applies \(pair.spoken) to \(pair.written) automatically")

                    Button {
                        onAction(.deny)
                    } label: {
                        Text("Don't learn")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.84))
                            .padding(.horizontal, 9)
                            .frame(height: buttonHeight)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.white.opacity(0.10))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            )
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .clickableCursor()
                    .accessibilityLabel("Don't learn \(pair.written)")
                    .accessibilityHint("Never ask again for \(pair.spoken)")
                }

            case .autoLearned(let pairs):
                HStack(spacing: 6) {
                    Button {
                        onAction(.undo)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(pairs.count > 1 ? "Undo all" : "Undo")
                        }
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.90))
                        .padding(.horizontal, 9)
                        .frame(height: buttonHeight)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.12))
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        )
                        .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .clickableCursor()
                    .accessibilityLabel(pairs.count > 1 ? "Undo all learned words" : "Undo learning \(pairs.first?.written ?? "word")")

                    Button {
                        onAction(.dismiss(reason: .userClosed))
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.58))
                            .frame(width: 22, height: 22)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(0.08))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .clickableCursor()
                    .accessibilityLabel("Dismiss")
                }
            }

        case .confirmed(let label):
            feedbackPill(
                icon: "checkmark",
                text: label,
                tint: Color(red: 0.24, green: 0.84, blue: 0.56)
            )

        case .undone(let label):
            feedbackPill(
                icon: "arrow.uturn.backward",
                text: label,
                tint: Color(red: 0.96, green: 0.66, blue: 0.24)
            )
        }
    }

    private func feedbackPill(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 10)
        .frame(height: buttonHeight)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.16))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: 0.5)
        )
        .fixedSize()
    }

    // MARK: - Styling metrics

    private var accentColor: Color {
        switch prompt.feedback {
        case .confirmed:
            return Color(red: 0.24, green: 0.84, blue: 0.56)
        case .undone:
            return Color(red: 0.96, green: 0.66, blue: 0.24)
        case .active:
            return prompt.isSuggestion
                ? Color(red: 0.36, green: 0.72, blue: 1.0)
                : Color(red: 0.24, green: 0.84, blue: 0.56)
        }
    }

    private var iconName: String {
        switch prompt.feedback {
        case .confirmed:
            return "checkmark.circle.fill"
        case .undone:
            return "arrow.uturn.backward.circle.fill"
        case .active:
            return prompt.isSuggestion ? "character.book.closed" : "checkmark.circle.fill"
        }
    }

    private var buttonHeight: CGFloat {
        style.isPanelScale ? 26 : 24
    }

    private var rowSpacing: CGFloat {
        style.isPanelScale ? 12 : 10
    }

    private var contentSpacing: CGFloat {
        style.isPanelScale ? 12 : 8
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
                leading: 6,
                bottom: 10,
                trailing: 6
            )
        case .notchPanel:
            return EdgeInsets(top: 16, leading: 18, bottom: 14, trailing: 18)
        case .bottomPill:
            return EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        case .floatingCard:
            return EdgeInsets(top: 10, leading: 13, bottom: 8, trailing: 13)
        }
    }
}

private struct WordLearningCountdownBar: View {
    let countdown: WordLearningCountdown
    let accentColor: Color
    let isHovered: Bool
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: countdown.isPaused || reduceMotion)) { context in
            let fraction = reduceMotion ? 1.0 : countdown.progress(at: context.date)
            GeometryReader { proxy in
                let trackWidth = max(0, proxy.size.width)
                let fillWidth = reduceMotion
                    ? trackWidth
                    : max(0, min(trackWidth, trackWidth * CGFloat(fraction)))
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(isHovered ? 0.16 : 0.10))
                    Capsule(style: .continuous)
                        .fill(accentColor.opacity(isHovered ? 0.90 : 0.70))
                        .frame(width: fillWidth)
                }
            }
            .frame(height: 2)
        }
        .accessibilityHidden(true)
    }
}
