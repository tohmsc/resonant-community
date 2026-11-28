import SwiftUI

/// Compact Granola-style meeting detection toast allowing immediate one-click
/// note taking (Online Call or Room Mode) without blocking screen real estate.
struct MeetingDetectionToastView: View {
    @Bindable var state: MeetingCompanionState
    let onStartOnlineCall: () -> Void
    let onStartRoomMode: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsPalette.infoFill)
                        .frame(width: 28, height: 28)
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsPalette.infoText)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title ?? state.detectedAppName ?? "Meeting Detected")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(state.subtitle ?? "Ready to capture notes and transcript")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.05)))
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }

            HStack(spacing: 8) {
                Button(action: onStartOnlineCall) {
                    Label("Take Notes", systemImage: "record.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(action: onStartRoomMode) {
                    Label("In-Person", systemImage: "person.2")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Capture room microphone only without system audio")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassSurface(cornerRadius: 18, elevation: .floating)
    }
}
