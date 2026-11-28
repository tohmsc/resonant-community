import AppKit
import SwiftData
import SwiftUI
import KeyboardShortcuts
import UniformTypeIdentifiers

// MARK: - Layout Tier

/// Discrete window layout configurations.
/// The app snaps between these based on total window width so each region
/// (sidebar, feed, detail) has a guaranteed minimum before being dropped.
enum LayoutTier: Equatable {
    /// Feed only. Sidebar hidden, no detail panel.
    case compact
    /// Sidebar + feed. No detail panel.
    case medium
    /// Sidebar + feed + detail panel (integrated, not floating).
    case wide

    /// Width threshold where `medium` unlocks (sidebar becomes visible).
    /// Sidebar ≈ 200 + feed min 545 + slack.
    static let mediumMinWidth: CGFloat = 760
    /// Width threshold where `wide` unlocks (detail panel becomes visible).
    /// Sidebar ≈ 200 + feed min 545 + detail 380 + slack.
    static let wideMinWidth: CGFloat = 1140

    /// Minimum overall window width (compact tier lower bound = feed min).
    static let windowMinWidth: CGFloat = 545

    static func tier(for width: CGFloat) -> LayoutTier {
        if width >= wideMinWidth { return .wide }
        if width >= mediumMinWidth { return .medium }
        return .compact
    }
}

private struct LayoutTierKey: EnvironmentKey {
    static let defaultValue: LayoutTier = .medium
}

extension EnvironmentValues {
    var layoutTier: LayoutTier {
        get { self[LayoutTierKey.self] }
        set { self[LayoutTierKey.self] = newValue }
    }
}

/// Root settings window — sidebar + tab content.
/// UI is intentionally minimal here; the user will redesign the visual layer.
struct SettingsView: View {

    @Environment(AppState.self) private var appState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        let tabBinding = Binding<SettingsTab?>(
            get: { appState.selectedSettingsTab ?? .home },
            set: { newValue in
                guard newValue != appState.selectedSettingsTab else { return }
                appState.selectedSettingsTab = newValue
                if let newValue {
                    appState.trackSettingsTabViewed(newValue)
                }
            }
        )

        GeometryReader { proxy in
            let tier = LayoutTier.tier(for: proxy.size.width)

            NavigationSplitView(columnVisibility: $columnVisibility) {
                Group {
                    if appState.isShowingSettings {
                        SettingsSidebarView(selected: tabBinding)
                    } else {
                        SidebarView(selected: tabBinding)
                    }
                }
                .navigationSplitViewColumnWidth(
                    min: SettingsLayout.sidebarWidth - 20,
                    ideal: SettingsLayout.sidebarWidth,
                    max: SettingsLayout.sidebarWidth + 20
                )
            } detail: {
                tabContent(for: appState.selectedSettingsTab ?? .home)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        SettingsPalette.warmBackdrop.ignoresSafeArea()
                    }
            }
            .navigationSplitViewStyle(.balanced)
            .environment(\.layoutTier, tier)
            .onAppear {
                let tab = appState.selectedSettingsTab ?? .home
                appState.selectedSettingsTab = tab
                appState.trackSettingsTabViewed(tab)
                columnVisibility = (tier == .compact) ? .detailOnly : .all
            }
            .onChange(of: tier) { _, newTier in
                columnVisibility = (newTier == .compact) ? .detailOnly : .all
            }
            .background {
                // ⌘K — feed search from main app, no-op when inside settings
                // (the settings sidebar already has its own search field).
                Button("") {
                    guard !appState.isShowingSettings else { return }
                    if appState.selectedSettingsTab != .home {
                        appState.selectedSettingsTab = .home
                    }
                    appState.isHomeSearchOpen.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()

                // ⌘, — open Settings (Mac convention).
                Button("") {
                    if !appState.isShowingSettings {
                        appState.openSettingsAtPreferredTab()
                    }
                }
                .keyboardShortcut(",", modifiers: .command)
                .hidden()
            }
            .overlay {
                if appState.isHomeSearchOpen {
                    HomeSearchModal(appState: appState)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func tabContent(for selectedTab: SettingsTab) -> some View {
        switch selectedTab {
        case .home:            HomeTabView()
        case .space:           SpaceTabView()
        case .meetings:        MeetingsTabView()
        case .people:          PeopleTabView()
        case .insights:        InsightsTabView()
        case .progression:     ProgressionTabView()
        case .journal:         JournalTabView()
        case .pro:             ProTabView()
        case .dictation:       DictationTabView()
        case .writing:         WritingTabView()
        case .personalization: PersonalizationSettingsView()
        case .appearance:      AppearanceTabView()
        case .dictionary:      DictionaryTabView()
        case .smartLinks:      SmartLinksTabView()
        case .meetingSettings: MeetingSettingsView()
        case .meetingAdvanced: MeetingAdvancedSettingsView()
        case .models:          ModelsLanguageTabView()
        case .workspace:       WorkspaceTabView()
        case .workspaceCloud:  WorkspaceCloudSettingsView()
        case .workspaceExcludedApps: WorkspaceExcludedAppsView()
        case .mcpServer:       MCPServerTabView()
        case .apiCli:          APICLITabView()
        case .advanced:        AdvancedTabView()
        case .dispatchDebug:
            #if DEBUG
            if selectedTab.isAvailable {
                DispatchDebugTabView()
            } else {
                AccountTabView()
            }
            #else
            AccountTabView()
            #endif
        case .account:         AccountTabView()
        case .support:         SupportTabView()
        }
    }
}

// MARK: - Sidebar

enum SettingsTab: String, CaseIterable, Identifiable {
    // Main
    case home        = "Home"
    case space       = "Space"
    case meetings    = "Meetings"
    case people      = "People"
    case insights    = "Insights"
    case journal     = "Journal"
    // Settings — General
    case account          = "Account"
    case pro              = "Pro"
    // Settings — Capture
    case dictation        = "Dictation"
    case writing          = "Writing"
    case dictionary       = "Dictionary"
    case smartLinks       = "Smart Links"
    case personalization   = "Personalization"
    // Settings — Meetings
    case meetingSettings      = "MeetingSettings"
    case meetingAdvanced      = "MeetingAdvanced"
    case models           = "Models"
    // Settings — Workspace
    case workspace        = "Workspace"
    case workspaceCloud   = "WorkspaceCloud"
    case workspaceExcludedApps = "WorkspaceExcludedApps"
    case mcpServer        = "MCP Server"
    case apiCli           = "API"
    case advanced         = "Advanced"
    case dispatchDebug    = "Dispatch Debug"
    // Settings — Display
    case appearance       = "Appearance"
    case progression      = "Progression"
    case support          = "Help & Support"

    var id: String { rawValue }

    /// Whether this tab belongs to the settings page (vs. the main sidebar).
    var isSettingsTab: Bool {
        switch self {
        case .home, .space, .meetings, .people, .insights, .journal, .support:
            false
        default:
            true
        }
    }

    /// Tabs shown in the main app sidebar.
    static let mainTabs: [SettingsTab] = [.home, .meetings, .people, .space]

    /// Grouped sections for the settings sidebar.
    static var settingsSections: [(label: String?, tabs: [SettingsTab])] {
        var sections: [(label: String?, tabs: [SettingsTab])] = [
            ("General",   [.account, .appearance, .pro]),
            ("Use",       [.dictation, .dictionary, .meetingSettings, .personalization, .smartLinks, .writing]),
            ("Privacy",   [.workspace]),
            ("Advanced",  [.advanced]),
        ]
        #if DEBUG
        if AppFeatureVisibility.dispatch {
            sections.append(("Developer", [.dispatchDebug]))
        }
        #endif

        return sections
            .map { section in
                (section.label, section.tabs.filter(\.isAvailable))
            }
            .filter { !$0.tabs.isEmpty }
    }

    static var settingsSidebarTabs: [SettingsTab] {
        settingsSections.flatMap(\.tabs)
    }

    /// Parent settings tab for sub-pages (drilled-in details). The Back button
    /// on those pages routes here. Nil for top-level tabs.
    var parentSettingsTab: SettingsTab? {
        switch self {
        case .meetingAdvanced: .meetingSettings
        case .workspaceCloud, .workspaceExcludedApps: .workspace
        default: nil
        }
    }

    var isSettingsSidebarTab: Bool {
        Self.settingsSidebarTabs.contains(self)
    }

    var isAvailable: Bool {
        switch self {
        case .dispatchDebug:
            #if DEBUG
            AppFeatureVisibility.dispatch && AppRuntime.appEnvironment == .development
            #else
            false
            #endif
        default:
            true
        }
    }

    var icon: String {
        switch self {
        case .home:            "house.fill"
        case .space:           "square.stack.3d.up.fill"
        case .meetings:        "video.fill"
        case .people:          "person.2.fill"
        case .insights:        "chart.bar.xaxis"
        case .progression:     "trophy.fill"
        case .journal:         "book.closed.fill"
        case .pro:             "bolt.fill"
        case .dictation:       "mic.fill"
        case .writing:         "text.append"
        case .personalization:  "brain.head.profile"
        case .appearance:      "sparkles"
        case .dictionary:      "character.book.closed.fill"
        case .smartLinks:      "link"
        case .meetingSettings: "video.badge.ellipsis"
        case .meetingAdvanced: "slider.horizontal.3"
        case .models:          "cpu"
        case .workspace:       "externaldrive.fill"
        case .workspaceCloud:  "icloud.fill"
        case .workspaceExcludedApps: "app.badge"
        case .mcpServer:       "bolt.horizontal.fill"
        case .apiCli:          "terminal.fill"
        case .advanced:        "slider.horizontal.3"
        case .dispatchDebug:    "point.3.connected.trianglepath.dotted"
        case .account:         "person.circle.fill"
        case .support:         "questionmark.circle.fill"
        }
    }

    var displayName: String {
        switch self {
        case .space:           "Vault"
        case .meetingSettings: "Meetings"
        case .meetingAdvanced: "Meeting advanced"
        case .models:          "Models & Language"
        case .workspace:       "Privacy"
        case .workspaceCloud:  "Cloud Sync"
        case .workspaceExcludedApps: "Excluded apps"
        case .mcpServer:       "MCP Server"
        case .apiCli:          "Local API"
        case .pro:             "Subscription"
        case .dispatchDebug:    "Dispatch"
        default: rawValue
        }
    }
}

private struct SidebarView: View {
    @Binding var selected: SettingsTab?
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarBrandHeader()

            SidebarSearchField()
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SettingsTab.mainTabs) { tab in
                        SidebarMainRow(tab: tab, selected: $selected)
                    }

                    SidebarPeopleSection(selected: $selected)
                        .padding(.top, 12)
                }
                .padding(.horizontal, 8)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 8) {
                if appState.availableUpdate != nil {
                    SidebarUpdateCard()
                }

                SidebarPlanCard()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()

            SidebarFooterIconBar(
                selected: $selected,
                onOpenSettings: {
                    appState.openSettingsAtPreferredTab()
                }
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            SidebarAccountButton()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
    }
}

// MARK: - Sidebar People Category (recent meeting contacts with email avatars)

private struct SidebarPeopleSection: View {
    @Binding var selected: SettingsTab?
    @Environment(AppState.self) private var appState
    @State private var recentPeople: [PersonProfile] = []

    var body: some View {
        Group {
            if !recentPeople.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("People")
                            .font(SettingsTypography.sectionLabel)
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Spacer(minLength: 0)
                        Button("All") {
                            selected = .people
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)

                    ForEach(recentPeople.prefix(5)) { person in
                        SidebarPersonRow(
                            person: person,
                            avatar: appState.personAvatarManager.image(for: person.email),
                            isSelected: selected == .people && appState.selectedPersonID == person.id
                        ) {
                            appState.openPerson(id: person.id)
                        }
                    }
                }
            }
        }
        .task(id: reloadKey) {
            await reloadRecentPeople()
        }
    }

    private var reloadKey: String {
        "\(appState.meetingDataVersion)-\(appState.settingsManager.peopleGravatarLookupEnabled)-\(appState.authManager.userEmail ?? "")"
    }

    private func reloadRecentPeople() async {
        let descriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let inputs = await appState.dataStore.fetchMappedInBackground(descriptor) { entry in
            PeopleDirectoryBuilder.MeetingInput(
                id: entry.id,
                startedAt: entry.startedAt,
                durationSeconds: entry.durationSeconds,
                organizerName: entry.organizerName,
                attendeeNames: entry.attendeeNames,
                attendeeEmails: entry.attendeeEmails,
                isActive: entry.activeJSONLPath != nil
            )
        }
        let directory = PeopleDirectoryBuilder.build(
            from: inputs,
            excludingEmail: appState.authManager.userEmail,
            excludingDisplayName: appState.settingsManager.resolvedEmailSignoffName
        )
        recentPeople = Array(directory.prefix(5))
        appState.personAvatarManager.prefetch(
            emails: recentPeople.compactMap(\.email),
            allowGravatar: appState.settingsManager.peopleGravatarLookupEnabled
        )
    }
}

private struct SidebarPersonRow: View {
    let person: PersonProfile
    let avatar: NSImage?
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ProfileAvatarView(
                    image: avatar,
                    initials: person.initials,
                    size: 20,
                    tint: PersonAvatarManager.avatarTint(for: person.id)
                )

                Text(person.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? AnyShapeStyle(SettingsPalette.infoText) : AnyShapeStyle(HierarchicalShapeStyle.primary))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)

                Text("\(person.meetingCount)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? SettingsPalette.accentFill : (isHovered ? SettingsPalette.elevatedBackground.opacity(0.55) : .clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? SettingsPalette.accentBorder : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .onHover { isHovered = $0 }
        .help(person.email ?? person.displayName)
    }
}

// MARK: - Sidebar Nav Row (main tabs except Chat)

private struct SidebarMainRow: View {
    let tab: SettingsTab
    @Binding var selected: SettingsTab?
    @State private var isHovered = false

    private var isSelected: Bool { selected == tab }

