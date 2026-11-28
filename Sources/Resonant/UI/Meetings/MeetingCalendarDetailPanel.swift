import SwiftUI

/// Detail panel for scheduled, live-on-calendar, or past unrecorded calendar events.
/// Supports pre-meeting prep notes (Granola prep continuity), instant recording,
/// active call rebinding, auto-record arming, and audio import.
struct MeetingCalendarDetailPanel: View {
    let item: MeetingTimelineItem
    var isAutoRecordArmed: Bool = false
    @Binding var notesDraft: String
    let onRecord: () -> Void
    let onRebind: () -> Void
    let onImportAudio: () -> Void
    let onAddManualNotes: () -> Void
    let onToggleIgnored: () -> Void
    var onToggleAutoRecord: () -> Void = {}
    let onHide: () -> Void

    private static let weekdayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMM d"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard
                statusCard
                notesCard
                if hasPeople {
                    peopleCard
                }
                if let urlString = item.conferencingURL,
                   let url = URL(string: urlString) {
                    linkCard(url: url)
                }
            }
            .frame(maxWidth: 740, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .background(SettingsPalette.warmBackdrop)
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                if let provider {
                    MeetingProviderBadge(provider: provider, size: 36)
                } else {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(SettingsPalette.infoFill)
                        .frame(width: 36, height: 36)
                        .overlay(
                            Image(systemName: "calendar")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(SettingsPalette.infoText)
                        )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayTitle)
                        .font(.system(size: 20, weight: .semibold))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 5) {
                        Text(Self.weekdayDateFormatter.string(from: item.startedAt))
                        Text("·").foregroundStyle(.tertiary)
                        Text(Self.timeFormatter.string(from: item.startedAt))
                        if !item.durationText.isEmpty {
                            Text("·").foregroundStyle(.tertiary)
                            Text(item.durationText)
                        }
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
                overflowMenu
            }

            if item.canStartRecording || item.canRebindRecording || item.isMissedLike {
                Divider().opacity(0.4)
                HStack(spacing: 10) {
                    if item.canStartRecording {
                        Button(action: onRecord) {
                            Label("Take Notes & Record", systemImage: "record.circle.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)

                        if item.status == .upcoming || item.status == .now {
                            Button(action: onToggleAutoRecord) {
                                Label(
                                    isAutoRecordArmed ? "Auto-record armed" : "Arm auto-record",
                                    systemImage: isAutoRecordArmed ? "bolt.fill" : "bolt"
                                )
                                .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .tint(isAutoRecordArmed ? .red : .secondary)
                        }
                    } else if item.canRebindRecording {
                        Button(action: onRebind) {
                            Label("Attach active recording to this event", systemImage: "arrow.triangle.branch")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                    } else if item.isMissedLike {
                        Button(action: onImportAudio) {
                            Label("Import Recording", systemImage: "square.and.arrow.down")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)

                        Button(action: onAddManualNotes) {
                            Label("Create Note", systemImage: "square.and.pencil")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.18), lineWidth: 1)
        )
    }

    private var statusCard: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(stateDotColor)
                .frame(width: 8, height: 8)
            Text(stateDescription)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsPalette.mutedCardBackground)
        )
    }

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.status == .upcoming ? "PREP NOTES" : "MEETING NOTES")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)

            ZStack(alignment: .topLeading) {
                if notesDraft.isEmpty {
                    Text(item.status == .upcoming
                        ? "Write agenda or talking points here — when you record this call, your prep notes carry straight into Enhanced Notes."
                        : "Add notes or follow-ups for this meeting…")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .padding(12)
                        .allowsHitTesting(false)
                }

                BulletTextView(
                    text: $notesDraft,
                    minHeight: 160,
                    maintainsBulletList: true,
                    fontSize: 13.5
                )
                .frame(minHeight: 160)
                .padding(4)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SettingsPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.2), lineWidth: 0.75)
            )
        }
    }

    private var peopleCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("PARTICIPANTS (\(displayAttendees.count))")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)

            MeetingFlowLayout(spacing: 8) {
                ForEach(displayAttendees, id: \.self) { name in
                    MeetingAttendeeChip(name: name, isOrganizer: name == item.organizerName)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.16), lineWidth: 0.75)
        )
    }

    private func linkCard(url: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "video")
                .foregroundStyle(SettingsPalette.infoText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Conferencing Link")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(url.absoluteString)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Join Call") { NSWorkspace.shared.open(url) }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.16), lineWidth: 0.75)
        )
    }

    private var overflowMenu: some View {
        Menu {
            if item.isMissedLike && !item.canStartRecording {
                Button("Import Audio…", action: onImportAudio)
                Button("Create Note", action: onAddManualNotes)
                Divider()
            }
            if item.isMissedLike {
                Button(item.status == .ignored ? "Unignore Event" : "Mark Ignored", action: onToggleIgnored)
                Button("Hide from Timeline", role: .destructive, action: onHide)
            }
            if let urlString = item.conferencingURL, let url = URL(string: urlString) {
                Button("Open Conferencing Link") { NSWorkspace.shared.open(url) }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var hasPeople: Bool { !item.attendeeNames.isEmpty || item.organizerName != nil }

    private var displayAttendees: [String] {
        var names: [String] = []
        if let organizer = item.organizerName { names.append(organizer) }
        for attendee in item.attendeeNames where attendee != item.organizerName {
            names.append(attendee)
        }
        return names
    }

    private var provider: MeetingProvider? {
        MeetingProvider.from(url: item.conferencingURL) ?? MeetingProvider.from(appName: item.detectedAppName)
    }

    private var stateDotColor: Color {
        switch item.status {
        case .recording, .now: return .green
        case .upcoming: return SettingsPalette.infoText
        case .missed: return .orange
        default: return .secondary
        }
    }

    private var stateDescription: String {
        switch item.status {
        case .now: return "Happening now on your calendar. Start recording anytime to attach a transcript."
        case .upcoming: return "Scheduled on Apple Calendar. Add agenda points below before the call starts."
        case .missed: return "Meeting window ended without a capture. You can still import audio or add manual notes."
        case .uncaptured: return "Not recorded yet."
        case .ignored: return "Marked ignored in timeline."
        default: return "Calendar event"
        }
    }
}
