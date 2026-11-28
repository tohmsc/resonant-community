import SwiftUI

enum MeetingCreationMode: String, Identifiable {
    case instantRecording
    case notesOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .instantRecording: return "Start Meeting Recording"
        case .notesOnly: return "New Notes-Only Meeting"
        }
    }

    var message: String {
        switch self {
        case .instantRecording:
            return "Captures your microphone & call audio and opens the live companion notepad."
        case .notesOnly:
            return "Creates a standalone meeting note where you can jot thoughts or record later."
        }
    }

    var confirmTitle: String {
        switch self {
        case .instantRecording: return "Start Recording"
        case .notesOnly: return "Create Note"
        }
    }

    var systemImage: String {
        switch self {
        case .instantRecording: return "record.circle"
        case .notesOnly: return "square.and.pencil"
        }
    }
}

struct MeetingCreationSheet: View {
    let mode: MeetingCreationMode
    let templates: [MeetingTemplate]
    let defaultTemplateID: String
    let onConfirm: (_ title: String?, _ captureMode: MeetingCaptureMode?, _ templateID: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var isRoomMode = false
    @State private var selectedTemplateID: String

    init(
        mode: MeetingCreationMode,
        templates: [MeetingTemplate],
        defaultTemplateID: String,
        onConfirm: @escaping (_ title: String?, _ captureMode: MeetingCaptureMode?, _ templateID: String) -> Void
    ) {
        self.mode = mode
        self.templates = templates
        self.defaultTemplateID = defaultTemplateID
        self.onConfirm = onConfirm
        self._selectedTemplateID = State(initialValue: defaultTemplateID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: mode.systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)
                    .frame(width: 32, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(SettingsPalette.accentFill)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.title)
                        .font(.system(size: 17, weight: .semibold))
                    Text(mode.message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Title")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Optional meeting title", text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            if mode == .instantRecording {
                Toggle(isOn: $isRoomMode) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("In-person room mode")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Capture room microphone only without tapping system output audio.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Text("Template")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Template", selection: $selectedTemplateID) {
                    ForEach(templates) { template in
                        Text(template.name).tag(template.id)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(mode.confirmTitle) {
                    let resolvedCaptureMode: MeetingCaptureMode? = (mode == .instantRecording && isRoomMode) ? .room : nil
                    onConfirm(title, resolvedCaptureMode, selectedTemplateID)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

struct MeetingActiveFeedBanner: View {
    let manager: MeetingRecorderManager
    let onTogglePause: () -> Void
    let onAddBookmark: () -> Void
    let onOpenCompanion: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(manager.isPaused ? Color.orange : Color.red)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(manager.activeSession?.suggestedTitle ?? "Recording live")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text("\(manager.isPaused ? "Paused" : "Live") · \(formattedElapsed(manager.displayedElapsedSeconds)) · \(manager.liveUtterances.count) segments")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            MeetingWaveformBars(
                meter: manager.liveAudioMeter,
                maxBarHeight: 12,
                barWidth: 2,
                barSpacing: 1.5,
                tint: manager.isPaused ? .orange : SettingsPalette.semanticGreen
            )

            Button(action: onTogglePause) {
                Image(systemName: manager.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10.5))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(action: onAddBookmark) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 10.5))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button("Notes", action: onOpenCompanion)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill((manager.isPaused ? Color.orange : SettingsPalette.semanticGreen).opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke((manager.isPaused ? Color.orange : SettingsPalette.semanticGreen).opacity(0.24), lineWidth: 0.75)
        )
    }

    private func formattedElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct MeetingFeedListRow: View {
    let item: MeetingTimelineItem
    let isSelected: Bool
    var folder: MeetingFolder? = nil
    var templateName: String? = nil
    var searchMatch: MeetingSearchIndex.SearchMatch? = nil
    var isAutoRecordArmed: Bool = false
    let onSelect: () -> Void
    let onRecord: () -> Void
    let onTogglePin: (() -> Void)?

    @State private var isHovered = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 8) {
                    statusLeadingIndicator

                    Text(item.displayTitle)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if let meeting = item.meeting, meeting.pinned {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(SettingsPalette.semanticAmber)
                    }

                    if item.canStartRecording && isHovered {
                        Button(action: onRecord) {
                            Image(systemName: "record.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Start Recording")
                    } else {
                        Text(Self.timeFormatter.string(from: item.startedAt))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }

                HStack(spacing: 6) {
                    if let folder {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(Color(hexString: folder.colorHex) ?? SettingsPalette.infoText)
                                .frame(width: 6, height: 6)
                            Text(folder.name)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !item.durationText.isEmpty {
                        Text(item.durationText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }

                    if let meeting = item.meeting {
                        let actionCount = meeting.actionItems.count
                        if actionCount > 0 {
                            Text("· \(actionCount) \(actionCount == 1 ? "task" : "tasks")")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        } else if let templateName {
                            Text("· \(templateName)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    } else if isAutoRecordArmed {
                        Label("Auto", systemImage: "bolt.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.red)
                    }

                    Spacer(minLength: 0)
                }

                if let snippet = searchMatch?.snippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.top, 1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? SettingsPalette.accentFill : (isHovered ? SettingsPalette.mutedCardBackground : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? SettingsPalette.accentBorder : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            if let onTogglePin {
                Button(item.meeting?.pinned == true ? "Unpin Meeting" : "Pin Meeting") {
                    onTogglePin()
                }
            }
        }
    }

    @ViewBuilder
    private var statusLeadingIndicator: some View {
        if let provider = MeetingProvider.from(url: item.conferencingURL) ?? MeetingProvider.from(appName: item.detectedAppName) {
            MeetingProviderBadge(provider: provider, size: 22)
        } else if item.meeting != nil {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(SettingsPalette.mutedCardBackground)
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: item.meeting?.wordCount == 0 ? "square.and.pencil" : "doc.text")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                )
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(SettingsPalette.infoFill)
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: "calendar")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.infoText)
                )
        }
    }
}

// MARK: - Shared UI Helpers

enum MeetingProvider: String {
    case zoom, googleMeet, teams, webex, protonMeet

    var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .googleMeet: "Google Meet"
        case .teams: "Microsoft Teams"
        case .webex: "Webex"
        case .protonMeet: "Proton Meet"
        }
    }

    var tint: Color {
        switch self {
        case .zoom: Color(red: 0.18, green: 0.47, blue: 0.95)
        case .googleMeet: Color(red: 0.13, green: 0.60, blue: 0.38)
        case .teams: Color(red: 0.22, green: 0.45, blue: 0.82)
        case .webex: Color(red: 0.0, green: 0.53, blue: 0.62)
        case .protonMeet: Color(red: 0.24, green: 0.55, blue: 0.85)
        }
    }

    var faviconURL: URL? {
        let domain: String
        switch self {
        case .zoom: domain = "zoom.us"
        case .googleMeet: domain = "meet.google.com"
        case .teams: domain = "teams.microsoft.com"
        case .webex: domain = "webex.com"
        case .protonMeet: domain = "proton.me"
        }
        return URL(string: "https://www.google.com/s2/favicons?domain=\(domain)&sz=128")
    }

    static func from(url: String?) -> MeetingProvider? {
        guard let url = url?.lowercased() else { return nil }
        if url.contains("meet.google.com") { return .googleMeet }
        if url.contains("zoom.us") { return .zoom }
        if url.contains("teams.microsoft.com") || url.contains("teams.live.com") { return .teams }
        if url.contains("webex.com") { return .webex }
        if url.contains("meet.proton.me") { return .protonMeet }
        return nil
    }

    static func from(appName: String?) -> MeetingProvider? {
        guard let name = appName?.lowercased() else { return nil }
        if name.contains("zoom") { return .zoom }
        if name.contains("meet") && name.contains("google") { return .googleMeet }
        if name.contains("teams") { return .teams }
        if name.contains("webex") { return .webex }
        if name.contains("proton") { return .protonMeet }
        return nil
    }
}

struct MeetingProviderBadge: View {
    let provider: MeetingProvider
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(provider.tint.opacity(0.14))
            Image(systemName: "video.fill")
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(provider.tint)
        }
        .frame(width: size, height: size)
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .stroke(provider.tint.opacity(0.22), lineWidth: 0.5)
        )
    }
}

struct MeetingFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth && x > 0 {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            totalWidth = max(totalWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: totalWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.minX + maxWidth && x > bounds.minX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct MeetingAttendeeChip: View {
    let name: String
    var isOrganizer: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(SettingsPalette.accentFill)
                .frame(width: 20, height: 20)
                .overlay(
                    Text(String(name.prefix(1)).uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(SettingsPalette.infoText)
                )
            Text(name)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            if isOrganizer {
                Text("Host")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(SettingsPalette.accentFill))
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(SettingsPalette.mutedCardBackground))
    }
}

private extension Color {
    init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}