    var body: some View {
        Button {
            selected = tab
        } label: {
            HStack(spacing: 8) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                Text(tab.displayName)
                    .font(.system(size: 13, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(SettingsPalette.infoText) : AnyShapeStyle(HierarchicalShapeStyle.primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(rowFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? SettingsPalette.accentBorder : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private var rowFill: Color {
        if isSelected { return SettingsPalette.accentFill }
        if isHovered { return SettingsPalette.elevatedBackground.opacity(0.55) }
        return .clear
    }
}

// MARK: - Sidebar Search Field (opens the Home feed search modal)

private struct SidebarSearchField: View {
    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    private var hasActiveFilters: Bool {
        !appState.homeSearchText.isEmpty
            || appState.homeSearchKindFilter != .all
            || appState.homeSearchTimeFilter != .allTime
    }

    var body: some View {
        Button {
            if appState.selectedSettingsTab != .home {
                appState.selectedSettingsTab = .home
                appState.isShowingSettings = false
            }
            appState.isHomeSearchOpen = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hasActiveFilters ? AnyShapeStyle(SettingsPalette.infoText) : AnyShapeStyle(HierarchicalShapeStyle.tertiary))

                Text(hasActiveFilters ? "Filtered" : "Search")
                    .font(.system(size: 12))
                    .foregroundStyle(hasActiveFilters ? AnyShapeStyle(SettingsPalette.infoText) : AnyShapeStyle(HierarchicalShapeStyle.secondary))

                Spacer(minLength: 0)

                Text("⌘K")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(SettingsPalette.elevatedBackground.opacity(0.8))
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? SettingsPalette.elevatedBackground.opacity(0.7) : SettingsPalette.elevatedBackground.opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(hasActiveFilters ? 0.25 : 0.12), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("Search feed (⌘K)")
    }
}

private struct SidebarFooterIconBar: View {
    @Binding var selected: SettingsTab?
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            SidebarFooterIconButton(
                title: "Insights",
                systemImage: SettingsTab.insights.icon,
                helpText: "Insights & stats",
                isSelected: selected == .insights
            ) {
                selected = .insights
            }

            SidebarFooterIconButton(
                title: "Prompt",
                systemImage: "text.bubble.fill",
                helpText: "Submit a prompt & Help",
                isSelected: selected == .support
            ) {
                selected = .support
            }

            SidebarFooterIconButton(
                title: "Settings",
                systemImage: "gearshape.fill",
                helpText: "Settings (⌘,)",
                isSelected: false,
                action: onOpenSettings
            )
        }
    }
}

private struct SidebarFooterIconButton: View {
    let title: String
    let systemImage: String
    let helpText: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 13.5, weight: .medium))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(SettingsPalette.infoText) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? SettingsPalette.accentBorder : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    private var fillColor: Color {
        if isSelected { return SettingsPalette.accentFill }
        if isHovered { return SettingsPalette.elevatedBackground.opacity(0.65) }
        return .clear
    }
}

private struct SidebarSupportButton: View {
    @Binding var selected: SettingsTab?

    private var isSelected: Bool {
        selected == .support
    }

    var body: some View {
        Button {
            selected = .support
        } label: {
            Label(SettingsTab.support.rawValue, systemImage: SettingsTab.support.icon)
                .font(.system(size: 13, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? SettingsPalette.accentFill : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isSelected ? SettingsPalette.accentBorder : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct SidebarBrandHeader: View {
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Resonant")
                .font(.system(size: 18, weight: .semibold))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Resonant")
        .accessibilityHint("Sidebar wordmark")
    }
}

// MARK: - Settings Sidebar (replaces main sidebar when showing settings)

private struct SettingsSidebarView: View {
    @Binding var selected: SettingsTab?
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                appState.isShowingSettings = false
                appState.selectedSettingsTab = .home
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Settings")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 16)

            SettingsSearchField(selected: $selected)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(SettingsTab.settingsSections.enumerated()), id: \.offset) { _, section in
                        VStack(alignment: .leading, spacing: 6) {
                            if let label = section.label {
                                Text(label)
                                    .font(SettingsTypography.sectionLabel)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(section.tabs) { tab in
                                    SettingsSidebarNavRow(
                                        tab: tab,
                                        isSelected: selected == tab
                                    ) {
                                        selected = tab
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ZStack {
                VibrancyBackground(material: .sidebar)
                SettingsPalette.sidebarBackground.opacity(0.35)
            }
            .ignoresSafeArea()
        }
    }
}

private struct SettingsSidebarNavRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void

    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if tab == .account, appState.authManager.isLoggedIn {
                    ProfileAvatarView(
                        image: appState.profileAvatarManager.currentImage,
                        initials: ProfileAvatarManager.initials(
                            displayName: appState.authManager.userDisplayName,
                            email: appState.authManager.userEmail
                        ),
                        size: 20
                    )
                    .frame(width: 22)
                } else {
                    Image(systemName: tab.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 22)
                }

                Text(tab.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? .primary : .secondary)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: SettingsLayout.sidebarRowHeight, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
                    .fill(rowFill)
            )
            .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.displayName)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var rowFill: Color {
        if isSelected { return SettingsPalette.elevatedBackground }
        if isHovered { return SettingsPalette.mutedCardBackground.opacity(0.7) }
        return .clear
    }
}

// MARK: - Settings Button (Main Sidebar Footer)

private struct SidebarAccountButton: View {
    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    private var displayName: String {
        ProfileAvatarManager.displayLabel(
            displayName: appState.authManager.userDisplayName,
            email: appState.authManager.userEmail
        )
    }

    private var initials: String {
        ProfileAvatarManager.initials(
            displayName: appState.authManager.userDisplayName,
            email: appState.authManager.userEmail
        )
    }

    private var secondaryLine: String? {
        guard let email = appState.authManager.userEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else {
            return nil
        }
        return email == displayName ? nil : email
    }

    var body: some View {
        if appState.authManager.isLoggedIn {
            Button {
                appState.openAccountSettings()
            } label: {
                HStack(spacing: 9) {
                    ProfileAvatarView(
                        image: appState.profileAvatarManager.currentImage,
                        initials: initials,
                        size: 28
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(displayName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let secondaryLine {
                            Text(secondaryLine)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isHovered ? SettingsPalette.elevatedBackground.opacity(0.65) : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .onHover { isHovered = $0 }
            .help("Account settings")
            .accessibilityLabel("\(displayName), Account settings")
        } else {
            Button {
                appState.initiateLogin(source: "sidebar_footer")
            } label: {
                HStack(spacing: 8) {
                    ProfileAvatarView(
                        image: nil,
                        initials: "",
                        size: 24
                    )

                    Text("Sign in")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isHovered ? SettingsPalette.elevatedBackground.opacity(0.65) : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .onHover { isHovered = $0 }
            .help("Sign in to Resonant")
        }
    }
}

private struct SidebarSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)

                Text("Settings")
                    .font(.system(size: 13, weight: .medium))

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: SettingsLayout.sidebarRowHeight, alignment: .leading)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SidebarUpdateCard: View {
    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    private var isReady: Bool {
        appState.availableUpdate?.isReadyToRestart ?? false
    }

    var body: some View {
        Button {
            appState.relaunchForAvailableUpdate()
        } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: isReady ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.availableUpdate?.sidebarTitle ?? "Update ready")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let subtitle = appState.availableUpdate?.sidebarSubtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isReady {
                    Text("Restart")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsPalette.infoText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(SettingsPalette.infoText.opacity(0.14))
                        )
                        .overlay(
                            Capsule().stroke(SettingsPalette.infoText.opacity(0.3), lineWidth: 0.5)
                        )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(SettingsPalette.infoFill.opacity(isHovered ? 1.0 : 0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(SettingsPalette.infoBorder, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(appState.availableUpdate?.sidebarHelp ?? "Show update progress")
    }
}

// MARK: - Sidebar Plan Card

private struct SidebarPlanCard: View {
    @Environment(AppState.self) private var appState
    @State private var isHovered = false

    private func openBilling() {
        appState.presentBillingCheckout(source: .sidebarPlanCard)
    }

    private var subscription: SubscriptionAccessSnapshot { appState.subscriptionAccess.snapshot }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Resonant")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("Free, offline & open source")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(SettingsPalette.mutedCardBackground.opacity(isHovered ? 0.85 : 0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.18), lineWidth: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct SidebarUpgradePill: View {
    let isCardHovered: Bool
    let onOpen: () -> Void

    @Environment(AppState.self) private var appState
    @State private var isButtonHovered = false
    @State private var isShowingPopover = false
    @State private var dismissTask: Task<Void, Never>?

    private var subscription: SubscriptionAccessSnapshot { appState.subscriptionAccess.snapshot }

    private static let cornerRadius: CGFloat = 7

    var body: some View {
        Button {
            isShowingPopover = false
            onOpen()
        } label: {
            Text(subscription.sidebarUpgradePillLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 11)
                .padding(.vertical, 4.5)
                .background(
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .fill(ResonantBrand.greenFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .stroke(Color.white.opacity(isButtonHovered ? 0.28 : 0.14), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 4, y: 2)
                .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isButtonHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            handleHoverChange(hovering)
        }
        .popover(isPresented: $isShowingPopover, arrowEdge: .trailing) {
            UpgradeHoverPopover(
                presentation: subscription.upgradePopover,
                onCTA: {
                    isShowingPopover = false
                    onOpen()
                }
            )
            .onHover { hovering in
                dismissTask?.cancel()
                if !hovering { scheduleDismiss() }
            }
        }
    }

    private func handleHoverChange(_ hovering: Bool) {
        dismissTask?.cancel()
        if hovering {
            isShowingPopover = true
        } else {
            scheduleDismiss()
        }
    }

    private func scheduleDismiss() {
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            if !Task.isCancelled { isShowingPopover = false }
        }
    }
}

enum ResonantBrand {
    static let amber = Color(red: 0.85, green: 0.46, blue: 0.02)       // #D97706
    static let amberLight = Color(red: 0.98, green: 0.62, blue: 0.15)  // warm highlight
    static let amberDark = Color(red: 0.71, green: 0.33, blue: 0.04)   // #B45309

    static let green = Color(red: 0.02, green: 0.59, blue: 0.41)       // #059669 emerald
    static let greenDark = Color(red: 0.02, green: 0.47, blue: 0.34)   // #047857 deeper emerald

    static let greenFill = LinearGradient(
        colors: [green, greenDark],
        startPoint: .top,
        endPoint: .bottom
    )
}

private struct UpgradeHoverPopover: View {
    let presentation: SubscriptionUpgradePopoverPresentation
    let onCTA: () -> Void

    private var benefits: [UpgradeBenefit] {
        ProFeature.all.map {
            UpgradeBenefit(icon: $0.icon, title: $0.title, detail: $0.subtitle)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text(presentation.headline)
                    .font(.system(size: 15, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.primary)

                if let days = presentation.trialBadgeDays {
                    trialBadge(days: days)
                } else if let subhead = presentation.subhead {
                    Text(subhead)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(benefits) { benefit in
                    BenefitRow(benefit: benefit, accent: ResonantBrand.amber)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            ViewPlansButton(label: presentation.ctaLabel, action: onCTA)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
        .frame(width: 340)
        .background(SettingsPalette.warmBackdrop)
    }

    @ViewBuilder
    private func trialBadge(days: Int) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ResonantBrand.amber)
                .frame(width: 6, height: 6)
            Text("\(days) days left")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ResonantBrand.amberDark)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(ResonantBrand.amber.opacity(0.12))
        )
        .overlay(
            Capsule().stroke(ResonantBrand.amber.opacity(0.30), lineWidth: 0.5)
        )
    }
}

// MARK: - Upgrade Overlay

struct UpgradeBenefit: Identifiable {
    var icon: String? = nil
    let title: String
    let detail: String
    var id: String { title }
}

private struct BenefitRow: View {
    let benefit: UpgradeBenefit
    let accent: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(SettingsPalette.mutedCardBackground)
                    .frame(width: 24, height: 24)
                Image(systemName: benefit.icon ?? "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.06, green: 0.55, blue: 0.40))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(benefit.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(benefit.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }
}

private struct ViewPlansButton: View {
    var label: String = "View plans"
    let action: () -> Void

    @State private var isHovered = false

    private static let cornerRadius: CGFloat = 12

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .fill(ResonantBrand.greenFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                        .stroke(Color.white.opacity(isHovered ? 0.25 : 0.14), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 5, y: 2)
                .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

private struct ScrollViewAxisConfigurator: NSViewRepresentable {
    let configure: (NSScrollView) -> Void

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let scrollView = nsView.nearestEnclosingScrollView else { return }
            configure(scrollView)
        }
    }
}

private extension View {
    func lockToVerticalScrollAxis() -> some View {
        background(
            ScrollViewAxisConfigurator { scrollView in
                scrollView.hasHorizontalScroller = false
                scrollView.horizontalScrollElasticity = .none
                scrollView.usesPredominantAxisScrolling = true
            }
        )
    }
}

private extension NSView {
    var nearestEnclosingScrollView: NSScrollView? {
        if let enclosingScrollView {
            return enclosingScrollView
        }

        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            if let scrollView = view.enclosingScrollView {
                return scrollView
            }
            ancestor = view.superview
        }

        return nil
    }
}

struct JournalTabView: View {
    @Environment(AppState.self) private var appState
    @State private var isGenerating = false
    @State private var selectedDate = Calendar.current.startOfDay(for: Date())
    @State private var selectedDay: JournalDay?
    @State private var expandedBlockIDs: Set<UUID> = []
    @State private var isEvidenceExpanded = false
    @State private var showIntroModal = false
    @State private var journalQuestion = ""
    @State private var isAskingQuestion = false
    @State private var questionAnswer = ""
    @State private var questionError: String?

    private var sortedBlocks: [JournalBlock] {
        (selectedDay?.blocks ?? []).sorted { $0.startTime < $1.startTime }
    }

    private var dayData: DayData {
        DayData.build(day: selectedDay)
    }

    private var isToday: Bool {
        Calendar.current.isDateInToday(selectedDate)
    }

    private var isLoading: Bool {
        appState.journalManager.isLoading && selectedDay == nil && appState.journalManager.days.isEmpty
    }

    var body: some View {
        Group {
            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading journal\u{2026}")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                journalWorkspace
            }
        }
        .background(SettingsPalette.warmBackdrop)
        .overlay {
            Group {
                if showIntroModal {
                    JournalIntroModal(isPresented: $showIntroModal)
                        .transition(.opacity)
                }
            }
        }
        .task {
            await appState.journalManager.load(
                from: appState.dataStore,
                convexClient: appState.convexClient,
                settingsManager: appState.settingsManager
            )
            await syncSelectedDay()
        }
        .task(id: selectedDate) {
            await syncSelectedDay()
        }
        .onChange(of: appState.journalManager.days.map(\.generatedAt)) { _, _ in
            selectedDay = appState.journalManager.journal(on: selectedDate)
        }
        .onAppear {
            if !appState.settingsManager.journalIntroSeen {
                appState.settingsManager.journalIntroSeen = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    showIntroModal = true
                }
            }
        }
    }

    private var journalWorkspace: some View {
        HStack(alignment: .top, spacing: 12) {
            journalContentPanel

            JournalActivitySidebar(
                days: appState.journalManager.days,
                selectedDate: $selectedDate
            )
            .frame(minWidth: 220, idealWidth: 240, maxWidth: 260)
        }
        .padding(16)
    }

    @ViewBuilder
    private var journalContentPanel: some View {
        if appState.settingsManager.journalRedesignEnabled {
            JournalPageRedesignView(
                selectedDate: selectedDate,
                day: selectedDay,
                dayData: dayData,
                sortedBlocks: sortedBlocks,
                isToday: isToday,
                isGenerating: isGenerating || appState.journalManager.isLoading,
                isAskingQuestion: isAskingQuestion,
                questionAnswer: questionAnswer,
                questionError: questionError,
                errorMessage: appState.journalManager.lastErrorMessage?.journalTrimmed,
                expandedBlockIDs: $expandedBlockIDs,
                isEvidenceExpanded: $isEvidenceExpanded,
                journalQuestion: $journalQuestion,
                onPrevious: { shiftDate(by: -1) },
                onNext: { shiftDate(by: 1) },
                onRefresh: refreshJournal,
                onHowItWorks: {
                    showIntroModal = true
                },
                onSubmitQuestion: submitJournalQuestion,
                onPromptTap: { prompt in
                    journalQuestion = prompt
                    submitJournalQuestion()
                },
                onUseClassic: {
                    appState.settingsManager.journalRedesignEnabled = false
                }
            )
        } else {
            legacyJournalContentPanel
        }
    }

    private var legacyJournalContentPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !appState.settingsManager.journalBannerDismissed {
                    journalBanner
                }

                JournalDateHeaderView(
                    selectedDate: selectedDate,
                    isToday: isToday,
                    isRefreshing: isGenerating || appState.journalManager.isLoading,
                    onPrevious: { shiftDate(by: -1) },
                    onNext: { shiftDate(by: 1) },
                    onRefresh: refreshJournal,
                    onHowItWorks: {
                            showIntroModal = true
                    }
                )

                if let error = appState.journalManager.lastErrorMessage?.journalTrimmed {
                    JournalInlineMessageView(
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: SettingsPalette.semanticRed
                    )
                }

                if sortedBlocks.isEmpty {
                    ContentUnavailableView(
                        isToday ? "No journal yet" : "No activity on this day",
                        systemImage: "book.closed",
                        description: Text(
                            isToday
                                ? "Start dictating and your day will build into the journal here."
                                : "Move to another day or regenerate if you expect captured activity."
                        )
                    )
                    .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    JournalTakeawaysView(
                        dayData: dayData,
                        blocks: sortedBlocks
                    )

                    JournalBriefSynthesisView(
                        dayData: dayData,
                        onRegenerate: refreshJournal
                    )

                    JournalEvidenceView(
                        day: selectedDay,
                        blocks: sortedBlocks,
                        isExpanded: $isEvidenceExpanded,
                        expandedBlockIDs: $expandedBlockIDs
                    )

                    JournalAskPanel(
                        question: $journalQuestion,
                        isAsking: isAskingQuestion,
                        answer: questionAnswer,
                        error: questionError,
                        onSubmit: submitJournalQuestion,
                        onPrompt: { prompt in
                            journalQuestion = prompt
                            submitJournalQuestion()
                        }
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .scrollIndicators(.hidden)
    }

    private var journalBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "book.closed.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SettingsPalette.infoText)

            Text("Your journal builds automatically from dictations and meetings throughout the day. Browse past days or regenerate to refresh.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

            Button {
                appState.settingsManager.journalRedesignEnabled = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9, weight: .semibold))
                    Text("Try new layout")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(SettingsPalette.infoText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(SettingsPalette.infoText.opacity(0.10))
                )
            }
            .buttonStyle(.plain)
            .help("Preview the redesigned Journal page")

            Button {
                appState.settingsManager.journalBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsPalette.infoFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SettingsPalette.infoBorder, lineWidth: 1)
        )
    }

    private func shiftDate(by offset: Int) {
        guard let nextDate = Calendar.current.date(byAdding: .day, value: offset, to: selectedDate) else { return }
        selectedDate = Calendar.current.startOfDay(for: min(nextDate, Date()))
    }

    private func refreshJournal() {
        Task {
            isGenerating = true
            defer { isGenerating = false }

            let outcome = await appState.generateJournal(for: selectedDate, userInitiated: true)
            if let day = outcome.day {
                selectedDay = day
            } else {
                selectedDay = await appState.journalManager.journalAsync(on: selectedDate)
            }
        }
    }

    private func submitJournalQuestion() {
        let raw = journalQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isAskingQuestion else { return }

        let target = selectedDate
        isAskingQuestion = true
        questionAnswer = ""
        questionError = nil
        journalQuestion = ""

        Task {
            let stream = appState.journalManager.streamChatMessage(
                for: target,
                userMessage: raw,
                attachments: []
            )

            do {
                for try await delta in stream {
                    questionAnswer += delta
                }
            } catch {
                questionError = error.localizedDescription
            }

            isAskingQuestion = false
            selectedDay = await appState.journalManager.journalAsync(on: target)
        }
    }

    private func syncSelectedDay() async {
        selectedDay = await appState.journalManager.journalAsync(on: selectedDate)
        expandedBlockIDs.removeAll()
        isEvidenceExpanded = false
        questionAnswer = ""
        questionError = nil
        generateBriefIfNeeded()
    }

    private func generateBriefIfNeeded() {
        guard !isGenerating else { return }
        guard let day = selectedDay, !day.blocks.isEmpty else { return }
        guard day.narrativeBrief?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else { return }

        let target = selectedDate
        Task {
            isGenerating = true
            defer { isGenerating = false }

            let outcome = await appState.generateJournal(for: target)
            guard Calendar.current.isDate(selectedDate, inSameDayAs: target) else { return }
            if let day = outcome.day {
                selectedDay = day
            } else {
                selectedDay = await appState.journalManager.journalAsync(on: target)
            }
        }
    }
}

// Journal shared views — see JournalSharedViews.swift

// MARK: - Pro Tab

struct ProBadge: View {
    var body: some View {
        Text("PRO")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.30, green: 0.56, blue: 0.96),
                            Color(red: 0.20, green: 0.72, blue: 0.52)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            )
    }
}

struct ProTabView: View {
    @Environment(AppState.self) private var appState
    @State private var showIntroModal = false
    @State private var walkthroughFeature: ProFeature = .cloudCleanup
    @State private var lastHandledWalkthroughToken = 0
    @State private var isRestoringAccess = false

    private var isLoggedIn: Bool { appState.authManager.isLoggedIn }
    private var subscription: SubscriptionAccessSnapshot { appState.subscriptionAccess.snapshot }
    private var hasCloudAccess: Bool { subscription.hasUnlimitedAccess }
    private var hasDailyFreeAccess: Bool { subscription.hasDailyFreeAccess }
    private var isFeatureAvailable: Bool { subscription.isFeatureAvailable }

    var body: some View {
        SettingsPage(title: "Subscription") {
                if isLoggedIn {
                    SettingsCardSection("Plan") {
                        SettingsValueRow("Current plan") {
                            Text(subscription.entitlement.planLabel)
                                .foregroundStyle(.secondary)
                        }

                        if hasDailyFreeAccess {
                            SettingsRowDivider()
                            SettingsValueRow("Free Pro uses") {
                                Text(subscription.dailyFreeUses.remainingText)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        SettingsRowDivider()
                        if hasCloudAccess {
                            SettingsSectionBody {
                                HStack {
                                    Spacer(minLength: 0)
                                    Button("Manage billing") {
                                        appState.openAccountBillingPage(source: "pro_tab")
                                    }
                                }
                            }
                        } else {
                            SettingsSectionBody {
                                HStack(alignment: .center, spacing: 12) {
                                    Text(subscription.proCTA.message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Button(subscription.proCTA.buttonLabel) {
                                        appState.analyticsManager.capture("pro_tab_primary_cta_clicked", properties: [
                                            "tier": subscription.entitlement.rawTier,
                                            "has_used_trial": subscription.hasUsedTrial
                                        ])
                                        appState.presentBillingCheckout(source: .proTab)
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                            }
                        }

                        SettingsRowDivider()
                        SettingsSectionBody {
                            HStack {
                                Spacer(minLength: 0)
                                Button {
                                    isRestoringAccess = true
                                    Task {
                                        await appState.convexClient.syncStatus()
                                        appState.refreshPremiumFeatureAccess()
                                        isRestoringAccess = false
                                    }
                                } label: {
                                    Text(isRestoringAccess ? "Refreshing..." : "Refresh subscription")
                                }
                                .disabled(isRestoringAccess)
                            }
                        }
                    }
                    .id(SettingsAnchor.proHero)
                } else {
                    SettingsCardSection("Sign In") {
                        SettingsSectionBody {
                            Text("Sign in to start a trial or use the free daily allowance on an existing account.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let sessionExpiredMessage = appState.authManager.sessionExpiredMessage {
                            SettingsRowDivider()
                            SettingsSectionBody {
                                Text(sessionExpiredMessage)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        SettingsRowDivider()
                        SettingsSectionBody {
                            HStack(spacing: 10) {
                                Button("Start 7-day trial") {
                                    appState.analyticsManager.capture("pro_tab_signed_out_trial_clicked")
                                    appState.initiateTrialLogin(source: .proTab)
                                }
                                .buttonStyle(.borderedProminent)

                                Button("Sign in to an existing account") {
                                    appState.analyticsManager.capture("pro_tab_existing_account_clicked")
                                    appState.initiateLogin(source: "pro_tab_existing")
                                }
                            }
                        }
                    }
                    .id(SettingsAnchor.proHero)
                }

                SettingsCardSection("Features", footer: "+ more voted and discussed in our Discord.") {
                    SettingsSectionBody {
                        Button {
                            showWalkthrough(startingAt: .cloudCleanup)
                        } label: {
                            Label("How Pro features work", systemImage: "questionmark.circle")
                        }
                    }

                    SettingsRowDivider()
                    SettingsSectionBody {
                    featureList
                    }
                }
                .id(SettingsAnchor.proFeatures)

        }
        .overlay {
            Group {
                if showIntroModal {
                    ProIntroModal(
                        isPresented: $showIntroModal,
                        selectedFeature: $walkthroughFeature
                    )
                    .transition(.opacity)
                }
            }
        }
        .task {
            guard isLoggedIn else { return }
            await appState.convexClient.syncStatus()
        }
        .task(id: appState.authManager.userId) {
            guard isLoggedIn else { return }
            await appState.convexClient.syncStatus()
        }
        .onAppear {
            handleExternalWalkthroughTriggerIfNeeded()

            if !showIntroModal, !appState.settingsManager.proIntroSeen {
                appState.settingsManager.proIntroSeen = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    showWalkthrough(startingAt: .cloudCleanup)
                }
            }
        }
        .onChange(of: appState.proWalkthroughPresentationToken) { _, _ in
            handleExternalWalkthroughTriggerIfNeeded()
        }
    }

    private var howItWorksButtonRow: some View {
        HStack {
            Spacer()

            Button {
                showWalkthrough(startingAt: .cloudCleanup)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 12, weight: .medium))
                    Text("How it works")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }
    }

    // MARK: - Hero

    private var proHero: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        RadialGradient(
                            colors: [
                                SettingsPalette.semanticBlue.opacity(0.15),
                                SettingsPalette.semanticBlue.opacity(0)
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: 50
                        )
                    )
                    .frame(width: 96, height: 96)

                if let appIcon = NSApplication.shared.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
                }
            }

            VStack(spacing: 6) {
                Text("Resonant Pro")
                    .font(.system(size: 24, weight: .bold, design: .rounded))

                Text("Cloud-powered dictation, AI summaries, and more")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            if isLoggedIn && hasCloudAccess {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(red: 0.20, green: 0.72, blue: 0.52))
                        .frame(width: 7, height: 7)
                    Text(subscription.heroStatusLabel ?? "Active")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(red: 0.20, green: 0.72, blue: 0.52))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color(red: 0.20, green: 0.72, blue: 0.52).opacity(0.12))
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    // MARK: - Status bar

    private var proStatusBar: some View {
        HStack(spacing: 16) {
            proStatItem(
                label: "Plan",
                value: subscription.entitlement.planLabel
            )

            if hasDailyFreeAccess {
                proDivider
                proStatItem(
                    label: "Free Pro uses",
                    value: subscription.dailyFreeUses.remainingText
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.cardGradient)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.26), lineWidth: 1)
        )
    }

    private func proStatItem(label: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
        }
    }

    private var proDivider: some View {
        Rectangle()
            .fill(SettingsPalette.border.opacity(0.3))
            .frame(width: 1, height: 28)
    }

    private func showWalkthrough(startingAt feature: ProFeature) {
        appState.proWalkthroughFeature = feature
        walkthroughFeature = feature
        showIntroModal = true
    }

    private func handleExternalWalkthroughTriggerIfNeeded() {
        let token = appState.proWalkthroughPresentationToken
        guard token > 0, token != lastHandledWalkthroughToken else { return }
        lastHandledWalkthroughToken = token
        showWalkthrough(startingAt: appState.proWalkthroughFeature)
    }

    // MARK: - CTA

    private var proCTA: some View {
        let cta = subscription.proCTA

        return VStack(spacing: 14) {
            Text(cta.message)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            ProCTAButton(label: cta.buttonLabel) {
                appState.analyticsManager.capture("pro_tab_primary_cta_clicked", properties: [
                    "tier": subscription.entitlement.rawTier,
                    "has_used_trial": subscription.hasUsedTrial
                ])
                appState.presentBillingCheckout(source: .proTab)
            }

            Button {
                isRestoringAccess = true
                Task {
                    await appState.convexClient.syncStatus()
                    appState.refreshPremiumFeatureAccess()
                    isRestoringAccess = false
                }
            } label: {
                if isRestoringAccess {
                    Text("Checking…")
                } else {
                    Text("Already subscribed? Restore access")
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .disabled(isRestoringAccess)
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(SettingsPalette.cardGradient)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.26), lineWidth: 1)
        )
        .shadow(color: SettingsPalette.subtleShadow, radius: 14, x: 0, y: 8)
    }

    // MARK: - Sign in

    private var signInCard: some View {
        VStack(spacing: 12) {
            Text(SubscriptionTrialCopy.signedOutProTitle)
                .font(.system(size: 13, weight: .medium))

            Text("Sign in to start your trial or use the free daily allowance on an existing account.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let sessionExpiredMessage = appState.authManager.sessionExpiredMessage {
                Text(sessionExpiredMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Button("Start 7-day trial") {
                appState.analyticsManager.capture("pro_tab_signed_out_trial_clicked")
                appState.initiateTrialLogin(source: .proTab)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            Button("Sign in to an existing account") {
                appState.analyticsManager.capture("pro_tab_existing_account_clicked")
                appState.initiateLogin(source: "pro_tab_existing")
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(SettingsPalette.cardGradient)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.26), lineWidth: 1)
        )
    }

    // MARK: - Feature grid

    private var featureGrid: some View {
        featureList
    }

    private var featureList: some View {
        @Bindable var settings = appState.settingsManager

        return VStack(spacing: 0) {
            ForEach(Array(ProFeature.all.enumerated()), id: \.element.id) { index, feature in
                ProFeatureRow(
                    feature: feature,
                    isAvailable: isAvailable(feature),
                    binding: featureBinding(for: feature, settings: settings),
                    overrideNote: overrideNote(for: feature, settings: settings)
                )

                if index < ProFeature.all.count - 1 {
                    Divider()
                        .padding(.leading, 52)
                }
            }
        }
    }

    /// Cloud cleanup is skipped outright while the mic stays warm
    /// (`DictationCleanupPipeline` returns before it reads the toggle), so the
    /// row has to say so rather than showing a switch that does nothing.
    private func overrideNote(for feature: ProFeature, settings: SettingsManager) -> String? {
        switch feature {
        case .cloudCleanup where settings.lowLatencyMode:
            "Paused while Instant-on microphone is enabled because cloud cleanup adds a network round-trip."
        default:
            nil
        }
    }

    private func featureBinding(for feature: ProFeature, settings: SettingsManager) -> Binding<Bool>? {
        switch feature {
        case .cloudCleanup:
            Binding(
                get: { settings.cloudProcessingEnabled },
                set: { settings.cloudProcessingEnabled = $0 }
            )
        case .selectionTransform:
            Binding(
                get: { settings.selectionTransformEnabled },
                set: { settings.selectionTransformEnabled = $0 }
            )
        case .journalSummaries:
            Binding(
                get: { settings.journalSummarizationEnabled },
                set: { settings.journalSummarizationEnabled = $0 }
            )
        case .meetingSummaries:
            Binding(
                get: { settings.meetingSummarizationEnabled },
                set: { settings.meetingSummarizationEnabled = $0 }
            )
        case .meetingWebhook:
            Binding(
                get: { settings.meetingWebhookEnabled },
                set: { settings.meetingWebhookEnabled = $0 }
            )
        case .memoDistillation, .cloudSync, .cohereModel:
            nil
        }
    }

    private func isAvailable(_ feature: ProFeature) -> Bool {
        isFeatureAvailable
    }

    // MARK: - Bring your own key

    /*
    private var byokSection: some View {
        @Bindable var settings = appState.settingsManager
        return BYOKSection(settings: settings)
    }
    */
}

/*
private struct BYOKSection: View {
    @Bindable var settings: SettingsManager
    @State private var draftKey: String = ""
    @State private var showSaved = false

    private var hasStoredKey: Bool { !settings.byokAPIKey.isEmpty }
    private var trimmedDraft: String { draftKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("BRING YOUR OWN KEY")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.7)
                Text("Beta")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color(red: 0.30, green: 0.56, blue: 0.96)))
            }
            .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Route Pro features through your own key")
                            .font(.system(size: 13, weight: .medium))
                        Text("Billed by the provider, not us. Stored in your Keychain — never synced.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: $settings.byokEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                }

                if settings.byokEnabled {
                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Text("Provider")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 72, alignment: .leading)
                            Picker("", selection: $settings.byokProvider) {
                                ForEach(BYOKProvider.allCases, id: \.self) { provider in
                                    Text(provider.displayName).tag(provider)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                        }

                        HStack(alignment: .center, spacing: 10) {
                            Text("API key")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 72, alignment: .leading)
                            SecureField(hasStoredKey ? "•••• stored" : settings.byokProvider.keyPlaceholder, text: $draftKey)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            if hasStoredKey && trimmedDraft.isEmpty {
                                Button("Remove") {
                                    settings.byokAPIKey = ""
                                    draftKey = ""
                                }
                                .controlSize(.small)
                            } else {
                                Button(showSaved ? "Saved" : "Save") {
                                    settings.byokAPIKey = trimmedDraft
                                    draftKey = ""
                                    showSaved = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                        showSaved = false
                                    }
                                }
                                .controlSize(.small)
                                .disabled(trimmedDraft.isEmpty)
                            }
                        }

                        HStack(spacing: 4) {
                            Spacer(minLength: 0)
                            Link(destination: settings.byokProvider.consoleURL) {
                                HStack(spacing: 3) {
                                    Text("Get a \(settings.byokProvider.displayName) key")
                                    Image(systemName: "arrow.up.right")
                                }
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                            }
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(SettingsPalette.cardGradient)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.26), lineWidth: 1)
            )
            .shadow(color: SettingsPalette.subtleShadow, radius: 14, x: 0, y: 8)
        }
    }
}
*/

private struct ProFeatureRow: View {
    let feature: ProFeature
    let isAvailable: Bool
    let binding: Binding<Bool>?
    /// Set when another setting neutralizes this feature while its own toggle
    /// reads on, so the row states the override instead of quietly lying.
    var overrideNote: String? = nil

    @State private var isHovered = false

    private var activeOverrideNote: String? {
        guard isAvailable, binding?.wrappedValue == true else { return nil }
        return overrideNote
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isAvailable
                            ? AnyShapeStyle(ResonantBrand.green.opacity(0.12))
                            : AnyShapeStyle(Color.secondary.opacity(0.08))
                    )
                    .frame(width: 34, height: 34)

                Image(systemName: feature.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isAvailable ? ResonantBrand.green : .secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title)
                    .font(.system(size: 13, weight: .medium))

                Text(feature.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                if let activeOverrideNote {
                    Label(activeOverrideNote, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.semanticAmber)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            if let binding {
                Toggle("", isOn: binding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!isAvailable)
                    .controlSize(.small)
            } else {
                if isAvailable {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Color(red: 0.20, green: 0.72, blue: 0.52))
                } else {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? SettingsPalette.accentFill : .clear)
        )
        .onHover { isHovered = $0 }
    }
}

private struct ProCTAButton: View {
    let label: String
    let action: () -> Void

    @State private var isHovered = false

    private static let cornerRadius: CGFloat = 14

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 13, weight: .semibold))
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 24)
            .padding(.vertical, 11)
            .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .fill(ResonantBrand.greenFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .stroke(Color.white.opacity(isHovered ? 0.25 : 0.14), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Pro Intro Modal

private struct ProIntroModal: View {
    @Binding var isPresented: Bool
    @Binding var selectedFeature: ProFeature

    private let accent = SettingsPalette.semanticBlue
    private let features = ProFeature.all

    private var selectedIndex: Int {
        features.firstIndex(of: selectedFeature) ?? 0
    }

    private var isFirstFeature: Bool {
        selectedIndex == 0
    }

    private var isLastFeature: Bool {
        selectedIndex == features.count - 1
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }

            VStack(spacing: 0) {
                header
                Divider().opacity(0.5)
                content
            }
            .frame(width: 420)
            .frame(maxHeight: 460)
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
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
                Text("Pro features")
                    .font(.system(size: 14, weight: .semibold))
            }

            Spacer()

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(SettingsPalette.elevatedBackground))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(SettingsPalette.elevatedBackground.opacity(0.6))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            featureTabs

            ZStack {
                ProFeatureVisualization(feature: selectedFeature)
                    .id(selectedFeature.id)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        )
                    )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(selectedFeature.title)
                    .font(.system(size: 15, weight: .semibold))

                Text(selectedFeature.walkthroughDescription)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button {
                    step(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.bordered)
                .disabled(isFirstFeature)

                Spacer()

                Text("\(selectedIndex + 1) / \(features.count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)

                Spacer()

                Button {
                    if isLastFeature {
                        dismiss()
                    } else {
                        step(by: 1)
                    }
                } label: {
                    Text(isLastFeature ? "Done" : "Next")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }

    private var featureTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(features) { feature in
                    Button {
                        selectedFeature = feature
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: feature.icon)
                                .font(.system(size: 10, weight: .semibold))
                            Text(feature.shortTitle)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(feature == selectedFeature ? .white : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .contentShape(Capsule())
                        .background(
                            Capsule()
                                .fill(feature == selectedFeature ? accent : SettingsPalette.elevatedBackground)
                        )
                        .overlay(
                            Capsule()
                                .stroke(
                                    feature == selectedFeature
                                        ? accent.opacity(0.2)
                                        : SettingsPalette.border.opacity(0.35),
                                    lineWidth: 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                    }
                }
            }
        }
    }

    private func step(by delta: Int) {
        let nextIndex = min(max(selectedIndex + delta, 0), features.count - 1)
        selectedFeature = features[nextIndex]
    }

    private func dismiss() {
        isPresented = false
    }
}

private struct ProFeatureVisualization: View {
    let feature: ProFeature

    private let accent = SettingsPalette.semanticBlue

    var body: some View {
        Group {
            switch feature {
            case .cloudCleanup:
                cloudCleanupPreview
            case .selectionTransform:
                selectionTransformPreview
            case .journalSummaries:
                journalSummaryPreview
            case .memoDistillation:
                memoDistillationPreview
            case .cloudSync:
                cloudSyncPreview
            case .meetingSummaries:
                meetingSummaryPreview
            case .cohereModel:
                cohereModelPreview
            case .meetingWebhook:
                meetingWebhookPreview
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
    }

    private var cloudSyncPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.and.arrow.up.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("CloudSync")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("Pro")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(accent.opacity(0.12))
                        )
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    ProWalkthroughBullet(text: "Dictations, memos, and meetings upload after consent.")
                    ProWalkthroughBullet(text: "Your account can search synced workspace text.")
                    ProWalkthroughBullet(text: "Pause sync or delete cloud data anytime.")
                }
            }
        }
    }

    private var cloudCleanupPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                Text("hi sarah just following up on the api timeline can you send the latest estimate by friday")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .strikethrough(color: .secondary.opacity(0.4))

                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Cloud cleanup")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                }

                Text("Hi Sarah, just following up on the API timeline. Could you send the latest estimate by Friday?")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var selectionTransformPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                ProWalkthroughTextLine(text: "But we can still ship the beta on time if we keep scope small.", highlighted: true)

                HStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("\"Make this shorter and warmer\"")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                }

                Text("We can keep this tight and ship the beta on time.")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
            }
        }
    }

    private var journalSummaryPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProWalkthroughMiniEntry(time: "09:12", title: "Linear triage")
                    ProWalkthroughMiniEntry(time: "11:40", title: "Website pass")
                    ProWalkthroughMiniEntry(time: "15:05", title: "Team recap")
                }

