import SwiftUI

/// Persistent Granola-style bottom Ask Meeting bar with one-click AI recipes,
/// grounded answer stream, clickable timestamp citations, and clipboard copy.
struct MeetingAskBarView: View {
    private static let quickRecipes: [MeetingAskRecipe] = [
        .whatDidIMiss,
        .summarizeKeyDecisions,
        .extractActionItems,
        .objectionsAndRisks,
    ]

    let chatHistory: [MeetingChatMessage]
    let isAsking: Bool
    let onSubmitQuestion: (String, MeetingAskRecipe?) -> Void
    let onSeekToTimestamp: (TimeInterval) -> Void
    let onClearHistory: () -> Void

    @State private var questionText = ""
    @State private var isHistoryExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !chatHistory.isEmpty && isHistoryExpanded {
                historyPanel
            }

            // One-click recipe chips
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 4) {
                    if !chatHistory.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                isHistoryExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: isHistoryExpanded ? "chevron.down" : "chevron.up")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(isHistoryExpanded ? "Hide Chat" : "Chat (\(chatHistory.count / 2))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(SettingsPalette.infoText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4.5)
                            .fixedSize(horizontal: true, vertical: false)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(SettingsPalette.accentFill)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(Self.quickRecipes) { recipe in
                        Button {
                            isHistoryExpanded = true
                            onSubmitQuestion(recipe.prompt, recipe)
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: recipe.iconName)
                                    .font(.system(size: 10, weight: .medium))
                                Text(recipe.title)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4.5)
                            .fixedSize(horizontal: true, vertical: false)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(SettingsPalette.mutedCardBackground)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isAsking)
                    }
                }
            }
            .scrollIndicators(.automatic)

            // Floating input bar
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)

                TextField("Ask anything about this meeting…", text: $questionText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit { submitTypedQuestion() }

                if isAsking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        submitTypedQuestion()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(
                                questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.secondary.opacity(0.35)
                                    : SettingsPalette.accent
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(SettingsPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.28), lineWidth: 1)
            )
            .shadow(color: SettingsPalette.subtleShadow, radius: 6, y: 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .top) {
            Divider().opacity(0.45)
        }
    }

    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Meeting Assistant")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.4)
                Spacer()
                Button("Clear", action: onClearHistory)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .buttonStyle(.plain)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(chatHistory) { msg in
                            messageRow(msg)
                                .id(msg.id)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 210)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SettingsPalette.cardBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(SettingsPalette.border.opacity(0.2), lineWidth: 0.75)
                )
                .onChange(of: chatHistory.count) { _, _ in
                    if let last = chatHistory.last?.id {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func messageRow(_ msg: MeetingChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(msg.role == .user ? "You" : "Assistant")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(msg.role == .user ? .secondary : SettingsPalette.infoText)
                Spacer()
                if msg.role == .assistant {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(msg.content, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy answer")
                }
            }

            if let attributed = try? AttributedString(markdown: msg.content) {
                Text(attributed)
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(msg.content)
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !msg.citations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(msg.citations.prefix(5)) { citation in
                            Button {
                                onSeekToTimestamp(citation.timestampSeconds)
                            } label: {
                                Text("[\(citation.formattedTimestamp)] \(citation.speakerLabel)")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(SettingsPalette.infoText)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(SettingsPalette.infoFill)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func submitTypedQuestion() {
        let trimmed = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }
        questionText = ""
        isHistoryExpanded = true
        onSubmitQuestion(trimmed, nil)
    }
}
