import AppKit
import Contacts
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PeopleTabView: View {
    @Environment(AppState.self) private var appState

    @State private var meetings: [MeetingEntry] = []
    @State private var people: [PersonProfile] = []
    @State private var searchText = ""
    @State private var isRequestingContacts = false

    private var filteredPeople: [PersonProfile] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return people }
        return people.filter { person in
            person.displayName.lowercased().contains(query)
                || (person.email?.lowercased().contains(query) ?? false)
        }
    }

    private var selectedPerson: PersonProfile? {
        if let selectedID = appState.selectedPersonID,
           let match = filteredPeople.first(where: { $0.id == selectedID }) ?? people.first(where: { $0.id == selectedID }) {
            return match
        }
        return filteredPeople.first
    }

    var body: some View {
        HSplitView {
            leftListColumn
                .frame(minWidth: 250, idealWidth: 290, maxWidth: 360)

            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(SettingsPalette.warmBackdrop)
        .task(id: reloadKey) {
            await reloadPeople()
        }
    }

    private var reloadKey: String {
        "\(appState.meetingDataVersion)-\(appState.settingsManager.peopleGravatarLookupEnabled)-\(appState.authManager.userEmail ?? "")"
    }

    // MARK: - Left Column

    private var leftListColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("People")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer(minLength: 0)
                    if !people.isEmpty {
                        Text("\(people.count)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                    TextField("Filter people or email…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsPalette.elevatedBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(SettingsPalette.border, lineWidth: 0.5)
                )

                if appState.personAvatarManager.contactsAuthorizationStatus == .notDetermined {
                    Button {
                        requestContactsPhotos()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.system(size: 11.5, weight: .medium))
                            Text(isRequestingContacts ? "Loading Contacts…" : "Load photos from macOS Contacts")
                                .font(.system(size: 11.5, weight: .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(SettingsPalette.infoText)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(SettingsPalette.accentFill)
                        )
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .disabled(isRequestingContacts)
                }

                if !appState.settingsManager.peopleGravatarLookupEnabled {
                    Button {
                        appState.settingsManager.peopleGravatarLookupEnabled = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "globe")
                                .font(.system(size: 11.5, weight: .medium))
                            Text("Enable Gravatar email photos")
                                .font(.system(size: 11.5, weight: .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(SettingsPalette.mutedCardBackground)
                        )
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("Opt in to fetching public Gravatar photos by SHA-256 email hash when not in macOS Contacts")
                }
            }
            .padding(14)

            Divider()

            if filteredPeople.isEmpty {
                Spacer()
                ContentUnavailableView(
                    people.isEmpty ? "No people yet" : "No matches",
                    systemImage: "person.2",
                    description: Text(
                        people.isEmpty
                            ? "People from your calendar meetings will appear here automatically."
                            : "Try searching by name or email."
                    )
                )
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredPeople) { person in
                            personListRow(person)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .background(SettingsPalette.sidebarBackground.opacity(0.35))
    }

    private func personListRow(_ person: PersonProfile) -> some View {
        let isSelected = selectedPerson?.id == person.id

        return Button {
            appState.selectedPersonID = person.id
        } label: {
            HStack(spacing: 10) {
                ProfileAvatarView(
                    image: appState.personAvatarManager.image(for: person.email),
                    initials: person.initials,
                    size: 32,
                    tint: PersonAvatarManager.avatarTint(for: person.id)
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(person.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let email = person.email {
                        Text(email)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text("\(person.meetingCount)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? SettingsPalette.infoText : .secondary)
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(isSelected ? SettingsPalette.accentFill : SettingsPalette.mutedCardBackground)
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? SettingsPalette.accentFill : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? SettingsPalette.accentBorder : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    // MARK: - Detail Column

    @ViewBuilder
    private var detailColumn: some View {
        if let person = selectedPerson {
            let personMeetingIDs = Set(person.meetingIDs)
            let personMeetings = meetings
                .filter { $0.activeJSONLPath == nil && personMeetingIDs.contains($0.id) }
                .sorted { $0.startedAt > $1.startedAt }

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    personHeaderCard(person: person)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Meetings (\(personMeetings.count))")
                            .font(SettingsTypography.sectionTitle)
                            .foregroundStyle(.primary)

                        VStack(spacing: 10) {
                            ForEach(personMeetings, id: \.id) { meeting in
                                personMeetingCard(meeting)
                            }
                        }
                    }
                }
                .frame(maxWidth: SettingsLayout.pageWidth, alignment: .leading)
                .padding(.horizontal, SettingsLayout.pageHorizontalPadding)
                .padding(.vertical, SettingsLayout.pageVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        } else {
            VStack {
                Spacer()
                ContentUnavailableView(
                    "Select a person",
                    systemImage: "person.2",
                    description: Text("Pick someone from the list to see every meeting you've had together.")
                )
                Spacer()
            }
        }
    }

    private func personHeaderCard(person: PersonProfile) -> some View {
        SettingsPrimaryCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 14) {
                    ProfileAvatarView(
                        image: appState.personAvatarManager.image(for: person.email),
                        initials: person.initials,
                        size: 56,
                        tint: PersonAvatarManager.avatarTint(for: person.id)
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(person.displayName)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)

                        if let email = person.email {
                            Text(email)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }

                        Text("\(person.meetingCount) \(person.meetingCount == 1 ? "meeting" : "meetings") · \(InsightsMetricsSnapshot.formatDuration(person.totalDurationSeconds)) together")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let email = person.email {
                        VStack(alignment: .trailing, spacing: 6) {
                            Button("Set Photo…") {
                                chooseCustomPhoto(for: email)
                            }
                            .controlSize(.small)

                            if appState.personAvatarManager.hasCustomPhoto(for: email) {
                                Button("Reset Photo") {
                                    appState.personAvatarManager.removeCustomPhoto(
                                        for: email,
                                        allowGravatar: appState.settingsManager.peopleGravatarLookupEnabled
                                    )
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                }

                if let uploadError = appState.personAvatarManager.uploadError {
                    Text(uploadError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func personMeetingCard(_ meeting: MeetingEntry) -> some View {
        Button {
            appState.openMeeting(id: meeting.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(meeting.displayTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    if meeting.hasMeaningfulDuration {
                        Label(meeting.formattedDuration, systemImage: "clock")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let app = meeting.detectedApp, !app.isEmpty {
                        Text(app)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    if meeting.refinedTranscriptPath != nil {
                        Text("Refined")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SettingsPalette.infoText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(SettingsPalette.accentFill))
                    }
                }

                if let preview = summaryPreview(for: meeting) {
                    Text(preview)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
                    .fill(SettingsPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
                    .stroke(SettingsPalette.border, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func summaryPreview(for meeting: MeetingEntry) -> String? {
        let candidates = [meeting.summary, meeting.distilledSummary, meeting.userNotes]
        for candidate in candidates {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            let cleaned = text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                .joined(separator: " ")
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    private func reloadPeople() async {
        let descriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let fetched = await appState.dataStore.fetchInBackground(descriptor)
        meetings = fetched
        people = PeopleDirectoryBuilder.build(
            from: fetched,
            excludingEmail: appState.authManager.userEmail,
            excludingDisplayName: appState.settingsManager.resolvedEmailSignoffName
        )
        appState.personAvatarManager.prefetch(
            emails: people.compactMap(\.email),
            allowGravatar: appState.settingsManager.peopleGravatarLookupEnabled
        )
    }

    private func requestContactsPhotos() {
        guard !isRequestingContacts else { return }
        isRequestingContacts = true
        Task {
            defer { isRequestingContacts = false }
            _ = await appState.personAvatarManager.requestContactsAccessAndReload(
                emails: people.compactMap(\.email),
                allowGravatar: appState.settingsManager.peopleGravatarLookupEnabled
            )
        }
    }

    private func chooseCustomPhoto(for email: String) {
        let panel = NSOpenPanel()
        panel.title = "Choose Photo for \(email)"
        panel.message = ProfileAvatarManager.sizeGuidanceText
        panel.allowedContentTypes = ProfileAvatarManager.supportedFileTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = appState.personAvatarManager.uploadCustomPhoto(from: url, for: email)
    }
}