                Divider()

                HStack(spacing: 6) {
                    Image(systemName: "book.closed.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Closed onboarding copy, worked through launch blockers, and wrapped with a team recap.")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var meetingSummaryPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.wave.2.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Standup with design")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("28m")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.tertiary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("TL;DR")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .tracking(0.6)
                    Text("Aligned on the new onboarding flow; design ships Friday, eng wires up the data hooks next week.")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Text("ACTION ITEMS")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .tracking(0.6)
                    ProWalkthroughBullet(text: "Sarah: ship the trial paywall mock by Friday.")
                    ProWalkthroughBullet(text: "Send recap to investors before EOD.")
                }
            }
        }
    }

    private var cohereModelPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("Pro transcription")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("Local + Cloud")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                }

                Text("Choose Cohere for local accuracy or Deepgram Nova-3 for cloud transcription in meetings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                Text("LANGUAGES")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.6)

                let languages = [
                    "English", "Spanish", "French", "German",
                    "Italian", "Portuguese", "Japanese", "Korean",
                    "Chinese", "Arabic", "Hindi", "+3 more"
                ]
                VStack(spacing: 4) {
                    ForEach(Array(stride(from: 0, to: languages.count, by: 4)), id: \.self) { rowStart in
                        HStack(spacing: 4) {
                            ForEach(rowStart..<min(rowStart + 4, languages.count), id: \.self) { idx in
                                let language = languages[idx]
                                Text(language)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(language.hasPrefix("+") ? accent : .secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(SettingsPalette.infoFill.opacity(0.6))
                                    )
                            }
                        }
                    }
                }
            }
        }
    }

    private var meetingWebhookPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.forward.app.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("POST https://hooks.zapier.com/...")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    webhookEventRow(label: "meeting.started", color: Color(red: 0.30, green: 0.56, blue: 0.96))
                    webhookEventRow(label: "meeting.completed", color: Color(red: 0.20, green: 0.72, blue: 0.52))
                    webhookEventRow(label: "summary.ready", color: Color(red: 0.96, green: 0.62, blue: 0.30))
                }

                HStack(spacing: 4) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Text("HMAC-signed when a secret is set")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func webhookEventRow(label: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text("200 OK")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
    }

    private var memoDistillationPreview: some View {
        ProWalkthroughSurface {
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SettingsPalette.infoFill)
                    .frame(height: 28)
                    .overlay(
                        HStack(spacing: 3) {
                            ForEach(0..<14, id: \.self) { index in
                                Capsule()
                                    .fill(accent.opacity(index.isMultiple(of: 3) ? 0.9 : 0.4))
                                    .frame(width: 3, height: CGFloat((index % 5) + 8))
                            }
                        }
                    )

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    ProWalkthroughBullet(text: "Send the investor recap today.")
                    ProWalkthroughBullet(text: "Tighten the onboarding paywall copy.")
                    ProWalkthroughBullet(text: "Follow up with design on the trial screen.")
                }
            }
        }
    }

}

