import SwiftUI

/// Collapsible in-companion live Q&A drawer allowing instant grounded queries
/// against the ongoing call transcript, human notes, and bookmarks.
struct MeetingLiveAskDrawer: View {
    let title: String
    let startedAt: Date
    let attendees: [String]
    let humanNotes: String
    let utterances: [MeetingUtterance]
    let bookmarks: [MeetingBookmark]

    @State private var questionText = ""
    @State private var messages: [MeetingChatMessage] = []

    private let quickRecipes: [MeetingAskRecipe] = [
        .whatDidIMiss,
        .summarizeKeyDecisions,
        .extractActionItems,
        .objectionsAndRisks,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickRecipes) { recipe in
                        Button {
                            runQuery(recipe.prompt, recipe: recipe)
                        } label: {
                            Label(recipe.title, systemImage: recipe.iconName)
                                .font(.system(size: 10.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(SettingsPalette.mutedCardBackground)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !messages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.role == .user ? message.content : "")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                if message.role == .assistant {
                                    Text(message.content)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !message.citations.isEmpty {
                                        HStack(spacing: 4) {
                                            ForEach(message.citations.prefix(4)) { citation in
                                                Text("[\(citation.formattedTimestamp)]")
                                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                                    .foregroundStyle(SettingsPalette.infoText)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Capsule(style: .continuous)
                                                            .fill(SettingsPalette.infoFill)
                                                    )
                                            }
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 150)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.03))
                )
            }

            HStack(spacing: 6) {
                TextField("Ask anything about what's been said...", text: $questionText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        let trimmed = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        runQuery(trimmed, recipe: nil)
                        questionText = ""
                    }

                Button {
                    let trimmed = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    runQuery(trimmed, recipe: nil)
                    questionText = ""
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary.opacity(0.4) : SettingsPalette.accent)
                }
                .buttonStyle(.plain)
                .disabled(questionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
    }

    private func runQuery(_ query: String, recipe: MeetingAskRecipe?) {
        let lines = MeetingTranscriptLine.parseLines(
            from: utterances,
            startedAt: startedAt
        )
        let context = LocalMeetingQAEngine.Context(
            title: title,
            startedAt: startedAt,
            durationSeconds: Date().timeIntervalSince(startedAt),
            attendees: attendees,
            humanNotes: humanNotes,
            enhancedNotes: nil,
            transcriptLines: lines,
            bookmarks: bookmarks
        )
        let result = LocalMeetingQAEngine.answer(
            question: query,
            recipe: recipe,
            context: context
        )
        messages.append(MeetingChatMessage(role: .user, content: recipe?.title ?? query))
        messages.append(MeetingChatMessage(
            role: .assistant,
            content: result.answer,
            citations: result.citations,
            recipeID: recipe?.rawValue
        ))
    }
}
