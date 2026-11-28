import SwiftUI

/// Isolated 12-bar audio waveform indicator observing `MeetingLiveAudioMeter` directly
/// so meter updates never force SwiftUI to diff note editors or transcript scroll views.
struct MeetingWaveformBars: View {
    let meter: MeetingLiveAudioMeter
    var maxBarHeight: CGFloat = 14
    var barWidth: CGFloat = 2
    var barSpacing: CGFloat = 1.5
    var tint: Color = SettingsPalette.semanticGreen

    var body: some View {
        HStack(spacing: barSpacing) {
            ForEach(Array(meter.barLevels.enumerated()), id: \.offset) { _, level in
                let activeHeight = meter.isPaused
                    ? 2.5
                    : max(2.5, CGFloat(level) * maxBarHeight)
                RoundedRectangle(cornerRadius: barWidth / 2, style: .continuous)
                    .fill(meter.isPaused ? Color.secondary.opacity(0.45) : tint.opacity(0.45 + 0.55 * Double(level)))
                    .frame(width: barWidth, height: activeHeight)
                    .animation(.easeOut(duration: 0.12), value: level)
            }
        }
        .frame(height: maxBarHeight)
    }
}

/// Compact floating pill shown along the edge of the screen during an active meeting
/// when the user collapses the full note-taking companion panel.
struct MeetingLiveAudioPill: View {
    @Bindable var state: MeetingCompanionState
    let meter: MeetingLiveAudioMeter
    let elapsedSeconds: TimeInterval
    let isPaused: Bool
    let onExpand: () -> Void
    let onTogglePause: () -> Void
    let onAddBookmark: () -> Void

    @State private var isHovered = false
    @State private var pulseScale: CGFloat = 1.0

    private var isLiveRecording: Bool {
        state.phase == .recording || state.phase == .starting
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onExpand) {
                HStack(spacing: 7) {
                    statusDot

                    if isLiveRecording {
                        MeetingWaveformBars(
                            meter: meter,
                            maxBarHeight: 13,
                            barWidth: 2,
                            barSpacing: 1.5,
                            tint: isPaused ? .orange : SettingsPalette.semanticGreen
                        )

                        Text(formattedElapsed)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(isPaused ? .secondary : .primary)
                            .fixedSize()
                    } else {
                        Text(compactLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isLiveRecording && isHovered {
                HStack(spacing: 4) {
                    Button(action: onTogglePause) {
                        Image(systemName: isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isPaused ? SettingsPalette.semanticAmber : .secondary)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .help(isPaused ? "Resume recording" : "Pause recording")

                    Button(action: onAddBookmark) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .help("Bookmark moment")
                }
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .padding(.horizontal, isLiveRecording ? 11 : 10)
        .frame(height: 36)
        .glassPill(elevation: .raised)
        .contentShape(Capsule(style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
        .help("Open meeting notes (\(formattedElapsed))")
        .accessibilityLabel("Meeting recording \(formattedElapsed)")
    }

    @ViewBuilder
    private var statusDot: some View {
        if isLiveRecording && !isPaused {
            ZStack {
                Circle()
                    .fill(Color.red.opacity(0.24))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulseScale)
                    .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: pulseScale)
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
            }
            .onAppear { pulseScale = 1.3 }
            .onDisappear { pulseScale = 1.0 }
        } else {
            Circle()
                .fill(isPaused ? Color.orange : phaseTint)
                .frame(width: 7, height: 7)
        }
    }

    private var formattedElapsed: String {
        let total = max(0, Int(elapsedSeconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private var compactLabel: String {
        switch state.phase {
        case .processing: return "Enhancing"
        case .saved: return "Saved"
        case .error: return "Error"
        case .detecting: return "Meeting"
        default: return "Notes"
        }
    }

    private var phaseTint: Color {
        switch state.phase {
        case .detecting: return SettingsPalette.semanticBlue
        case .processing: return .orange
        case .saved: return SettingsPalette.semanticGreen
        case .error: return SettingsPalette.semanticRed
        default: return .secondary
        }
    }
}