private struct ProWalkthroughSurface<Content: View>: View {
    let padding: CGFloat
    @ViewBuilder let content: Content

    init(
        padding: CGFloat = 16,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(SettingsPalette.elevatedBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: SettingsPalette.subtleShadow, radius: 10, x: 0, y: 4)
    }
}

private struct ProWalkthroughMiniEntry: View {
    let time: String
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(time)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}


private struct ProWalkthroughTextLine: View {
    let text: String
    let highlighted: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(highlighted ? SettingsPalette.infoFill : SettingsPalette.mutedCardBackground.opacity(0.45))
            )
    }
}


private struct ProWalkthroughBullet: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(SettingsPalette.infoText)
                .frame(width: 6, height: 6)
                .padding(.top, 5)

            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}


private func triggerUsageHint(
    mode: HotkeyMode,
    trigger: HotkeyTrigger,
    holdLockEnabled: Bool,
    doubleTapLockEnabled: Bool
) -> String {
    let triggerName = trigger == .fn ? "fn" : trigger.displayName
    switch mode {
    case .hold:
        var lockMethods: [String] = []
        if holdLockEnabled {
            lockMethods.append("\(triggerName) + Spacebar")
        }
        if doubleTapLockEnabled {
            lockMethods.append("double-tap \(triggerName)")
        }
        if lockMethods.isEmpty {
            return "Hold \(triggerName), speak, release. Memos: \(triggerName) + Control."
        }
        let lockSummary = lockMethods.joined(separator: " or ")
        return "Hold \(triggerName), speak, release. Lock: \(lockSummary). Stop a locked recording: tap \(triggerName). Memos: \(triggerName) + Control."
    case .toggle:
        if holdLockEnabled {
            return "Tap \(triggerName) to start, tap again to stop. Memos: hold \(triggerName) + Control (add Spacebar to lock)."
        }
        return "Tap \(triggerName) to start, tap again to stop. Memos: hold \(triggerName) + Control."
    }
}

struct HotkeyShortcutsLegendCard: View {
    let mode: HotkeyMode
    let triggerKeycap: String
    let holdLockEnabled: Bool
    let doubleTapLockEnabled: Bool
    let commandShortcutEnabled: Bool

    struct ShortcutRow: Identifiable, Equatable, Sendable {
        let id: String
        let action: String
        let prefix: String?
        let keys: [String]
    }

    nonisolated static func shortcutRows(
        mode: HotkeyMode,
        triggerKeycap: String,
        holdLockEnabled: Bool,
        doubleTapLockEnabled: Bool,
        commandShortcutEnabled: Bool
    ) -> [ShortcutRow] {
        var items: [ShortcutRow] = []
        switch mode {
        case .hold:
            items.append(ShortcutRow(id: "dictate", action: "Dictate", prefix: "Hold", keys: [triggerKeycap]))
            if holdLockEnabled {
                items.append(ShortcutRow(id: "lock-space", action: "Hands-free", prefix: nil, keys: [triggerKeycap, "Space"]))
            }
            if doubleTapLockEnabled {
                items.append(ShortcutRow(id: "lock-double-tap", action: "Hands-free", prefix: "Double-tap", keys: [triggerKeycap]))
            }
        case .toggle:
            items.append(ShortcutRow(id: "dictate", action: "Dictate (hands-free)", prefix: "Tap", keys: [triggerKeycap]))
        }
        items.append(ShortcutRow(id: "memo", action: "Memo", prefix: nil, keys: [triggerKeycap, "⌃ Control"]))
        if holdLockEnabled {
            items.append(ShortcutRow(id: "memo-lock", action: "Hands-free memo", prefix: nil, keys: [triggerKeycap, "⌃ Control", "Space"]))
        }
        if commandShortcutEnabled {
            items.append(ShortcutRow(id: "command", action: "Command", prefix: nil, keys: ["fn", "⇧ Shift"]))
        }
        return items
    }

    private var rows: [ShortcutRow] {
        Self.shortcutRows(
            mode: mode,
            triggerKeycap: triggerKeycap,
            holdLockEnabled: holdLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled,
            commandShortcutEnabled: commandShortcutEnabled
        )
    }

