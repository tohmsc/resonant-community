import SwiftUI

/// Explanatory modal surfacing Resonant's local meeting recording workflow.
struct MeetingHowItWorksModal: View {
    @Binding var isPresented: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }

            VStack(spacing: 0) {
                header

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        stepBlock(
                            number: "1",
                            title: "Jot rough notes & record",
                            body: "Start from any calendar meeting or ad-hoc call. Jot quick bullets while Resonant captures both your microphone and system audio quietly in the background."
                        )
                        stepBlock(
                            number: "2",
                            title: "Your notes guide the AI summary",
                            body: "As soon as the call finishes, Resonant expands your shorthand lines with timestamped evidence from the transcript — 100% locally on your Mac by default."
                        )
                        stepBlock(
                            number: "3",
                            title: "Search, ask, and share cleanly",
                            body: "Ask follow-up questions with timestamped citations, rename speakers inline, check off action items, or copy formatted notes for Slack, Notion, or Docs."
                        )
                    }
                    .padding(24)
                }

                Divider().opacity(0.4)

                HStack {
                    Spacer()
                    Button("Got it") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .controlSize(.large)
                }
                .padding(16)
            }
            .frame(width: 460)
            .frame(maxHeight: 520)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(SettingsPalette.cardBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.3), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 30, x: 0, y: 16)
        }
    }

    private var header: some View {
        HStack {
            Text("How Meeting Notes Work")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(SettingsPalette.mutedCardBackground))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func stepBlock(number: String, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(SettingsPalette.infoText)
                .frame(width: 22, height: 22)
                .background(Circle().fill(SettingsPalette.accentFill))

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                Text(body)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func dismiss() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            isPresented = false
        }
    }
}