    var body: some View {
        let items = rows
        SettingsCardSection("Shortcuts") {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    SettingsRowDivider()
                }
                HStack(spacing: 12) {
                    Text(item.action)
                        .font(SettingsTypography.body)
                        .foregroundStyle(.primary)

                    Spacer(minLength: 12)

                    HStack(spacing: 5) {
                        if let prefix = item.prefix {
                            Text(prefix)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(item.keys.enumerated()), id: \.offset) { keyIndex, key in
                            if keyIndex > 0 {
                                Text("+")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Text(key)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .frame(minWidth: 26, minHeight: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(SettingsPalette.elevatedBackground)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(SettingsPalette.border, lineWidth: 1)
                                )
                        }
                    }
                }
                .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                .padding(.vertical, 10)
            }
        }
    }
}

struct DictationTabView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var settings = appState.settingsManager
        let hotkeyDiagnostics = HotkeyDiagnostics.current()
        let triggerName = settings.hotkeyTrigger == .fn ? "fn" : settings.hotkeyTrigger.displayName
        let triggerKeycap = settings.hotkeyTrigger == .fn ? "fn" : settings.hotkeyTrigger.shortName
        let hasHardwareNotch = appState.notchWindowManager?.currentTargetScreenHasHardwareNotch
            ?? NotchWindowManager.targetScreenHasHardwareNotch(pinnedDisplayId: settings.pinnedDisplayId)
        let reconfigureHotkey = {
            appState.hotkeyManager.reconfigure(
                triggers: settings.hotkeyTriggers,
                mode: settings.hotkeyMode,
                holdToTalkLockEnabled: settings.hotkeyHoldLockEnabled,
                doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled
            )
        }

        let hotkeyWarnings: [HotkeyTrigger: String] = {
            guard let reason = hotkeyDiagnostics.fnFallbackReason else { return [:] }
            return [.fn: "\(reason) Right Option usually works better on this Mac."]
        }()

        SettingsPage(title: "Dictation") {
            SettingsCardSection(
                "Trigger",
                footer: triggerUsageHint(
                    mode: settings.hotkeyMode,
                    trigger: settings.hotkeyTrigger,
                    holdLockEnabled: settings.hotkeyHoldLockEnabled,
                    doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled
                )
            ) {
                SettingsValueRow("Key") {
                    HotkeyRecorderView(
                        trigger: $settings.hotkeyTrigger,
                        alternateTriggers: $settings.hotkeyAlternateTriggers,
                        warningsByTrigger: hotkeyWarnings,
                        onChange: { _, _ in
                            reconfigureHotkey()
                        }
                    )
                }

                SettingsRowDivider()
                SettingsValueRow("Mode") {
                    HotkeyModePicker(mode: $settings.hotkeyMode) {
                        reconfigureHotkey()
                    }
                    .frame(width: 360)
                }
                .accessibilityLabel("Start and stop")

                SettingsRowDivider()
                SettingsToggleRow(
                    settings.hotkeyMode == .hold ? "Lock hold-to-talk" : "Lock memo with Spacebar",
                    detail: settings.hotkeyMode == .hold
                        ? "Press \(triggerName) + Spacebar to keep recording after you release; tap \(triggerName) to stop."
                        : "While holding \(triggerName) + Control for a memo, tap Spacebar to keep recording after you release; tap \(triggerName) to stop.",
                    isOn: $settings.hotkeyHoldLockEnabled
                )
                .onChange(of: settings.hotkeyHoldLockEnabled) { _, _ in
                    reconfigureHotkey()
                }

                if settings.hotkeyMode == .hold {
                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Double-tap \(triggerName) for hands-free",
                        detail: "Tap \(triggerName) twice to start dictating without holding. Tap \(triggerName) again to stop.",
                        isOn: $settings.hotkeyDoubleTapLockEnabled
                    )
                    .onChange(of: settings.hotkeyDoubleTapLockEnabled) { _, newValue in
                        appState.hotkeyManager.setDoubleTapLockEnabled(newValue)
                    }
                }

                SettingsRowDivider()
                SettingsValueRow(
                    "Backup key",
                    detail: "Optional alternates that do the same thing."
                ) {
                    HotkeyAlternateTriggersEditor(
                        trigger: $settings.hotkeyTrigger,
                        alternateTriggers: $settings.hotkeyAlternateTriggers,
                        onChange: { _, _ in
                            reconfigureHotkey()
                        }
                    )
                }
            }
            .id(SettingsAnchor.dictationHotkey)

            HotkeyShortcutsLegendCard(
                mode: settings.hotkeyMode,
                triggerKeycap: triggerKeycap,
                holdLockEnabled: settings.hotkeyHoldLockEnabled,
                doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled,
                commandShortcutEnabled: settings.isCommandShortcutAvailable
            )

            SettingsCardSection("Indicator") {
                SettingsPickerRow(
                    "Show dictation",
                    detail: "Meetings stay at the top of the screen.",
                    selection: $settings.dictationIndicatorAtBottom,
                    presentation: .segmented,
                    controlWidth: 380
                ) {
                    Text(hasHardwareNotch ? "In the notch" : "At the top of the screen").tag(false)
                    Text("At the bottom of the screen").tag(true)
                }
            }
            .id(SettingsAnchor.dictationIndicator)

            if AppFeatureVisibility.dispatch {
                SettingsCardSection(
                    "Dispatch",
                    footer: "When cloud fallback is off, Dispatch only runs local actions it can resolve immediately."
                ) {
                    SettingsToggleRow(
                        "Voice commands with Fn + Shift",
                        detail: "Hold Fn + Shift to speak a command, then release to run it.",
                        isOn: $settings.dispatchEnabled
                    )
                    SettingsRowDivider()
                    SettingsToggleRow("Speak command results", isOn: $settings.dispatchTTSEnabled)
                        .disabled(!settings.dispatchEnabled)
                    SettingsRowDivider()
                    SettingsToggleRow("Use cloud fallback for unknown commands", isOn: $settings.dispatchCloudFallbackEnabled)
                        .disabled(!settings.dispatchEnabled)
                }
            }

            SettingsCardSection("Output") {
                SettingsToggleRow("Copy to clipboard", isOn: $settings.copyToClipboardEnabled)
                SettingsRowDivider()
                SettingsValueRow("Paste last dictation", detail: "Recover your last dictation from any app. Never presses Enter.") {
                    KeyboardShortcuts.Recorder(for: .pasteLastDictation)
                }
                SettingsRowDivider()
                SettingsToggleRow("Auto-send (Enter after paste)", isOn: $settings.autoSendEnabled)
            }
            .id(SettingsAnchor.dictationOutput)

            MicrophoneSettingsSection()
            .id(SettingsAnchor.dictationAudio)

            TranscriptionLanguageSettingsSection(anchor: SettingsAnchor.dictationLanguage)

            SettingsCardSection("Advanced") {
                SettingsDrillInRow(
                    title: "More Dictation Settings",
                    detail: "Models and recording behavior.",
                    value: nil,
                    systemImage: SettingsTab.advanced.icon
                ) {
                    appState.selectedSettingsTab = .advanced
                }
            }
        }
    }
}

struct WritingTabView: View {
    @Environment(AppState.self) private var appState
    private let resonantWebsiteURL: URL = URL(string: EmailSignatureSupport.footerURLString) ?? AppRuntime.appEnvironment.authBaseURL()

    var body: some View {
        @Bindable var settings = appState.settingsManager

        SettingsPage(title: "Writing") {
            SettingsCardSection("Text Cleanup") {
                SettingsToggleRow("Add punctuation", isOn: $settings.autoPunctuationEnabled)
                SettingsRowDivider()
                SettingsToggleRow("Remove filler words", isOn: $settings.removeFillersEnabled)
                SettingsRowDivider()
                SettingsToggleRow("Remove false starts", isOn: $settings.removeFalseStartsEnabled)
                SettingsRowDivider()
                SettingsToggleRow("Convert spoken numbers", isOn: $settings.itnEnabled)
                SettingsRowDivider()
                SettingsToggleRow("Bullet points", isOn: $settings.bulletPointsEnabled)
            }
            .id(SettingsAnchor.writingCleanup)

            SettingsCardSection(
                "Polish",
                footer: "How much the cloud cleanup may rewrite. Verbatim keeps exactly what you said, Clean fixes mistakes without rephrasing, Polished lightly rewrites so it reads as written."
            ) {
                SettingsPickerRow(
                    "Messages",
                    detail: "Slack, iMessage, and other chat apps.",
                    selection: $settings.polishLevelChat,
                    presentation: .segmented
                ) {
                    ForEach(DictationPolishLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                SettingsRowDivider()
                SettingsPickerRow(
                    "Email",
                    detail: "Detected email compose windows.",
                    selection: $settings.polishLevelEmail,
                    presentation: .segmented
                ) {
                    ForEach(DictationPolishLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                SettingsRowDivider()
                SettingsPickerRow(
                    "Everything else",
                    detail: "Docs, notes, and other writing surfaces.",
                    selection: $settings.polishLevelOther,
                    presentation: .segmented
                ) {
                    ForEach(DictationPolishLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                SettingsRowDivider()
                SettingsPickerRow(
                    "Finishing speed",
                    detail: "Limits time spent on cloud polish. If it takes too long, dictation finishes with the best text already available.",
                    selection: $settings.dictationFinishingMode,
                    presentation: .segmented
                ) {
                    ForEach(DictationFinishingMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }
            .id(SettingsAnchor.writingPolish)

            SettingsCardSection("Selection Transform") {
                SettingsValueRow(
                    "Rewrite highlighted text",
                    detail: "Highlight any text, press your dictation key, and say what to do — like \"rewrite more formally\", \"shorten this\", or \"reformat as bullets\". Resonant transforms the selection instead of replacing it."
                ) {
                    HStack(spacing: 8) {
                        ProBadge()
                        Toggle("", isOn: $settings.selectionTransformEnabled)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(!appState.subscriptionAccess.snapshot.hasUnlimitedAccess)
                    }
                }

                if !appState.subscriptionAccess.snapshot.hasUnlimitedAccess {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Button {
                            appState.openProWalkthrough(feature: .selectionTransform, source: "writing_selection_transform")
                        } label: {
                            Label("Unlock with Resonant Pro", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                }
            }

            SettingsCardSection(
                "Email",
                footer: "The footer is added in detected email compose windows and can be turned off here."
            ) {
                SettingsTextFieldRow(
                    "Sign-off name",
                    detail: "Leave empty to use your account name.",
                    placeholder: settings.userDisplayName ?? "Account name",
                    text: Binding(
                        get: { settings.emailSignoffName ?? "" },
                        set: { settings.emailSignoffName = $0 }
                    ),
                    controlWidth: 260
                )

                SettingsRowDivider()
                SettingsToggleRow("Add Resonant footer", isOn: $settings.emailSignatureEnabled)

                if settings.emailSignatureEnabled {
                    SettingsRowDivider()
                    SettingsValueRow("Footer preview") {
                        HStack(spacing: 0) {
                            Text("Sent with ")
                                .foregroundStyle(.secondary)
                            Link("Resonant", destination: resonantWebsiteURL)
                                .foregroundStyle(Color(red: 0, green: 0, blue: 0.933))
                        }
                        .font(.caption)
                    }
                }
            }
            .id(SettingsAnchor.writingEmail)

            SettingsCardSection("Related Writing Aids") {
                SettingsDrillInRow(
                    title: "Dictionary",
                    detail: "Correct names, terms, and words Resonant mishears.",
                    value: "\(appState.dictionaryStore.allWords.count)",
                    systemImage: SettingsTab.dictionary.icon
                ) {
                    appState.selectedSettingsTab = .dictionary
                }

                SettingsRowDivider()
                SettingsDrillInRow(
                    title: "Smart Links",
                    detail: "Replace spoken phrases with links.",
                    value: "\(appState.smartLinkStore.links.count)",
                    systemImage: SettingsTab.smartLinks.icon
                ) {
                    appState.selectedSettingsTab = .smartLinks
                }

            }
            .id(SettingsAnchor.writingAids)
        }
    }
}

private struct PasteReliabilitySettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var settings = appState.settingsManager

        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionBody {
                SettingsCallout(
                    "Keep Auto unless a specific app needs a workaround. Failed attempts copy the text so it can still be pasted manually.",
                    title: "Paste reliability",
                    systemImage: "keyboard.badge.ellipsis"
                )
            }

            SettingsRowDivider()
            SettingsPickerRow(
                "Paste method",
                detail: settings.pasteDeliveryMode.detail,
                selection: $settings.pasteDeliveryMode,
                presentation: .segmented
            ) {
                ForEach(PasteDeliveryMode.settingsOrder, id: \.self) { mode in
                    Text(mode.controlLabel).tag(mode)
                }
            }

            SettingsRowDivider()
            PasteDiagnosticTestView()
        }
    }
}

private struct PasteDiagnosticTestView: View {
    @Environment(AppState.self) private var appState
    @FocusState private var isTestFieldFocused: Bool
    @State private var testFieldText = ""
    @State private var report: PasteDiagnosticReport?
    @State private var isRunning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsValueRow(
                "Paste test",
                detail: "Verify the current paste method in this field."
            ) {
                HStack(alignment: .center, spacing: 8) {
                    TextField("Paste test output", text: $testFieldText, prompt: Text("Paste test output"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(width: 220)
                        .focused($isTestFieldFocused)
                        .accessibilityLabel("Paste test field")

                    Button {
                        runTest()
                    } label: {
                        Label("Test", systemImage: "keyboard")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRunning)

                    Button {
                        testFieldText = ""
                        report = nil
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunning || testFieldText.isEmpty)
                    .help("Clear paste test")

                    if isRunning {
                        ProgressView()
                            .scaleEffect(0.65)
                            .frame(width: 16, height: 16)
                    }
                }
                .controlSize(.small)
            }

            SettingsRowDivider()
            if let report {
                SettingsSectionBody {
                    PasteDiagnosticResultView(report: report)
                }
            } else {
                SettingsSectionBody {
                    Text("Click Test to verify the current paste method in this field.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func runTest() {
        guard !isRunning else { return }

        Task { @MainActor in
            isRunning = true
            report = nil
            let marker = "Resonant paste test \(Int(Date().timeIntervalSince1970))"
            testFieldText = ""
            isTestFieldFocused = true

            try? await Task.sleep(for: .milliseconds(180))
            var diagnosticReport = await appState.runPasteDiagnosticTest(text: marker)
            try? await Task.sleep(for: .milliseconds(260))
            diagnosticReport = diagnosticReport.withInsertedIntoTestField(testFieldText.contains(marker))
            appState.recordPasteDiagnosticResult(diagnosticReport)
            report = diagnosticReport
            isRunning = false
        }
    }
}

private struct PasteDiagnosticResultView: View {
    let report: PasteDiagnosticReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                SettingsMetaPill(title: report.deliveryMode.displayName, systemImage: "arrow.triangle.2.circlepath")
                SettingsMetaPill(
                    title: report.accessibilityTrusted ? "Accessibility OK" : "Accessibility missing",
                    systemImage: report.accessibilityTrusted ? "checkmark.shield" : "exclamationmark.triangle",
                    tint: report.accessibilityTrusted ? .green : .orange
                )
                if report.secureInputActive {
                    SettingsMetaPill(title: "Secure input", systemImage: "lock.fill", tint: .orange)
                }
                if report.hasBlockingModifierFlags {
                    SettingsMetaPill(title: "Modifiers held", systemImage: "command", tint: .orange)
                }
            }
        }
        .padding(.top, 2)
    }

    private var title: String {
        if report.insertedIntoTestField == true {
            return "Paste test passed"
        }

        if report.deliverySucceeded {
            return "Paste was sent but not confirmed"
        }

        switch report.failure {
        case .accessibilityPermissionRequired, .accessibilityPermissionStale:
            return "Accessibility needs attention"
        case .secureInputActive:
            return "Secure Keyboard Entry is blocking paste"
        case .partialDelivery:
            return "Text was only partially inserted"
        case .targetActivationFailed, .noFrontmostTarget, .destinationChanged, .unsuitableFocus:
            return "No focused target"
        case .deliveryUnverified:
            return "Insertion was not verified"
        case .writeFailed:
            return "Clipboard write failed"
        case .none:
            return "Paste test failed"
        }
    }

    private var detail: String {
        if report.insertedIntoTestField == true {
            return "The current paste method inserted text into the focused test field."
        }

        switch report.failure {
        case .accessibilityPermissionStale:
            return "Remove Resonant from Accessibility settings, then add the app again from Applications."
        case .accessibilityPermissionRequired:
            return "Open Accessibility settings and enable Resonant."
        case .secureInputActive:
            return "Close password prompts or Terminal secure input sessions, then run the test again."
        case .partialDelivery:
            return "The target changed or Secure Keyboard Entry activated during direct typing. Refocus the field and try again."
        case .targetActivationFailed, .noFrontmostTarget, .destinationChanged, .unsuitableFocus:
            return "Click the test field and run the test again."
        case .deliveryUnverified:
            return "Try Clipboard or Direct typing from Paste method, then test again."
        case .writeFailed:
            return "macOS rejected the clipboard write. Try again after clearing clipboard utilities."
        case .none:
            return "The delivery call returned \(report.deliverySucceeded ? "success" : "failure"), but the test field did not receive the marker."
        }
    }

    private var icon: String {
        report.insertedIntoTestField == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var tint: Color {
        report.insertedIntoTestField == true ? .green : .orange
    }
}

struct AppearanceTabView: View {
    @Environment(AppState.self) private var appState

    private static let defaultDictationOrbHue: Double = 0.60

    private var totalWords: Int {
        appState.statsTracker.totalWords
    }

    private var currentLevel: LevelSystem.Level {
        appState.statsTracker.currentLevel
    }

    private var currentLevelIndex: Int {
        LevelSystem.levels.firstIndex(where: { $0.name == currentLevel.name }) ?? 0
    }

    private var nextLevel: LevelSystem.Level? {
        appState.statsTracker.nextLevel
    }

    private var wordsToNextLevel: Int {
        guard let nextLevel else { return 0 }
        return max(0, nextLevel.minWords - totalWords)
    }

    private var selectedOrbLevelIndex: Int? {
        let savedHue = appState.settingsManager.dictationOrbHue
        let tolerance = 0.005
        return LevelSystem.levels.firstIndex { abs($0.hue - savedHue) < tolerance }
    }

    private var isUsingDefaultOrb: Bool {
        abs(appState.settingsManager.dictationOrbHue - Self.defaultDictationOrbHue) < 0.005
    }

    var body: some View {
        @Bindable var settings = appState.settingsManager

        SettingsPage(title: "Appearance") {
            SettingsCardSection("Notch") {
                SettingsToggleRow("Hide notch completely", isOn: $settings.notchHidden)

                if !settings.notchHidden {
                    SettingsRowDivider()
                    SettingsToggleRow("Show notch when idle", isOn: $settings.notchIdleVisible)

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Show detailed recovery popups",
                        detail: "Issue-style warnings when auto-paste falls back to clipboard.",
                        isOn: $settings.recoverableDictationIssueNoticesEnabled
                    )

                    SettingsRowDivider()
                    SettingsPickerRow(
                        "Active view",
                        detail: "Minimal keeps live dictation in one row. Expanded uses the full panel.",
                        selection: $settings.overlayMode
                    ) {
                        ForEach(OverlayMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }
            }
            .id(SettingsAnchor.appearanceNotch)

            SettingsCardSection("Notch Orb") {
                AppearanceOrbStyledRow(
                    currentLevel: currentLevel,
                    nextLevel: nextLevel,
                    totalWords: totalWords,
                    levelProgress: appState.statsTracker.levelProgress,
                    wordsToNextLevel: wordsToNextLevel,
                    selectedOrbHue: settings.dictationOrbHue,
                    selectedOrbLevelIndex: selectedOrbLevelIndex,
                    isUsingDefaultOrb: isUsingDefaultOrb,
                    currentLevelIndex: currentLevelIndex,
                    onResetToDefault: {
                        settings.dictationOrbHue = Self.defaultDictationOrbHue
                    },
                    onSelectLevel: { level in
                        settings.dictationOrbHue = level.hue
                    }
                )
            }

            SettingsCardSection("Feedback Sounds") {
                SettingsToggleRow("Enable sounds", isOn: $settings.soundsEnabled)
                if settings.soundsEnabled {
                    SettingsRowDivider()
                    SettingsSliderRow("Volume", value: $settings.soundsVolume, in: 0...1, controlWidth: 260)
                }
            }
            .id(SettingsAnchor.appearanceSound)
        }
    }
}

private struct AppearanceOrbStyledRow: View {
    let currentLevel: LevelSystem.Level
    let nextLevel: LevelSystem.Level?
    let totalWords: Int
    let levelProgress: Double
    let wordsToNextLevel: Int
    let selectedOrbHue: Double
    let selectedOrbLevelIndex: Int?
    let isUsingDefaultOrb: Bool
    let currentLevelIndex: Int
    let onResetToDefault: () -> Void
    let onSelectLevel: (LevelSystem.Level) -> Void

    private var subtitle: String {
        if let nextLevel, wordsToNextLevel > 0 {
            return "\(currentLevel.name) · \(totalWords.formatted()) words · \(wordsToNextLevel.formatted()) to \(nextLevel.name)"
        }
        return "\(currentLevel.name) · \(totalWords.formatted()) words · all orb colors unlocked"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            AppearanceSettingIcon(systemName: "sparkles")

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Notch orb")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.primary)

                        Text(subtitle)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }

                    Spacer(minLength: 18)

                    VStack(alignment: .trailing, spacing: 6) {
                        Text("Level \(currentLevelIndex + 1) of \(LevelSystem.levels.count)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()

                        SettingsLinearProgressBar(value: levelProgress, tint: Color.appearanceHex(currentLevel.color))
                            .frame(width: 150)
                    }
                    .padding(.top, 3)
                }

                AppearanceOrbStrip(
                    selectedOrbLevelIndex: selectedOrbLevelIndex,
                    isUsingDefaultOrb: isUsingDefaultOrb,
                    currentLevelIndex: currentLevelIndex,
                    defaultHue: selectedOrbHue,
                    onResetToDefault: onResetToDefault,
                    onSelectLevel: onSelectLevel
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 18)
    }
}

private struct AppearanceSettingIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 40, height: 40)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(SettingsPalette.elevatedBackground.opacity(0.82))
            )
    }
}

private struct AppearanceOrbStrip: View {
    let selectedOrbLevelIndex: Int?
    let isUsingDefaultOrb: Bool
    let currentLevelIndex: Int
    let defaultHue: Double
    let onResetToDefault: () -> Void
    let onSelectLevel: (LevelSystem.Level) -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 7) {
            AppearanceOrbStripItem(
                hue: defaultHue,
                title: "Default",
                isUnlocked: true,
                isSelected: isUsingDefaultOrb,
                action: onResetToDefault
            )

            ForEach(Array(LevelSystem.levels.enumerated()), id: \.offset) { index, level in
                AppearanceOrbStripItem(
                    hue: level.hue,
                    title: level.name,
                    isUnlocked: index <= currentLevelIndex,
                    isSelected: !isUsingDefaultOrb && index == selectedOrbLevelIndex,
                    action: { onSelectLevel(level) }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(SettingsPalette.elevatedBackground.opacity(0.46))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.85), lineWidth: 1)
        )
    }
}

private struct AppearanceOrbStripItem: View {
    let hue: Double
    let title: String
    let isUnlocked: Bool
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: { if isUnlocked { action() } }) {
            VStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    AppearanceOrbSwatch(hue: hue, size: 38)
                        .saturation(isUnlocked ? 1 : 0)
                        .opacity(isUnlocked ? 1 : 0.46)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(isSelected ? Color.appearanceHex("#2E2E2E").opacity(0.20) : .clear, lineWidth: 1)
                        )

                    if !isUnlocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.black.opacity(0.66)))
                            .offset(x: 4, y: 4)
                    }
                }
                .help(isUnlocked ? title : "\(title) is locked")

                Circle()
                    .fill(isSelected ? Color.primary.opacity(0.55) : .clear)
                    .frame(width: 6, height: 6)
            }
        }
        .buttonStyle(.plain)
        .disabled(!isUnlocked)
    }
}

private struct AppearanceOrbSwatch: View {
    let hue: Double
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: max(8, size * 0.22), style: .continuous)
            .fill(
                RadialGradient(
                    stops: [
                        .init(color: Color(hue: hue, saturation: 0.22, brightness: 1.0), location: 0),
                        .init(color: Color(hue: hue, saturation: 0.62, brightness: 0.95), location: 0.55),
                        .init(color: Color(hue: wrappedHue(hue + 0.10), saturation: 0.70, brightness: 0.82), location: 1),
                    ],
                    center: UnitPoint(x: 0.34, y: 0.28),
                    startRadius: 0,
                    endRadius: size * 0.58
                )
            )
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: max(8, size * 0.22), style: .continuous)
                    .stroke(.white.opacity(0.35), lineWidth: 1)
            )
            .shadow(color: Color(hue: hue, saturation: 0.56, brightness: 0.82).opacity(0.26), radius: size * 0.16)
    }

    private func wrappedHue(_ h: Double) -> Double {
        let wrapped = h.truncatingRemainder(dividingBy: 1.0)
        return wrapped < 0 ? wrapped + 1.0 : wrapped
    }
}

private extension Color {
    static func appearanceHex(_ hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: .init(charactersIn: "#"))
        guard cleaned.count == 6,
              let value = UInt64(cleaned, radix: 16)
        else {
            return .gray
        }

        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

private struct TranscriptionModelSettingsSection: View {
    @Environment(AppState.self) private var appState
    let anchor: String

    var body: some View {
        SettingsCardSection("Dictation Model") {
            ForEach(Array(appState.modelRegistry.all.enumerated()), id: \.element.id) { index, model in
                if index > 0 {
                    SettingsRowDivider()
                }
                let modelIsProGated = ProGating.isProOnlyModel(id: model.id)
                let userHasPro = appState.subscriptionAccess.snapshot.hasUnlimitedAccess
                let modelIsLocked = modelIsProGated && !userHasPro

                SettingsValueRow(model.displayName, detail: model.description) {
                    HStack(spacing: 8) {
                        if let url = model.modelURL {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Image(systemName: "info.circle")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("View model on Hugging Face")
                            .frame(width: 20)
                        } else {
                            Color.clear.frame(width: 20)
                        }
                        if modelIsProGated {
                            ProBadge()
                        }

                        Spacer(minLength: 0)

                    if appState.modelRegistry.active?.id == model.id {
                        if model.isLoaded {
                            SettingsStatusPill(
                                title: "Active",
                                detail: "Ready",
                                systemImage: "checkmark.circle.fill",
                                tint: .green
                            )
                        } else if appState.modelRegistry.isDownloading {
                            VStack(alignment: .trailing, spacing: 4) {
                                ProgressView(value: appState.modelRegistry.downloadProgress)
                                    .frame(width: 120)
                                Text("\(Int((appState.modelRegistry.downloadProgress * 100).rounded()))%")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        } else {
                            // The failure was already recorded on the registry; without
                            // this the row silently reverted to "Download".
                            if let downloadError = appState.modelRegistry.downloadError {
                                Text(downloadError)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 220, alignment: .trailing)
                            }
                            Button(appState.modelRegistry.downloadError == nil ? "Download" : "Retry") {
                                Task {
                                    try? await appState.modelRegistry.prepareActive(source: .settings)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    } else if modelIsLocked {
                        Button("Unlock with Pro") {
                            appState.openProWalkthrough(feature: .cohereModel, source: "dictation_model_picker")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    } else {
                        if model.isDownloaded {
                            SettingsStatusPill(
                                title: "Downloaded",
                                systemImage: "arrow.down.circle.fill"
                            )
                        }
                        Button("Select") {
                            appState.modelRegistry.select(id: model.id)
                        }
                        .controlSize(.small)
                        .disabled(appState.modelRegistry.isDownloading)
                    }
                    }
                }
            }
        }
        .id(anchor)
    }
}

private struct TranscriptionLanguageSettingsSection: View {
    @Environment(AppState.self) private var appState
    let anchor: String

    var body: some View {
	        @Bindable var settings = appState.settingsManager

	        SettingsCardSection("Language") {
	            SettingsPickerRow("Transcription language", selection: $settings.transcriptionLanguage, controlWidth: 260) {
	                Text("Auto-detect").tag("auto")
	                Divider()
	                Text("English").tag("en")
	                Text("Swedish").tag("sv")
	                Text("Italian").tag("it")
	                Text("French").tag("fr")
	                Text("German").tag("de")
	                Text("Spanish").tag("es")
	                Text("Portuguese").tag("pt")
	                Text("Dutch").tag("nl")
	                Text("Danish").tag("da")
	                Text("Finnish").tag("fi")
	                Text("Polish").tag("pl")
	                Text("Czech").tag("cs")
	                Text("Greek").tag("el")
	                Text("Hungarian").tag("hu")
	                Text("Romanian").tag("ro")
	                Text("Turkish").tag("tr")
	                Text("Russian").tag("ru")
	                Text("Arabic").tag("ar")
	                Text("Hindi").tag("hi")
	                Text("Japanese").tag("ja")
	                Text("Korean").tag("ko")
	                Text("Chinese").tag("zh")
	                Text("Thai").tag("th")
	                Text("Vietnamese").tag("vi")
	                Text("Indonesian").tag("id")
	                Text("Malay").tag("ms")
	                Text("Filipino").tag("fil")
	                Text("Persian").tag("fa")
	                Text("Macedonian").tag("mk")
	                Text("Cantonese").tag("yue")
	            }

            SettingsRowDivider()
            SettingsSectionBody {
                LanguageSupportRow(
                    language: settings.transcriptionLanguage,
                    models: appState.modelRegistry.all,
                    activeId: appState.modelRegistry.active?.id
                )
            }

            if let activeId = appState.modelRegistry.active?.id {
                let language = settings.transcriptionLanguage
                if (activeId == "parakeet-tdt-0.6b-v3" || activeId == "parakeet-ultra-0.6b"),
                   language != "auto",
                   FluidAudioLanguageHint.map(language) == nil {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Text("Parakeet's script-aware filter doesn't cover this language; output may mix scripts. Switch to Qwen3 ASR or Cohere Transcribe for full coverage.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else if activeId == "cohere-transcribe-q8",
                          language == "auto" {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Text("Cohere Transcribe needs an explicit language; auto-detect falls back to English.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .id(anchor)
    }
}

private struct LanguageSupportRow: View {
    let language: String
    let models: [any Transcriber]
    let activeId: String?

    private func isSupported(_ model: any Transcriber) -> Bool {
        if language == "auto" {
            return model.supportsAutoLanguageDetection
        }
        return model.supportedLanguageCodes.contains(language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(language == "auto" ? "Auto-detect" : "Supports this language")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            HStack(spacing: 6) {
                ForEach(models, id: \.id) { model in
                    ModelSupportPill(
                        name: model.displayName,
                        isSupported: isSupported(model),
                        isActive: activeId == model.id
                    )
                }
            }
        }
    }
}

private struct ModelSupportPill: View {
    let name: String
    let isSupported: Bool
    let isActive: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: isSupported ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isSupported ? .green : .secondary)
            Text(name)
                .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isSupported ? .primary : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? SettingsPalette.accentFill : SettingsPalette.elevatedBackground)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(isActive ? SettingsPalette.accent : SettingsPalette.border, lineWidth: 1)
        )
        .opacity(isSupported ? 1.0 : 0.55)
    }
}

struct ModelsLanguageTabView: View {
    var body: some View {
        SettingsPage(title: "Models & Language") {
            TranscriptionModelSettingsSection(anchor: SettingsAnchor.advancedModel)
            TranscriptionLanguageSettingsSection(anchor: SettingsAnchor.advancedLanguage)
        }
    }
}

struct AdvancedTabView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var settings = appState.settingsManager

        SettingsPage(title: "Advanced") {
                SettingsCardSection("Dictation") {
                    SettingsDrillInRow(
                        title: "Models & Language",
                        detail: "Choose the speech model or pin a transcription language.",
                        value: appState.modelRegistry.active?.displayName,
                        systemImage: SettingsTab.models.icon
                    ) {
                        appState.selectedSettingsTab = .models
                        appState.settingsScrollAnchor = SettingsAnchor.advancedModel
                    }

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Hot mic",
                        detail: "Always listen for a spoken phrase that pastes everything transcribed so far.",
                        isOn: $settings.hotMicEnabled
                    )
	                    if settings.hotMicEnabled {
	                        SettingsRowDivider()
	                        SettingsTextFieldRow(
	                            "Hot word",
	                            placeholder: "e.g. paste it",
	                            text: $settings.hotWord,
	                            controlWidth: 240
	                        ) {
	                            Task {
	                                await appState.stopHotMic()
	                                await appState.startHotMic()
	                            }
	                        }
	                    }

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Pause media while recording",
                        detail: "Pauses Music, Spotify, and supported browser videos when you start recording.",
                        isOn: $settings.pauseMediaWhileRecording
                    )

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Lower system volume while recording",
                        detail: "Quiets other audio during dictation or memos so your voice comes through cleaner.",
                        isOn: $settings.duckSystemAudioWhileRecording
                    )

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Instant-on microphone",
                        detail: "Keeps the mic ready in the background for faster starts. Uses a little more battery. Your transcription quality, cleanup, and vocabulary settings still apply.",
                        isOn: $settings.lowLatencyMode
                    )

                    SettingsRowDivider()
                    SettingsToggleRow(
                        "Live transcript while dictating",
                        detail: "Shows your words in the notch as you speak. Your selected model finishes the transcript before it is pasted.",
                        isOn: $settings.liveTranscriptPreviewEnabled
                    )
	                }

                SettingsCardSection("Writing Aids") {
                    SettingsDrillInRow(
                        title: "Dictionary",
                        detail: "Correct names, terms, and words Resonant mishears.",
                        value: "\(appState.dictionaryStore.allWords.count)",
                        systemImage: SettingsTab.dictionary.icon
                    ) {
                        appState.pendingSettingsBackTarget = .advanced
                        appState.selectedSettingsTab = .dictionary
                    }

                    SettingsRowDivider()
                    SettingsDrillInRow(
                        title: "Smart Links",
                        detail: "Replace spoken phrases with links.",
                        value: "\(appState.smartLinkStore.links.count)",
                        systemImage: SettingsTab.smartLinks.icon
                    ) {
                        appState.pendingSettingsBackTarget = .advanced
                        appState.selectedSettingsTab = .smartLinks
                    }
                }

                SettingsCardSection("Integrations") {
                    SettingsDrillInRow(
                        title: "Local API",
                        detail: "Expose local workspace tools for scripts and automations.",
                        value: settings.localAPIEnabled ? "On" : "Off",
                        systemImage: SettingsTab.apiCli.icon
                    ) {
                        appState.selectedSettingsTab = .apiCli
                    }

                    SettingsRowDivider()
                    SettingsDrillInRow(
                        title: "MCP Server",
                        detail: "Connect Resonant memory to Claude, Cursor, or other MCP clients.",
                        value: settings.mcpServerEnabled ? "On" : "Off",
                        systemImage: SettingsTab.mcpServer.icon
                    ) {
                        appState.selectedSettingsTab = .mcpServer
                    }
                }

                #if DEBUG
                if SettingsTab.dispatchDebug.isAvailable {
                    SettingsCardSection("Developer") {
                        SettingsDrillInRow(
                            title: "Dispatch Debug",
                            detail: "Inspect recent command routing and learned bindings.",
                            value: nil,
                            systemImage: SettingsTab.dispatchDebug.icon
                        ) {
                            appState.selectedSettingsTab = .dispatchDebug
                        }
                    }
                }
                #endif
        }
    }
}

struct AccountTabView: View {
    @Environment(AppState.self) private var appState
    @State private var referralInvite: ReferralInvite?
    @State private var referralInviteError: String?
    /// The session (and request) whose invite is loading; another account's
    /// pending load never shows as loading, or blocks, this one.
    @State private var loadingReferralSessionID: UUID?
    @State private var loadingReferralRequestID: UUID?
    @State private var didCopyReferralInvite = false

    private var isLoadingReferralInvite: Bool {
        guard let activeSessionID = appState.authManager.activeSessionID else { return false }
        return loadingReferralSessionID == activeSessionID
    }

    private var analyticsBinding: Binding<Bool> {
        Binding(
            get: { appState.settingsManager.analyticsEnabled },
            set: { appState.setAnalyticsEnabled($0) }
        )
    }

    private var crashDiagnosticsBinding: Binding<Bool> {
        Binding(
            get: { appState.settingsManager.crashDiagnosticsEnabled },
            set: { appState.setCrashDiagnosticsEnabled($0) }
        )
    }

    private var betaTesterBinding: Binding<Bool> {
        Binding(
            get: { appState.settingsManager.betaTesterEnabled },
            set: { appState.setBetaTesterEnabled($0) }
        )
    }

    var body: some View {
        @Bindable var settings = appState.settingsManager

        SettingsPage(title: "Account") {
            if let sessionExpiredMessage = appState.authManager.sessionExpiredMessage {
                SettingsCardSection("Account") {
                    SettingsSectionBody {
                        Text(sessionExpiredMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            accountSection()
                .id(SettingsAnchor.accountIdentity)
            if appState.authManager.isLoggedIn {
                inviteSection()
            }
            generalSection(
                launchAtLogin: $settings.launchAtLogin,
                showInDock: $settings.showInDock
            )
                .id(SettingsAnchor.accountGeneral)
            betaSection(betaTesterEnabled: betaTesterBinding)
                .id(SettingsAnchor.accountBeta)
            gettingStartedSection()
                .id(SettingsAnchor.accountOnboarding)
            diagnosticsSection(
                crashDiagnosticsEnabled: crashDiagnosticsBinding,
                analyticsEnabled: analyticsBinding
            )
            .id(SettingsAnchor.accountDiagnostics)

            if appState.authManager.isLoggedIn {
                signOutSection()
                    .id(SettingsAnchor.accountSignOut)
            }
        }
        .task(id: appState.authManager.activeSessionID) {
            // A new session (even the same user again) starts from nothing:
            // the previous session's invite and errors never carry over.
            referralInvite = nil
            referralInviteError = nil
            didCopyReferralInvite = false
            guard appState.authManager.isLoggedIn,
                  let targetSessionID = appState.authManager.activeSessionID else {
                loadingReferralSessionID = nil
                loadingReferralRequestID = nil
                return
            }
            if appState.authManager.userAvatarURL == nil {
                await appState.authManager.refreshUserProfile()
            }
            guard appState.authManager.activeSessionID == targetSessionID else { return }
            appState.syncProfileAvatar()
            await appState.convexClient.syncStatus()
            guard appState.authManager.activeSessionID == targetSessionID else { return }
            await loadReferralInvite(for: targetSessionID)
        }
    }

    @ViewBuilder
    private func accountSection() -> some View {
        SettingsCardSection("Resonant", footer: "Everything runs locally on your Mac. No account, sign-in, or subscription is required.") {
            SettingsValueRow("Edition") {
                Text("Free, Offline & Open Source")
                    .foregroundStyle(.secondary)
            }
            SettingsRowDivider()
            SettingsValueRow("Local vault") {
                Button("Reveal in Finder") {
                    _ = NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: AppSupportPaths.resonantRoot().path)
                }
            }
        }
    }

    private var profilePhotoSourceSubtitle: String {
        switch appState.profileAvatarManager.source {
        case .custom:
            return "Custom photo · \(ProfileAvatarManager.recommendedPixelSize) × \(ProfileAvatarManager.recommendedPixelSize) px"
        case .provider:
            return ProfileAvatarManager.providerLabel(for: appState.authManager.userAvatarURL)
        case .initials:
            return "Using account initials"
        }
    }

    private func profilePhotoSection() -> some View {
        SettingsSectionBody {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 14) {
                    ProfileAvatarView(
                        image: appState.profileAvatarManager.currentImage,
                        initials: ProfileAvatarManager.initials(
                            displayName: appState.authManager.userDisplayName,
                            email: appState.authManager.userEmail
                        ),
                        size: 52
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Profile photo")
                            .font(SettingsTypography.rowTitle)
                            .foregroundStyle(.primary)

                        Text(profilePhotoSourceSubtitle)
                            .font(SettingsTypography.rowDetail)
                            .foregroundStyle(.secondary)

                        Text(ProfileAvatarManager.sizeGuidanceText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .trailing, spacing: 6) {
                        Button("Upload Photo…") {
                            chooseProfilePhoto()
                        }

                        if appState.profileAvatarManager.hasCustomPhoto {
                            Button(appState.authManager.userAvatarURL != nil ? "Use Account Photo" : "Remove") {
                                guard let userId = appState.authManager.userId else { return }
                                appState.profileAvatarManager.removeCustomPhoto(
                                    userId: userId,
                                    fallbackRemoteURLString: appState.authManager.userAvatarURL
                                )
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }

                if let uploadError = appState.profileAvatarManager.uploadError {
                    Text(uploadError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func chooseProfilePhoto() {
        guard let userId = appState.authManager.userId else { return }

        let panel = NSOpenPanel()
        panel.title = "Choose Profile Photo"
        panel.message = ProfileAvatarManager.sizeGuidanceText
        panel.allowedContentTypes = ProfileAvatarManager.supportedFileTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        _ = appState.profileAvatarManager.uploadCustomPhoto(from: url, userId: userId)
    }

    private func inviteSection() -> some View {
        SettingsCardSection("Invite a Teammate", footer: "Share Resonant — free, offline, and open source for Mac.") {
            if let referralInvite {
                SettingsValueRow("Invite link") {
                    Text(referralInvite.url.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                SettingsRowDivider()
                SettingsSectionBody {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            copyReferralInvite(referralInvite)
                        } label: {
                            Label(didCopyReferralInvite ? "Copied" : "Copy Link", systemImage: "doc.on.doc")
                        }

                        Button {
                            openReferralEmail(referralInvite)
                        } label: {
                            Label("Email Invite", systemImage: "envelope")
                        }
                    }
                }
            } else if isLoadingReferralInvite {
                SettingsSectionBody {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("Creating invite link...")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                SettingsSectionBody {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            Task { await loadReferralInvite(force: true) }
                        } label: {
                            Label("Create Invite Link", systemImage: "person.badge.plus")
                        }
                    }
                }
            }

            if let referralInvite, referralInvite.referralCount > 0, referralInvite.maxReferrals > 0 {
                SettingsRowDivider()
                SettingsSectionBody {
                    Text("\(referralInvite.proConversionCount) of \(referralInvite.maxReferrals) Pro rewards credited")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let referralInvite, let proBonusUntil = referralInvite.proBonusUntil, proBonusUntil > Date() {
                SettingsRowDivider()
                SettingsSectionBody {
                    Text("Your invite Pro access is active until \(proBonusUntil.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let referralInviteError {
                SettingsRowDivider()
                SettingsSectionBody {
                    Text(referralInviteError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func generalSection(
        launchAtLogin: Binding<Bool>,
        showInDock: Binding<Bool>
    ) -> some View {
        SettingsCardSection("General") {
            SettingsToggleRow(
                "Launch at login",
                detail: "Start Resonant automatically when you sign in to your Mac.",
                isOn: launchAtLogin
            )
            SettingsRowDivider()
            SettingsToggleRow(
                "Show in Dock",
                detail: "Keep Resonant in the Dock and App Switcher. Turn off to run from the menu bar only.",
                isOn: showInDock
            )
        }
    }

    private func gettingStartedSection() -> some View {
        SettingsCardSection("Getting Started", footer: "Walk through permissions, setup, and the initial product tour again.") {
            SettingsSectionBody {
                Button("Reopen Onboarding") {
                    appState.reopenOnboarding()
                }
            }
        }
    }

    // Beta program opt-in. Toggling this sets the `beta_tester` person property
    // on PostHog via AnalyticsManager.setBetaTesterEnabled(), which makes the user
    // match the "Beta Testers" cohort. Feature flags targeting that cohort then
    // evaluate to true, gating beta-only features throughout the app.
    private func betaSection(betaTesterEnabled: Binding<Bool>) -> some View {
        SettingsCardSection("Beta", footer: "Get early-access app updates and preview features before general release. Beta builds may be less stable.") {
            SettingsToggleRow("Join the beta program", isOn: betaTesterEnabled)
        }
    }

    private func diagnosticsSection(
        crashDiagnosticsEnabled: Binding<Bool>,
        analyticsEnabled: Binding<Bool>
    ) -> some View {
        SettingsCardSection("Diagnostics", footer: "Crash diagnostics send sanitized crash and error reports to Sentry. Product analytics send usage events to PostHog.") {
            SettingsToggleRow("Share crash diagnostics", isOn: crashDiagnosticsEnabled)
            SettingsRowDivider()
            SettingsToggleRow("Share product analytics", isOn: analyticsEnabled)
        }
    }

    private func signOutSection() -> some View {
        SettingsCardSection("Sign Out") {
            SettingsSectionBody {
                HStack {
                    Spacer(minLength: 0)
                    Button("Sign Out", role: .destructive) {
                        Task {
                            await appState.signOut()
                        }
                    }
                }
            }
        }
    }

    /// Loads the invite for `expectedSessionID` (default: the session
    /// signed in now). The result, or error, shows only if that session and
    /// this request are still current when it arrives.
    @MainActor
    private func loadReferralInvite(force: Bool = false, for expectedSessionID: UUID? = nil) async {
        guard let sessionID = expectedSessionID ?? appState.authManager.activeSessionID,
              appState.authManager.activeSessionID == sessionID else { return }
        if loadingReferralSessionID == sessionID { return }
        if referralInvite != nil, !force { return }

        let requestID = UUID()
        loadingReferralSessionID = sessionID
        loadingReferralRequestID = requestID
        referralInviteError = nil
        defer {
            if loadingReferralRequestID == requestID {
                loadingReferralSessionID = nil
                loadingReferralRequestID = nil
            }
        }

        do {
            let invite = try await appState.convexClient.fetchReferralInvite(expectedSessionID: sessionID)
            guard appState.authManager.activeSessionID == sessionID,
                  loadingReferralRequestID == requestID else { return }
            referralInvite = invite
        } catch is CancellationError {
            // The account changed while loading: not an error to show.
            return
        } catch {
            guard appState.authManager.activeSessionID == sessionID,
                  loadingReferralRequestID == requestID else { return }
            referralInviteError = error.localizedDescription
        }
    }

    private func copyReferralInvite(_ invite: ReferralInvite) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(invite.url.absoluteString, forType: .string)
        didCopyReferralInvite = true
        appState.analyticsManager.capture("referral_link_copied", properties: [
            "surface": "mac_account_settings",
            "referral_code": invite.code
        ])

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            didCopyReferralInvite = false
        }
    }

    private func openReferralEmail(_ invite: ReferralInvite) {
        var components = URLComponents()
        components.scheme = "mailto"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Try Resonant"),
            URLQueryItem(
                name: "body",
                value: "I've been using Resonant for private voice dictation on Mac. You can try it here:\n\n\(invite.url.absoluteString)"
            )
        ]

        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
        appState.analyticsManager.capture("referral_email_started", properties: [
            "surface": "mac_account_settings",
            "referral_code": invite.code
        ])
    }
}

private enum BugSeverity: String, CaseIterable, Identifiable {
    case annoying   = "annoying"
    case shouldFix  = "should-fix"
    case cantWork   = "cant-work"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .annoying:  "Annoying"
        case .shouldFix: "Should fix"
        case .cantWork:  "Can't work"
        }
    }

    var description: String {
        switch self {
        case .annoying:  "Minor issue, I can work around it"
        case .shouldFix: "It gets in my way regularly"
        case .cantWork:  "This blocks me from using Resonant"
        }
    }
}

private enum PromptSubmissionCategory: String, CaseIterable, Identifiable {
    case feature = "Feature idea"
    case workflow = "Prompt / Workflow"
    case improvement = "Improvement"
    case question = "Question"

    var id: String { rawValue }
}

struct SupportTabView: View {
    @Environment(AppState.self) private var appState

    @State private var promptCategory: PromptSubmissionCategory = .feature
    @State private var promptText = ""
    @State private var promptSubmitted = false
    @State private var isSubmittingPrompt = false
    @State private var promptSubmissionError: String?

    @State private var bugSeverity: BugSeverity?
    @State private var bugDescription = ""
    @State private var bugSubmitted = false
    @State private var isSubmittingBug = false
    @State private var showSeverityError = false
    @State private var bugSubmissionError: String?
    @State private var isExportingDiagnostics = false
    @State private var exportedDiagnosticsURL: URL?
    @State private var diagnosticExportError: String?

    private var canSubmitPrompt: Bool {
        !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSubmittingPrompt
    }

    private var canSubmitBug: Bool {
        bugSeverity != nil
            && !bugDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSubmittingBug
    }

    var body: some View {
        SettingsPage(
            title: "Prompts & Help",
            subtitle: "Submit a prompt or request to Resonant, or browse help and diagnostics."
        ) {
            SettingsCardSection(
                "Submit a Prompt",
                footer: "Tell us what you want Resonant to do, automate, or improve."
            ) {
                if promptSubmitted {
                    SettingsSectionBody {
                        Label("Thanks. Your prompt was submitted.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    SettingsPickerRow(
                        "Topic",
                        detail: "Categorize your prompt so it reaches the right workflow.",
                        selection: $promptCategory,
                        controlWidth: 240
                    ) {
                        ForEach(PromptSubmissionCategory.allCases) { category in
                            Text(category.rawValue).tag(category)
                        }
                    }

                    SettingsRowDivider()
                    SettingsTextEditorRow(
                        title: "Your prompt",
                        detail: "Include your email if you'd like us to follow up.",
                        placeholder: "Describe a prompt, workflow, or feature you'd like in Resonant…",
                        text: $promptText,
                        minHeight: 86
                    )

                    SettingsRowDivider()
                    SettingsSectionBody {
                        HStack {
                            Text("Sent directly to the Resonant team.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                submitPrompt()
                            } label: {
                                Label(isSubmittingPrompt ? "Sending…" : "Submit Prompt", systemImage: "paperplane.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmitPrompt)
                        }
                    }

                    if let promptSubmissionError {
                        SettingsRowDivider()
                        SettingsSectionBody {
                            Text(promptSubmissionError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            SettingsCardSection("Help & Quick Guide") {
                SettingsValueRow(
                    "Dictation hotkey",
                    detail: "Hold or tap in any app to speak and paste directly at your cursor."
                ) {
                    Text(appState.settingsManager.hotkeyTrigger.shortName)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(SettingsPalette.mutedCardBackground)
                        )
                }
                SettingsRowDivider()
                SettingsValueRow(
                    "Search & settings shortcuts",
                    detail: "Press ⌘K to search your feed, or ⌘, to open Settings from anywhere in the app."
                ) {
                    Text("⌘K · ⌘,")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                SettingsRowDivider()
                SettingsSectionBody {
                    HStack(spacing: 10) {
                        Button("Reopen Onboarding") {
                            appState.reopenOnboarding()
                        }

                        Button("Open Help Docs") {
                            appState.openSupportURL(kind: "support_docs", value: "https://onresonant.com/support")
                        }

                        Spacer(minLength: 0)
                    }
                }
            }

            SettingsCardSection("Report a Bug") {
                if bugSubmitted {
                    SettingsSectionBody {
                        Label("Thanks. We got your report.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                } else {
                    SettingsPickerRow(
                        "Severity",
                        detail: "Choose the closest impact so the report is routed correctly.",
                        selection: $bugSeverity,
                        controlWidth: 240
                    ) {
                        Text("Select\u{2026}").tag(nil as BugSeverity?)
                        ForEach(BugSeverity.allCases) { severity in
                            Text(severity.label).tag(severity as BugSeverity?)
                        }
                    }
                    .foregroundStyle(showSeverityError ? .red : .primary)
                    .onChange(of: bugSeverity) { _, newValue in
                        if newValue != nil { showSeverityError = false }
                    }

                    SettingsRowDivider()
                    SettingsTextEditorRow(
                        title: "What happened?",
                        detail: "Include your email address if you'd like a response.",
                        placeholder: "Describe the issue",
                        text: $bugDescription,
                        minHeight: 86
                    )

                    SettingsRowDivider()
                    SettingsSectionBody {
	                        HStack {
                            Text(SupportDiagnostics.disclosure)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
	                            Spacer()
	                            Button {
	                                if bugSeverity == nil {
	                                    showSeverityError = true
	                                } else {
	                                    submitBugReport()
	                                }
	                            } label: {
	                                Label("Send Report", systemImage: "arrow.right")
	                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(bugDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmittingBug)
                        }
                    }

                    if let bugSubmissionError {
                        SettingsRowDivider()
                        SettingsSectionBody {
                            Text(bugSubmissionError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            SettingsCardSection("Paste Reliability") {
                PasteReliabilitySettingsView()
            }

            SettingsCardSection("Diagnostic Report", footer: SupportDiagnostics.exportDisclosure) {
                SettingsSectionBody {
                    HStack(spacing: 10) {
                        Button {
                            exportDiagnosticReport()
                        } label: {
                            Label(
                                isExportingDiagnostics ? "Collecting Logs…" : "Export Diagnostic Report…",
                                systemImage: "doc.text.magnifyingglass"
                            )
                        }
                        .disabled(isExportingDiagnostics)

                        if let exportedDiagnosticsURL {
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([exportedDiagnosticsURL])
                            }
                            .buttonStyle(.link)
                        }

                        Spacer(minLength: 0)
                    }
                }

                if let exportedDiagnosticsURL {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Label("Saved \(exportedDiagnosticsURL.lastPathComponent)", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                if let diagnosticExportError {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Text(diagnosticExportError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .id(SettingsAnchor.supportDiagnostics)

            SettingsCardSection("Connect") {
                SettingsSectionBody {
                    ConnectGrid(appState: appState)
                }
            }

            SettingsCardSection("About") {
                SettingsValueRow("Version") {
                    Text(AppRuntime.appVersion)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            appState.analyticsManager.capture("support_tab_viewed")
        }
    }

    // MARK: - Diagnostic export

    private func exportDiagnosticReport() {
        guard !isExportingDiagnostics else { return }
        isExportingDiagnostics = true
        diagnosticExportError = nil

        Task { @MainActor in
            defer { isExportingDiagnostics = false }
            let outcome = await SupportDiagnostics.exportReportInteractively()
            switch outcome {
            case .saved(let url):
                exportedDiagnosticsURL = url
                appState.analyticsManager.capture("support_diagnostics_exported", properties: [
                    "surface": "support_tab",
                ])
            case .cancelled:
                break
            case .failed(let message):
                diagnosticExportError = "Could not save diagnostic report: \(message)"
            }
        }
    }

    // MARK: - Prompt submission

    private func submitPrompt() {
        guard canSubmitPrompt else { return }
        isSubmittingPrompt = true
        promptSubmissionError = nil
        let prompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let category = promptCategory.rawValue
        let submissionID = UUID().uuidString.lowercased()
        let diagnostics = SupportDiagnostics.summary()

        Task { @MainActor in
            let result = await TelegramReporter.shared.sendPromptSubmission(
                category: category,
                prompt: prompt,
                submissionID: submissionID,
                diagnostics: diagnostics
            )

            guard result.delivered else {
                promptSubmissionError = "Could not send your prompt. Check your connection and try again."
                isSubmittingPrompt = false
                return
            }

            appState.analyticsManager.capture("support_prompt_submitted", properties: [
                "submission_id": submissionID,
                "category": category,
                "prompt_length": prompt.count,
            ])
            promptSubmitted = true
            try? await Task.sleep(for: .seconds(3))
            promptText = ""
            promptSubmitted = false
            isSubmittingPrompt = false
        }
    }

    // MARK: - Bug report submission

    private func submitBugReport() {
        guard let severity = bugSeverity, canSubmitBug else { return }
        isSubmittingBug = true
        bugSubmissionError = nil
        let description = bugDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let reportID = UUID().uuidString.lowercased()
        let diagnostics = SupportDiagnostics.summary()
        let analyticsProperties: [String: Any] = [
            "report_id": reportID,
            "severity": severity.rawValue,
            "description_length": description.count,
            "description_line_count": max(1, description.split(separator: "\n", omittingEmptySubsequences: false).count),
        ]

        Task { @MainActor in
            let result = await TelegramReporter.shared.sendBugReport(
                severity: severity.rawValue,
                description: description,
                reportID: reportID,
                diagnostics: diagnostics
            )

            guard result.delivered else {
                var failureProperties = analyticsProperties
                failureProperties["attempts"] = result.attempts
                if let route = result.route {
                    failureProperties["delivery_route"] = route
                }
                if let failureReason = result.failureReason?.rawValue {
                    failureProperties["failure_reason"] = failureReason
                }
                if let statusCode = result.statusCode {
                    failureProperties["status_code"] = statusCode
                }
                appState.analyticsManager.capture("support_bug_report_failed", properties: failureProperties)
                bugSubmissionError = "Could not send the report. Check your connection and try again."
                isSubmittingBug = false
                return
            }

            SentryManager.shared.captureSupportFeedback(
                message: description,
                reportID: reportID,
                severity: severity.rawValue
            )
            var submittedProperties = analyticsProperties
            submittedProperties["attempts"] = result.attempts
            if let route = result.route {
                submittedProperties["delivery_route"] = route
            }
            appState.analyticsManager.capture("support_bug_report_submitted", properties: submittedProperties)
            bugSubmitted = true
            try? await Task.sleep(for: .seconds(3))
            bugSeverity = nil
            bugDescription = ""
            bugSubmitted = false
            isSubmittingBug = false
        }
    }
}

// MARK: - Connect grid

private struct ConnectItem: Identifiable {
    let id: String
    let label: String
    let sublabel: String
    let icon: String
    let kind: String
    let url: String
}

private let connectItems: [ConnectItem] = [
    .init(id: "email",     label: "Email",       sublabel: "team@onresonant.com",  icon: "envelope.fill",                     kind: "email",     url: "mailto:team@onresonant.com"),
    .init(id: "community", label: "Discord",     sublabel: "Community & support",  icon: "bubble.left.and.bubble.right.fill", kind: "community", url: "https://discord.gg/fC7KkyzsZw"),
    .init(id: "website",   label: "Website",     sublabel: "onresonant.com",       icon: "globe",                             kind: "website",   url: "https://onresonant.com"),
    .init(id: "twitter",   label: "X / Twitter", sublabel: "@onresonant",          icon: "link",                              kind: "twitter",   url: "https://x.com/onresonant"),
]

private struct ConnectGrid: View {
    let appState: AppState
    @State private var hoveredId: String?

    private let columns = [
        GridItem(.adaptive(minimum: 132), spacing: 10)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(connectItems) { item in
                ConnectCard(item: item, isHovered: hoveredId == item.id)
                    .onTapGesture {
                        appState.openSupportURL(kind: item.kind, value: item.url)
                    }
                    .onHover { over in hoveredId = over ? item.id : nil }
                }
        }
    }
}

private struct ConnectCard: View {
    let item: ConnectItem
    let isHovered: Bool

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(isHovered ? SettingsPalette.accentFill : SettingsPalette.mutedCardBackground)
                    .overlay(
                        Circle()
                            .strokeBorder(isHovered ? SettingsPalette.accentBorder : SettingsPalette.border, lineWidth: 1)
                    )
                    .frame(width: 34, height: 34)

                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isHovered ? SettingsPalette.accent : .secondary)
            }

            VStack(spacing: 2) {
                Text(item.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)

                Text(item.sublabel)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHovered ? SettingsPalette.accentFill.opacity(0.5) : .clear)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Journal Intro Modal

private struct JournalIntroModal: View {
    @Binding var isPresented: Bool
    @State private var revealed = false

    private let accentBlue = SettingsPalette.semanticBlue

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { dismiss() }

            VStack(alignment: .leading, spacing: 0) {
                header
                Divider().opacity(0.5)
                content
            }
            .frame(width: 380)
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
            HStack(spacing: 6) {
                Image(systemName: "book.pages")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accentBlue)
                Text("How the Journal Works")
                    .font(.system(size: 14, weight: .semibold))
            }

            Spacer()

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(SettingsPalette.elevatedBackground))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(SettingsPalette.elevatedBackground.opacity(0.6))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            JournalIntroStep(
                number: 1,
                title: "Automatic work log",
                description: "The journal captures what you dictate throughout the day, grouped by app and context window."
            )

            JournalIntroStep(
                number: 2,
                title: "AI-powered summaries",
                description: "Each session and day gets a concise summary so you can review your work at a glance."
            )

            JournalIntroStep(
                number: 3,
                title: "Browse by date",
                description: "Navigate between days to see your history. Entries are organized into blocks you can expand for detail."
            )

            Button { dismiss() } label: {
                Text("Got it")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(accentBlue)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }
        .padding(20)
    }

    private func dismiss() {
        isPresented = false
        revealed = false
    }
}

private struct JournalIntroStep: View {
    private static let accent = SettingsPalette.semanticBlue

    let number: Int
    let title: String
    let description: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Self.accent))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                if !description.isEmpty {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
