import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Spacious Granola-inspired meetings workspace pairing a clean folder/search
/// left navigation rail with a generous rich-note document & Ask Meeting pane.
@MainActor
private enum MeetingAliasVoiceprintQueue {
    static var pendingTask: Task<Void, Never>?
}

struct MeetingsTabView: View {
    @Environment(AppState.self) private var appState
    private static let autosaveDelay: Duration = .milliseconds(700)
    private static let historyPageSize = 40

    private struct SharedRecapURLCacheEntry {
        let url: URL
        let expiresAt: Date

        func isValid(now: Date = Date()) -> Bool {
            now < expiresAt
        }
    }

    private struct MeetingDraftSnapshot: Sendable {
        let meetingID: UUID
        let customTitle: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let userNotesRaw: String
        let postMeetingNotesRaw: String
        let speakerAliases: MeetingSpeakerAliasMap
        let previousAliases: MeetingSpeakerAliasMap
        let markdownPath: String?
        let effectiveTitle: String
        let headingTitle: String
        let displayTitle: String
    }

    @StateObject private var playbackController = MemoPlaybackController()
    @State private var selectedItemID: String?
    @State private var searchText = ""
    @State private var folderFilter: MeetingListFilter = .all
    @State private var titleDraft = ""
    @State private var userNotesDraft = ""
    @State private var postNoteDraft = ""
    @State private var speakerAliasDrafts: [String: String] = [:]
    @State private var cachedTranscripts: [UUID: String] = [:]
    @State private var cachedSearchMatches: [UUID: MeetingSearchIndex.SearchMatch] = [:]

    @State private var sharedRecapURLsByMeetingID: [UUID: SharedRecapURLCacheEntry] = [:]
    @State private var sharingRecapMeetingID: UUID?
    @State private var showHowItWorks = false
    @State private var showTemplateManager = false
    @State private var showClearAllConfirm = false
    @State private var newMeetingCreationMode: MeetingCreationMode?

    @State private var meetings: [MeetingEntry] = []
    @State private var calendarEvents: [MeetingCalendarEvent] = []
    @State private var calendarRefreshGeneration: UInt64 = 0
    @State private var calendarRefreshTimer: Timer?
    @State private var hostWindowReference = SettingsHostWindowReference()
    @State private var calendarAuthStatus: MeetingCalendarAuthorizationStatus?
    @State private var hasCompletedCalendarRefresh = false
    @State private var calendarRefreshSummary: MeetingCalendarEventRefreshSummary?
    @State private var isRequestingCalendarAccess = false
    @State private var isImporting = false
    @State private var isRefreshingMeetingList = false
    @State private var isRegeneratingEnhanced = false
    @State private var isAskingQuestion = false
    @State private var isDistillingMeeting = false
    @State private var autosaveTask: Task<Void, Never>?
    @State private var draftRevision: UInt64 = 0
    @State private var inFlightCalendarPromotions: [String: Task<UUID?, Never>] = [:]
    @State private var pendingCalendarPromotionDrafts: [String: PendingPromotionDraft] = [:]
    @State private var promotedItemIDByOriginatingEventID: [String: String] = [:]
    @State private var historyDisplayLimit = 40

    private struct PendingPromotionDraft: Sendable {
        let title: String
        let notes: String
    }

    // MARK: - Derived Timeline & Search

    private var timelineItems: [MeetingTimelineItem] {
        MeetingTimelineBuilder.build(
            calendarEvents: calendarEvents,
            meetings: meetings,
            activeSession: appState.meetingRecorderManager?.activeSession,
            hiddenCalendarEventIDs: Set(appState.settingsManager.meetingTimelineHiddenEventIDs),
            ignoredCalendarEventIDs: Set(appState.settingsManager.meetingTimelineIgnoredEventIDs)
        )
    }

    private var isSearchActive: Bool {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
    }

    private var searchMatchesByMeetingID: [UUID: MeetingSearchIndex.SearchMatch] {
        cachedSearchMatches
    }

    private func refreshSearchMatches() {
        guard isSearchActive || folderFilter != .all else {
            if !cachedSearchMatches.isEmpty {
                cachedSearchMatches = [:]
            }
            return
        }
        let targetFolderID: String? = {
            if case .folder(let id) = folderFilter { return id }
            return nil
        }()
        let docs = meetings.map {
            MeetingSearchIndex.Document(entry: $0, transcriptText: cachedTranscripts[$0.id])
        }
        let matches = MeetingSearchIndex.search(
            documents: docs,
            filter: MeetingSearchIndex.Filter(
                query: searchText,
                folderID: targetFolderID,
                pinnedOnly: folderFilter == .pinned
            )
        )
        cachedSearchMatches = Dictionary(uniqueKeysWithValues: matches.map { ($0.id, $0) })
    }

    private var filteredTimelineItems: [MeetingTimelineItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuery = query.lowercased()

        return timelineItems.filter { item in
            if let meeting = item.meeting {
                if isSearchActive || folderFilter != .all {
                    return searchMatchesByMeetingID[meeting.id] != nil
                }
                return true
            }

            // Calendar items without an associated MeetingEntry
            guard folderFilter == .all else { return false }
            guard query.count >= 2 else { return true }
            return item.displayTitle.lowercased().contains(normalizedQuery)
                || (item.organizerName?.lowercased().contains(normalizedQuery) ?? false)
                || item.attendeeNames.contains(where: { $0.lowercased().contains(normalizedQuery) })
        }
    }

    static func resolvedSelectedTimelineItem(
        selectedItemID: String?,
        filteredItems: [MeetingTimelineItem]
    ) -> MeetingTimelineItem? {
        guard let selectedItemID else { return nil }
        return filteredItems.first { $0.id == selectedItemID }
    }

    private var selectedTimelineItem: MeetingTimelineItem? {
        Self.resolvedSelectedTimelineItem(
            selectedItemID: selectedItemID,
            filteredItems: filteredTimelineItems
        )
    }

    private var todayHeroItems: [MeetingTimelineItem] {
        let calendar = Calendar.current
        return filteredTimelineItems
            .filter { $0.section == .now || calendar.isDateInToday($0.sortDate) }
            .sorted { lhs, rhs in
                if lhs.status == .recording && rhs.status != .recording { return true }
                if rhs.status == .recording && lhs.status != .recording { return false }
                if lhs.meeting?.pinned == true && rhs.meeting?.pinned != true { return true }
                if rhs.meeting?.pinned == true && lhs.meeting?.pinned != true { return false }
                return lhs.sortDate > rhs.sortDate
            }
    }

    private var historyItems: [MeetingTimelineItem] {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        return filteredTimelineItems
            .filter { $0.section != .now && $0.sortDate < startOfToday }
            .sorted { lhs, rhs in
                if isSearchActive,
                   let lID = lhs.meeting?.id,
                   let rID = rhs.meeting?.id,
                   let lScore = searchMatchesByMeetingID[lID]?.score,
                   let rScore = searchMatchesByMeetingID[rID]?.score,
                   lScore != rScore {
                    return lScore > rScore
                }
                return lhs.sortDate > rhs.sortDate
            }
    }

    private var paginatedHistoryItems: [MeetingTimelineItem] {
        isSearchActive ? historyItems : Array(historyItems.prefix(historyDisplayLimit))
    }

    private var hasMoreHistory: Bool {
        !isSearchActive && historyItems.count > historyDisplayLimit
    }

    private var groupedHistory: [(label: String, items: [MeetingTimelineItem])] {
        let calendar = Calendar.current
        var buckets: [(dayStart: Date, label: String, items: [MeetingTimelineItem])] = []
        for item in paginatedHistoryItems {
            let dayStart = calendar.startOfDay(for: item.sortDate)
            if let index = buckets.firstIndex(where: { $0.dayStart == dayStart }) {
                buckets[index].items.append(item)
            } else {
                buckets.append((dayStart, Self.historyDayLabel(for: dayStart), [item]))
            }
        }
        return buckets.map { ($0.label, $0.items) }
    }

    private var canStartInstantMeeting: Bool {
        guard let manager = appState.meetingRecorderManager else { return false }
        return !manager.isRecording && !manager.isFinalizing
    }

    // MARK: - Body

    var body: some View {
        HStack(spacing: 0) {
            leftSidebarPane
                .frame(width: 280)
                .frame(maxHeight: .infinity)
                .background(SettingsPalette.sidebarBackground.opacity(0.65))
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(SettingsPalette.border.opacity(0.22))
                        .frame(width: 0.75)
                }

            rightWorkspacePane
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsPalette.warmBackdrop)
        }
        .overlay {
            if showHowItWorks {
                MeetingHowItWorksModal(isPresented: $showHowItWorks)
                    .transition(.opacity)
            }
        }
        .sheet(isPresented: $showTemplateManager) {
            MeetingTemplateManagerSheet(store: appState.meetingTemplateStore)
        }
        .sheet(item: $newMeetingCreationMode) { mode in
            MeetingCreationSheet(
                mode: mode,
                templates: appState.meetingTemplateStore.allTemplates,
                defaultTemplateID: appState.settingsManager.meetingDefaultTemplateID
            ) { title, captureMode, templateID in
                switch mode {
                case .instantRecording:
                    startInstantMeetingRecording(
                        title: title,
                        captureModeOverride: captureMode,
                        selectedTemplateID: templateID
                    )
                case .notesOnly:
                    createOfflineNotesMeeting(title: title, templateID: templateID)
                }
            }
        }
        .confirmationDialog(
            "Delete all \(meetings.count) meetings?",
            isPresented: $showClearAllConfirm
        ) {
            Button("Delete All", role: .destructive) { clearAllMeetings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently removes all meeting transcripts, enhanced notes, and saved audio.")
        }
        .background(WindowAccessor { hostWindowReference.window = $0 })
        .task(id: appState.meetingRecorderManager?.isRecording) {
            await loadMeetings()
        }
        .task(id: appState.meetingDataVersion) {
            await loadMeetings()
            applyPendingMeetingSelectionIfNeeded()
        }
        .onChange(of: appState.pendingSelectedMeetingID) { _, _ in
            applyPendingMeetingSelectionIfNeeded()
        }
        .task(id: appState.pendingAutoOpenMeetingID) {
            await handlePendingAutoOpen()
        }
        .task(id: appState.settingsManager.meetingUseCalendarHints) {
            await refreshCalendarEvents()
        }
        .task(id: appState.meetingCalendarDataVersion) {
            await refreshCalendarEvents()
        }
        .onAppear {
            ensureWideWindow()
            startCalendarRefreshTimer()
            refreshSearchMatches()
            Task { await handlePendingAutoOpen() }
        }
        .onDisappear {
            stopCalendarRefreshTimer()
            flushAutosaveIfNeeded(for: selectedTimelineItem)
        }
        .onChange(of: searchText) { _, newValue in
            let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count < 2 {
                historyDisplayLimit = Self.historyPageSize
            } else {
                Task { await preloadSearchTranscripts() }
            }
            refreshSearchMatches()
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
        }
        .onChange(of: folderFilter) { _, _ in
            let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
            refreshSearchMatches()
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
        }
        .onChange(of: cachedTranscripts.count) { _, _ in
            let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
            refreshSearchMatches()
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
        }
        .onChange(of: appState.meetingDataVersion) { _, _ in
            refreshSearchMatches()
        }
        .onChange(of: titleDraft) { _, _ in handleDraftMutation() }
        .onChange(of: userNotesDraft) { _, _ in handleDraftMutation() }
        .onChange(of: postNoteDraft) { _, _ in handleDraftMutation() }
        .onChange(of: speakerAliasDrafts) { _, _ in handleDraftMutation() }
    }

    // MARK: - Left Sidebar Rail

    private var leftSidebarPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarHeader
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

            searchField
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            MeetingFolderBarView(
                selection: $folderFilter,
                folderStore: appState.meetingFolderStore,
                meetings: meetings
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider().opacity(0.45)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let manager = appState.meetingRecorderManager, manager.isRecording {
                        MeetingActiveFeedBanner(
                            manager: manager,
                            onTogglePause: { appState.toggleMeetingPause() },
                            onAddBookmark: { _ = appState.addMeetingBookmark() },
                            onOpenCompanion: { appState.showActiveMeetingCompanion() }
                        )
                    }

                    if shouldShowCalendarAccessBanner {
                        calendarAccessBanner
                    }

                    if !todayHeroItems.isEmpty {
                        feedSection(title: "Today & Upcoming", items: todayHeroItems)
                    }

                    ForEach(groupedHistory, id: \.label) { group in
                        feedSection(title: group.label, items: group.items)
                    }

                    if hasMoreHistory {
                        Button("Show earlier meetings") {
                            historyDisplayLimit += Self.historyPageSize
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SettingsPalette.infoText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .buttonStyle(.plain)
                    }

                    if filteredTimelineItems.isEmpty && appState.meetingRecorderManager?.isRecording != true {
                        Text(emptyRailLabel)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 24)
                    }
                }
                .padding(12)
            }
        }
    }

    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            Text("Meetings")
                .font(.system(size: 16, weight: .bold))

            Spacer()

            Button {
                Task { await refreshMeetingList() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(isRefreshingMeetingList)
            .help("Refresh calendar & meetings")

            Menu {
                Button {
                    startInstantMeetingRecording(title: nil, captureModeOverride: nil, selectedTemplateID: nil)
                } label: {
                    Label("Quick Start Recording", systemImage: "record.circle")
                }
                .disabled(!canStartInstantMeeting)

                Button {
                    newMeetingCreationMode = .instantRecording
                } label: {
                    Label("New Recording (Choose Mode & Template)…", systemImage: "slider.horizontal.3")
                }
                .disabled(!canStartInstantMeeting)

                Button {
                    newMeetingCreationMode = .notesOnly
                } label: {
                    Label("New Standalone Note…", systemImage: "square.and.pencil")
                }

                Divider()

                Button {
                    importAudioFile()
                } label: {
                    Label("Import Audio File…", systemImage: "square.and.arrow.down")
                }
                .disabled(isImporting)

                Button {
                    showTemplateManager = true
                } label: {
                    Label("Manage Templates…", systemImage: "doc.text")
                }

                Button {
                    showHowItWorks = true
                } label: {
                    Label("How It Works", systemImage: "questionmark.circle")
                }

                if !meetings.isEmpty {
                    Divider()
                    Button("Clear All Meetings…", role: .destructive) {
                        showClearAllConfirm = true
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                    Text("New")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule(style: .continuous).fill(SettingsPalette.accent))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            TextField("Search notes, tasks, transcript…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(SettingsPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.24), lineWidth: 0.75)
        )
    }

    private func feedSection(title: String, items: [MeetingTimelineItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .textCase(.uppercase)
                .tracking(0.4)
                .padding(.horizontal, 6)

            ForEach(items) { item in
                let meetingFolder = item.meeting?.folderID.flatMap { appState.meetingFolderStore.folder(for: $0) }
                let templateName = item.meeting?.templateID.map { appState.meetingTemplateStore.template(for: $0).name }
                let match = item.meeting.flatMap { searchMatchesByMeetingID[$0.id] }
                let armed = item.calendarEvent.map { isAutoRecordArmed(for: $0) } ?? false

                MeetingFeedListRow(
                    item: item,
                    isSelected: selectedItemID == item.id,
                    folder: meetingFolder,
                    templateName: templateName,
                    searchMatch: match,
                    isAutoRecordArmed: armed,
                    onSelect: { select(item: item) },
                    onRecord: { handlePrimaryAction(for: item) },
                    onTogglePin: item.meeting.map { entry in { togglePin(for: entry) } }
                )
            }
        }
    }

    // MARK: - Right Workspace Pane

    @ViewBuilder
    private var rightWorkspacePane: some View {
        if let item = selectedTimelineItem {
            if let meeting = item.meeting {
                MeetingDocumentView(
                    meeting: meeting,
                    titleDraft: $titleDraft,
                    userNotesDraft: $userNotesDraft,
                    postNoteDraft: $postNoteDraft,
                    speakerAliasDrafts: $speakerAliasDrafts,
                    playbackController: playbackController,
                    audioURL: meeting.audioPath.flatMap { appState.feedManager.resolveAudioURL($0) },
                    folderStore: appState.meetingFolderStore,
                    templateStore: appState.meetingTemplateStore,
                    resolvedUserDisplayName: appState.settingsManager.resolvedEmailSignoffName,
                    resolvedUserEmail: appState.settingsManager.userEmail,
                    webhookConfigured: appState.settingsManager.meetingWebhookEnabled
                        && !appState.settingsManager.meetingWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    isRegeneratingEnhanced: isRegeneratingEnhanced,
                    isAskingQuestion: isAskingQuestion,
                    isDistilling: isDistillingMeeting,
                    isSharingRecap: sharingRecapMeetingID == meeting.id,
                    sharedRecapURL: cachedSharedRecapURL(for: meeting.id),
                    isRefiningWithLocalAI: appState.isRefiningMeeting(for: meeting.id),
                    localAIRefinementEnabled: appState.settingsManager.localAIRefinementEnabled,
                    refinementError: appState.meetingRefinementError(for: meeting.id),
                    onSaveChanges: {
                        Task { await saveMeetingChanges(for: meeting) }
                    },
                    onTogglePin: { togglePin(for: meeting) },
                    onAssignFolder: { folderID in
                        assignFolder(folderID, to: meeting)
                    },
                    onStartRecordingFromPrep: {
                        startRecordingFromPrep(meeting)
                    },
                    onSelectTemplateAndRegenerate: { templateID in
                        regenerateNotes(for: meeting, templateID: templateID)
                    },
                    onRegenerateEnhanced: {
                        regenerateNotes(for: meeting, templateID: nil)
                    },
                    onRefineWithLocalAI: {
                        if appState.settingsManager.localAIRefinementEnabled {
                            Task {
                                await saveMeetingChanges(for: meeting)
                                _ = await appState.refineMeetingWithLocalAI(for: meeting)
                                await loadMeetings()
                            }
                        } else {
                            appState.openLocalAIMeetingSettings()
                        }
                    },
                    onRevertToOriginal: {
                        Task {
                            await appState.revertMeetingToOriginalTranscript(for: meeting)
                            await loadMeetings()
                        }
                    },
                    onToggleActionItem: { actionItem in
                        toggleActionItem(actionItem, for: meeting)
                    },
                    onAskQuestion: { question, recipe in
                        askQuestion(for: meeting, question: question, recipe: recipe)
                    },
                    onClearChatHistory: {
                        clearChatHistory(for: meeting)
                    },
                    onExport: { format in
                        exportMeeting(meeting, format: format)
                    },
                    onSharePublicRecap: { delivery in
                        sharePublicRecap(for: meeting, delivery: delivery)
                    },
                    onRequestPrivateLink: { openPrivateLinkRequest(for: meeting) },
                    onRequestWorkspaceSharing: { openWorkspaceSharingContact(for: meeting) },
                    onDistill: { prompt in distillMeeting(meeting, prompt: prompt) },
                    onOpenSharedRecap: { url in NSWorkspace.shared.open(url) },
                    onDelete: { deleteMeeting(meeting) },
                    onManageTemplates: { showTemplateManager = true }
                )
            } else if let event = item.calendarEvent {
                MeetingCalendarDetailPanel(
                    item: item,
                    isAutoRecordArmed: isAutoRecordArmed(for: event),
                    notesDraft: $userNotesDraft,
                    onRecord: { handleRecord(for: event) },
                    onRebind: { handleRebind(to: event) },
                    onImportAudio: { importAudioFile(for: event) },
                    onAddManualNotes: { createManualNotesMeeting(for: event) },
                    onToggleIgnored: { toggleIgnored(for: event) },
                    onToggleAutoRecord: { toggleAutoRecord(for: event) },
                    onHide: { hideEventFromTimeline(event) }
                )
            }
        } else {
            emptyRightWorkspace
        }
    }

    private var emptyRailLabel: String {
        if isSearchActive {
            return "No matching meetings"
        }
        switch folderFilter {
        case .all:
            return "No meetings yet"
        case .pinned:
            return "No pinned meetings"
        case .folder(let folderID):
            if let folderName = appState.meetingFolderStore.folder(for: folderID)?.name {
                return "No meetings in \(folderName)"
            }
            return "No meetings in folder"
        }
    }

    private var emptyRightWorkspace: some View {
        VStack(spacing: 18) {
            Spacer()

            ZStack {
                Circle()
                    .fill(SettingsPalette.accentFill)
                    .frame(width: 60, height: 60)
                Image(systemName: emptyWorkspaceIcon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(SettingsPalette.infoText)
            }

            VStack(spacing: 6) {
                Text(emptyWorkspaceTitle)
                    .font(.system(size: 19, weight: .semibold))
                Text(emptyWorkspaceSubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }

            emptyWorkspaceActions

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyWorkspaceIcon: String {
        if isSearchActive { return "magnifyingglass" }
        switch folderFilter {
        case .all: return "doc.richtext"
        case .pinned: return "star"
        case .folder: return "folder"
        }
    }

    private var emptyWorkspaceTitle: String {
        if isSearchActive { return "No matching meetings" }
        switch folderFilter {
        case .all:
            return "Quietly capture every meeting"
        case .pinned:
            return "No pinned meetings"
        case .folder(let folderID):
            let name = appState.meetingFolderStore.folder(for: folderID)?.name ?? "this folder"
            return "No meetings in \(name)"
        }
    }

    private var emptyWorkspaceSubtitle: String {
        if isSearchActive {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            return "No meetings matched \"\(trimmed)\". Try another query or clear search."
        }
        switch folderFilter {
        case .all:
            return "Select a meeting on the left, jot pre-call notes, or start an ad-hoc recording."
        case .pinned:
            return "Pin important meetings to keep them at the top of your feed."
        case .folder(let folderID):
            let name = appState.meetingFolderStore.folder(for: folderID)?.name ?? "this folder"
            return "Assign an existing meeting to \(name) or start a new note in this folder."
        }
    }

    @ViewBuilder
    private var emptyWorkspaceActions: some View {
        if isSearchActive {
            HStack(spacing: 10) {
                Button("Clear Search") {
                    searchText = ""
                }
                .buttonStyle(.borderedProminent)

                Button {
                    newMeetingCreationMode = .notesOnly
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
            }
        } else if case .pinned = folderFilter {
            HStack(spacing: 10) {
                Button("Show All Meetings") {
                    folderFilter = .all
                }
                .buttonStyle(.borderedProminent)

                Button {
                    newMeetingCreationMode = .notesOnly
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
            }
        } else if case .folder = folderFilter {
            HStack(spacing: 10) {
                Button {
                    newMeetingCreationMode = .notesOnly
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .buttonStyle(.borderedProminent)

                Button("Show All Meetings") {
                    folderFilter = .all
                }
                .buttonStyle(.bordered)
            }
        } else {
            HStack(spacing: 10) {
                Button {
                    startInstantMeetingRecording(title: nil, captureModeOverride: nil, selectedTemplateID: nil)
                } label: {
                    Label("Start Recording", systemImage: "record.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartInstantMeeting)

                Button {
                    newMeetingCreationMode = .notesOnly
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)

                Button {
                    importAudioFile()
                } label: {
                    Label("Import Audio", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .disabled(isImporting)
            }
        }
    }

    private var shouldShowCalendarAccessBanner: Bool {
        appState.settingsManager.meetingUseCalendarHints
            && calendarAuthStatus != nil
            && calendarAuthStatus != .authorized
    }

    private var calendarAccessBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar.badge.plus")
                .foregroundStyle(SettingsPalette.infoText)
            Text(calendarAuthStatus == .denied ? "Calendar blocked in Settings" : "Connect Calendar")
                .font(.system(size: 11.5, weight: .medium))
            Spacer()
            Button(calendarAuthStatus == .denied ? "Settings" : "Connect") {
                if calendarAuthStatus == .denied {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    Task { _ = await appState.ensureMeetingCalendarAuthorization(userInitiated: true) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(SettingsPalette.accentFill))
    }

    // MARK: - SwiftData Loading Helpers (Preserved Static API)

    private func loadMeetings() async {
        let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
        let fetched = await appState.dataStore.fetchInBackground(Self.archivedMeetingsDescriptor)
        meetings = Self.listableMeetings(
            fetched,
            liveIDs: Self.archivedMeetingIDs(in: appState.dataStore.context)
        )
        refreshSearchMatches()
        await handlePendingAutoOpen()
        reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
    }

    static var archivedMeetingsDescriptor: FetchDescriptor<MeetingEntry> {
        var descriptor = archivedMeetingIDsDescriptor
        descriptor.sortBy = [SortDescriptor(\.startedAt, order: .reverse)]
        return descriptor
    }

    private static var archivedMeetingIDsDescriptor: FetchDescriptor<MeetingEntry> {
        FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.activeJSONLPath == nil })
    }

    static func archivedMeetingIDs(in context: ModelContext?) -> Set<PersistentIdentifier>? {
        (try? context?.fetchIdentifiers(archivedMeetingIDsDescriptor)).map(Set.init)
    }

    static func listableMeetings(
        _ meetings: [MeetingEntry],
        liveIDs: Set<PersistentIdentifier>?
    ) -> [MeetingEntry] {
        meetings.filter { meeting in
            !meeting.isDeleted
                && meeting.modelContext != nil
                && liveIDs?.contains(meeting.persistentModelID) != false
        }
    }

    // MARK: - Actions & Persistence

    private func handlePendingAutoOpen() async {
        guard let targetID = appState.pendingAutoOpenMeetingID else { return }
        if !meetings.contains(where: { $0.id == targetID }) {
            let fetched = await appState.dataStore.fetchInBackground(Self.archivedMeetingsDescriptor)
            meetings = Self.listableMeetings(
                fetched,
                liveIDs: Self.archivedMeetingIDs(in: appState.dataStore.context)
            )
        }
        guard let target = meetings.first(where: { $0.id == targetID }) else { return }
        folderFilter = .all
        searchText = ""
        appState.pendingAutoOpenMeetingID = nil
        selectRecordedMeeting(target)
    }

    private func preloadSearchTranscripts() async {
        let paths = meetings.compactMap { entry -> (UUID, String)? in
            guard cachedTranscripts[entry.id] == nil, let path = entry.markdownPath else { return nil }
            return (entry.id, path)
        }
        guard !paths.isEmpty else { return }
        let loaded = await Task.detached(priority: .utility) { () -> [UUID: String] in
            var map: [UUID: String] = [:]
            for (id, path) in paths {
                let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
                if let raw = try? String(contentsOf: url, encoding: .utf8),
                   let transcript = MeetingMarkdownExporter.extractTranscript(from: raw) {
                    map[id] = transcript
                }
            }
            return map
        }.value
        cachedTranscripts.merge(loaded) { _, new in new }
    }

    private func ensureWideWindow() {
        DispatchQueue.main.async {
            guard let window = hostWindowReference.window ?? NSApp.keyWindow else { return }
            let targetWidth = LayoutTier.wideMinWidth + 60
            guard window.frame.size.width < targetWidth else { return }
            var newFrame = window.frame
            newFrame.size.width = targetWidth
            if let screenFrame = window.screen?.visibleFrame {
                if newFrame.maxX > screenFrame.maxX {
                    newFrame.origin.x = max(screenFrame.minX, screenFrame.maxX - newFrame.size.width)
                }
                newFrame.size.width = min(newFrame.size.width, screenFrame.size.width)
            }
            window.setFrame(newFrame, display: true, animate: true)
        }
    }

    private func applyPendingMeetingSelectionIfNeeded() {
        guard let meetingID = appState.pendingSelectedMeetingID else { return }
        if let item = timelineItems.first(where: { $0.meeting?.id == meetingID }) {
            select(item: item)
            appState.pendingSelectedMeetingID = nil
        } else if !meetings.isEmpty {
            // Avoid keeping a stale pending selection stuck if the meeting was deleted or filtered out.
            appState.pendingSelectedMeetingID = nil
        }
    }

    private func select(item: MeetingTimelineItem) {
        flushAutosaveIfNeeded(for: selectedTimelineItem)
        applySelection(item)
    }

    private func applySelection(_ item: MeetingTimelineItem) {
        selectedItemID = item.id
        if let meeting = item.meeting {
            titleDraft = meeting.customTitle ?? ""
            userNotesDraft = meeting.userNotes ?? ""
            postNoteDraft = meeting.postMeetingNotes ?? ""
            speakerAliasDrafts = meeting.speakerAliases
        } else {
            titleDraft = item.calendarEvent?.title ?? ""
            userNotesDraft = ""
            postNoteDraft = ""
            speakerAliasDrafts = [:]
        }
    }

    private func clearSelectionAndDrafts() {
        selectedItemID = nil
        titleDraft = ""
        userNotesDraft = ""
        postNoteDraft = ""
        speakerAliasDrafts = [:]
    }

    enum CalendarRefreshDisposition: Equatable, Sendable {
        case apply
        case clear
        case ignoreStale
    }

    static func calendarRefreshDisposition(
        requestGeneration: UInt64,
        latestGeneration: UInt64,
        hintsEnabled: Bool,
        authorizationStatus: MeetingCalendarAuthorizationStatus
    ) -> CalendarRefreshDisposition {
        guard hintsEnabled && authorizationStatus == .authorized else {
            return .clear
        }
        return requestGeneration == latestGeneration ? .apply : .ignoreStale
    }

    static func shouldApplyCalendarRefreshResult(
        requestGeneration: UInt64,
        latestGeneration: UInt64,
        hintsEnabled: Bool,
        authorizationStatus: MeetingCalendarAuthorizationStatus
    ) -> Bool {
        calendarRefreshDisposition(
            requestGeneration: requestGeneration,
            latestGeneration: latestGeneration,
            hintsEnabled: hintsEnabled,
            authorizationStatus: authorizationStatus
        ) == .apply
    }

    static func reconciledSelectionID(
        currentSelectedItemID: String?,
        filteredItemIDs: [String],
        promotedItemIDByOriginatingID: [String: String] = [:]
    ) -> String? {
        if let currentSelectedItemID,
           let promotedID = promotedItemIDByOriginatingID[currentSelectedItemID],
           filteredItemIDs.contains(promotedID) {
            return promotedID
        }
        if let currentSelectedItemID, filteredItemIDs.contains(currentSelectedItemID) {
            return currentSelectedItemID
        }
        return filteredItemIDs.first
    }

    private func reconcileSelectionForCurrentFilter(flushingOutgoing outgoingItem: MeetingTimelineItem? = nil) {
        if let currentID = selectedItemID,
           let promotedID = promotedItemIDByOriginatingEventID[currentID],
           filteredTimelineItems.contains(where: { $0.id == promotedID }) {
            selectedItemID = promotedID
            return
        }
        if let id = selectedItemID, filteredTimelineItems.contains(where: { $0.id == id }) {
            return
        }
        flushAutosaveIfNeeded(for: outgoingItem)
        if let resolvedID = Self.reconciledSelectionID(
            currentSelectedItemID: selectedItemID,
            filteredItemIDs: filteredTimelineItems.map(\.id),
            promotedItemIDByOriginatingID: promotedItemIDByOriginatingEventID
        ),
           let first = filteredTimelineItems.first(where: { $0.id == resolvedID }) {
            applySelection(first)
        } else {
            clearSelectionAndDrafts()
        }
    }

    private func selectRecordedMeeting(_ meeting: MeetingEntry) {
        let itemID = "meeting:\(meeting.id.uuidString)"
        select(item: MeetingTimelineItem(
            id: itemID,
            section: .recorded,
            status: .recorded,
            sortDate: meeting.startedAt,
            meeting: meeting,
            calendarEvent: nil,
            hasActiveRecording: appState.meetingRecorderManager?.activeSession != nil,
            isBoundToActiveRecording: false
        ))
    }

    private func meetingDraftsDiffer(from meeting: MeetingEntry) -> Bool {
        let titleTrimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let userTrimmed = userNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let postTrimmed = postNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAliases = MeetingSpeakerAliasResolver.normalized(speakerAliasDrafts)
        return titleTrimmed != (meeting.customTitle ?? "")
            || userTrimmed != (meeting.userNotes ?? "")
            || postTrimmed != (meeting.postMeetingNotes ?? "")
            || normalizedAliases != meeting.speakerAliases
    }

    private func makeDraftSnapshot(
        for meeting: MeetingEntry,
        title: String? = nil,
        userNotes: String? = nil,
        postNotes: String? = nil,
        speakerAliases: MeetingSpeakerAliasMap? = nil
    ) -> MeetingDraftSnapshot {
        let rawTitle = (title ?? titleDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawUser = (userNotes ?? userNotesDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPost = (postNotes ?? postNoteDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = rawTitle.isEmpty ? nil : rawTitle
        let normalizedAliases = MeetingSpeakerAliasResolver.normalized(speakerAliases ?? speakerAliasDrafts)
        let effectiveTitle = MeetingMarkdownExporter.effectiveTitle(
            appName: meeting.detectedApp,
            customTitle: normalizedTitle,
            recordingOrigin: meeting.recordingOrigin
        )
        let headingTitle = MeetingMarkdownExporter.headingTitle(
            startedAt: meeting.startedAt,
            customTitle: normalizedTitle
        )
        let resolvedDisplayTitle = normalizedTitle ?? meeting.fallbackTitle
        return MeetingDraftSnapshot(
            meetingID: meeting.id,
            customTitle: normalizedTitle,
            userNotes: rawUser.isEmpty ? nil : rawUser,
            postMeetingNotes: rawPost.isEmpty ? nil : rawPost,
            userNotesRaw: rawUser,
            postMeetingNotesRaw: rawPost,
            speakerAliases: normalizedAliases,
            previousAliases: meeting.speakerAliases,
            markdownPath: meeting.markdownPath,
            effectiveTitle: effectiveTitle,
            headingTitle: headingTitle,
            displayTitle: resolvedDisplayTitle
        )
    }

    private func handleDraftMutation() {
        draftRevision &+= 1
        scheduleAutosaveIfNeeded()
    }

    private func scheduleAutosaveIfNeeded() {
        autosaveTask?.cancel()
        if let meeting = selectedTimelineItem?.meeting {
            guard meetingDraftsDiffer(from: meeting) else { return }
            let meetingID = meeting.id
            autosaveTask = Task { @MainActor in
                try? await Task.sleep(for: Self.autosaveDelay)
                guard !Task.isCancelled,
                      let current = selectedTimelineItem?.meeting,
                      current.id == meetingID,
                      meetingDraftsDiffer(from: current) else { return }
                let snapshot = makeDraftSnapshot(for: current)
                await saveMeetingSnapshot(snapshot, existingEntry: current, reloadTimeline: false)
            }
        } else if let event = selectedTimelineItem?.calendarEvent,
                  !userNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let eventID = event.id
            let originatingItemID = selectedTimelineItem?.id
            autosaveTask = Task { @MainActor in
                try? await Task.sleep(for: Self.autosaveDelay)
                guard !Task.isCancelled,
                      selectedTimelineItem?.calendarEvent?.id == eventID,
                      selectedTimelineItem?.meeting == nil else { return }
                let typedTitle = titleDraft
                let typedNotes = userNotesDraft
                await promoteCalendarEventToMeetingWithNotes(
                    event: event,
                    typedTitle: typedTitle,
                    typedNotes: typedNotes,
                    originatingItemID: originatingItemID
                )
            }
        }
    }

    private func flushAutosaveIfNeeded(for outgoing: MeetingTimelineItem? = nil) {
        autosaveTask?.cancel()
        autosaveTask = nil
        let target = outgoing ?? selectedTimelineItem
        if let meeting = target?.meeting, meetingDraftsDiffer(from: meeting) {
            let snapshot = makeDraftSnapshot(for: meeting)
            Task { await saveMeetingSnapshot(snapshot, existingEntry: meeting, reloadTimeline: false) }
        } else if let event = target?.calendarEvent,
                  target?.meeting == nil,
                  (!userNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || inFlightCalendarPromotions[event.occurrenceKey] != nil) {
            let typedTitle = titleDraft
            let typedNotes = userNotesDraft
            let originatingItemID = target?.id
            pendingCalendarPromotionDrafts[event.occurrenceKey] = PendingPromotionDraft(title: typedTitle, notes: typedNotes)
            Task {
                _ = await promoteCalendarEventToMeetingWithNotes(
                    event: event,
                    typedTitle: typedTitle,
                    typedNotes: typedNotes,
                    originatingItemID: originatingItemID
                )
            }
        }
    }

    @discardableResult
    private func promoteCalendarEventToMeetingWithNotes(
        event: MeetingCalendarEvent,
        typedTitle: String,
        typedNotes: String,
        originatingItemID: String?
    ) async -> UUID? {
        let promotionKey = event.occurrenceKey
        pendingCalendarPromotionDrafts[promotionKey] = PendingPromotionDraft(title: typedTitle, notes: typedNotes)
        if let existingPromotion = inFlightCalendarPromotions[promotionKey] {
            return await existingPromotion.value
        }

        let task = Task<UUID?, Never> { @MainActor in
            let meeting = await appState.createManualNotesMeeting(for: event)
            let promotedID = "meeting:\(meeting.id.uuidString)"
            if let originatingItemID {
                promotedItemIDByOriginatingEventID[originatingItemID] = promotedID
            }
            defer {
                if let originatingItemID {
                    promotedItemIDByOriginatingEventID.removeValue(forKey: originatingItemID)
                }
            }
            while true {
                let pending = pendingCalendarPromotionDrafts.removeValue(forKey: promotionKey)
                let stillOnOrigin = originatingItemID != nil
                    && (selectedItemID == originatingItemID || selectedItemID == promotedID)
                let latestTitle = stillOnOrigin ? titleDraft : (pending?.title ?? typedTitle)
                let latestNotes = stillOnOrigin ? userNotesDraft : (pending?.notes ?? typedNotes)
                let revisionAtSave = draftRevision

                let resolvedTitle = latestTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (meeting.customTitle ?? "")
                    : latestTitle
                let snapshot = makeDraftSnapshot(
                    for: meeting,
                    title: resolvedTitle,
                    userNotes: latestNotes,
                    postNotes: meeting.postMeetingNotes ?? "",
                    speakerAliases: meeting.speakerAliases
                )
                await saveMeetingSnapshot(snapshot, existingEntry: meeting, reloadTimeline: false)
                if pendingCalendarPromotionDrafts[promotionKey] != nil {
                    continue
                }
                await loadMeetings()
                if pendingCalendarPromotionDrafts[promotionKey] != nil {
                    continue
                }
                if originatingItemID != nil
                    && (selectedItemID == originatingItemID || selectedItemID == promotedID) {
                    selectedItemID = promotedID
                    if draftRevision == revisionAtSave {
                        titleDraft = resolvedTitle
                        userNotesDraft = latestNotes
                        postNoteDraft = meeting.postMeetingNotes ?? ""
                        speakerAliasDrafts = meeting.speakerAliases
                    } else {
                        scheduleAutosaveIfNeeded()
                    }
                }
                break
            }
            return meeting.id
        }
        inFlightCalendarPromotions[promotionKey] = task
        defer { inFlightCalendarPromotions.removeValue(forKey: promotionKey) }
        return await task.value
    }

    private func saveMeetingChanges(for meeting: MeetingEntry, reloadTimeline: Bool = true) async {
        let snapshot = makeDraftSnapshot(for: meeting)
        await saveMeetingSnapshot(snapshot, existingEntry: meeting, reloadTimeline: reloadTimeline)
    }

    private func saveMeetingSnapshot(
        _ snapshot: MeetingDraftSnapshot,
        existingEntry: MeetingEntry? = nil,
        reloadTimeline: Bool = true
    ) async {
        if let entry = existingEntry, entry.id == snapshot.meetingID {
            entry.customTitle = snapshot.customTitle
            entry.userNotes = snapshot.userNotes
            entry.postMeetingNotes = snapshot.postMeetingNotes
            entry.speakerAliases = snapshot.speakerAliases
        }
        appState.feedManager.updateMeetingTitle(id: snapshot.meetingID, title: snapshot.displayTitle)

        let meetingID = snapshot.meetingID
        _ = await appState.dataStore.performBackgroundWrite { context in
            var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == meetingID })
            descriptor.fetchLimit = 1
            guard let persisted = try? context.fetch(descriptor).first else { return }
            persisted.customTitle = snapshot.customTitle
            persisted.userNotes = snapshot.userNotes
            persisted.postMeetingNotes = snapshot.postMeetingNotes
            persisted.speakerAliases = snapshot.speakerAliases
        }

        if let path = snapshot.markdownPath {
            let didPatch = await appState.archiveWriter.patchMeetingArchive(
                markdownPath: path,
                effectiveTitle: snapshot.effectiveTitle,
                headingTitle: snapshot.headingTitle,
                userNotes: snapshot.userNotesRaw,
                postMeetingNotes: snapshot.postMeetingNotesRaw,
                oldSpeakerAliases: snapshot.previousAliases,
                newSpeakerAliases: snapshot.speakerAliases
            )
            if !didPatch {
                appState.notchCoordinator.showError("Could not update meeting archive file", subtype: .generic)
            }
        }
        refreshSearchMatches()
        enrollVoiceprintsFromRenamedAliases(
            meetingID: snapshot.meetingID,
            previousAliases: snapshot.previousAliases,
            newAliases: snapshot.speakerAliases,
            attendeeNames: existingEntry?.attendeeNames ?? [],
            attendeeEmails: existingEntry?.attendeeEmails ?? []
        )
        if reloadTimeline {
            await loadMeetings()
        }
    }

    private func enrollVoiceprintsFromRenamedAliases(
        meetingID: UUID,
        previousAliases: MeetingSpeakerAliasMap,
        newAliases: MeetingSpeakerAliasMap,
        attendeeNames: [String],
        attendeeEmails: [String]
    ) {
        guard SettingsManager.shared.meetingVoiceprintLearningEnabled else { return }

        let allParticipantKeys = Set(previousAliases.keys).union(newAliases.keys)
            .filter { $0.hasPrefix("participant:") }
        var changedAliases: [(storageKey: String, previousName: String?, newName: String?)] = []
        for key in allParticipantKeys.sorted() {
            let prev = previousAliases[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = newAliases[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normPrev = (prev?.isEmpty == false) ? prev : nil
            let normNext = (next?.isEmpty == false) ? next : nil
            guard normPrev != normNext else { continue }
            changedAliases.append((storageKey: key, previousName: normPrev, newName: normNext))
        }
        guard !changedAliases.isEmpty else { return }

        let attendeePairs = MeetingPerson.pair(names: attendeeNames, emails: attendeeEmails)
        let vault = MeetingVoiceprintVault()
        let clearGeneration = vault.currentClearGeneration()

        let previousTask = MeetingAliasVoiceprintQueue.pendingTask
        MeetingAliasVoiceprintQueue.pendingTask = Task.detached(priority: .utility) {
            _ = await previousTask?.value
            func resolvedEmail(for displayName: String) -> String? {
                let matchingEmails = attendeePairs.compactMap { person -> String? in
                    guard person.name?.caseInsensitiveCompare(displayName) == .orderedSame
                            || person.email?.caseInsensitiveCompare(displayName) == .orderedSame else {
                        return nil
                    }
                    return person.email
                }
                return Set(matchingEmails).count == 1 ? matchingEmails.first : nil
            }

            let clusters = vault.loadMeetingClusterEmbeddings(meetingID: meetingID) ?? []
            let clusterByKey = Dictionary(uniqueKeysWithValues: clusters.map { ($0.storageKey, $0) })

            for item in changedAliases {
                let cluster = clusterByKey[item.storageKey]
                _ = try? vault.replaceMeetingContribution(
                    meetingID: meetingID,
                    previousDisplayName: item.previousName,
                    previousEmail: item.previousName.flatMap { resolvedEmail(for: $0) },
                    newDisplayName: item.newName,
                    newEmail: item.newName.flatMap { resolvedEmail(for: $0) },
                    embedding: cluster?.embedding,
                    speechSeconds: cluster?.cleanSpeechSeconds ?? 0,
                    expectedClearGeneration: clearGeneration
                )
            }
        }
    }

    private func startRecordingFromPrep(_ meeting: MeetingEntry) {
        guard meeting.isPrepEligible else { return }
        let pendingSnapshot = meetingDraftsDiffer(from: meeting) ? makeDraftSnapshot(for: meeting) : nil
        Task {
            if let pendingSnapshot {
                await saveMeetingSnapshot(pendingSnapshot, existingEntry: meeting, reloadTimeline: false)
            }
            let baseContext = meeting.captureContext ?? .adHoc(title: meeting.customTitle, recordingOrigin: .manual)
            let liveContext = MeetingCaptureContext(
                calendarEventID: baseContext.calendarEventID,
                scheduledStartAt: baseContext.scheduledStartAt,
                scheduledEndAt: baseContext.scheduledEndAt,
                organizerName: baseContext.organizerName,
                attendeeNames: baseContext.attendeeNames,
                attendeeEmails: baseContext.attendeeEmails,
                conferencingURL: baseContext.conferencingURL,
                calendarName: baseContext.calendarName,
                title: meeting.customTitle ?? baseContext.title,
                recordingOrigin: baseContext.recordingOrigin == .manualNotes ? .manual : baseContext.recordingOrigin
            )
            await appState.startMeetingRecording(
                suggestedTitle: meeting.customTitle,
                captureContext: liveContext,
                startOrigin: .meetingsTab,
                prepEntryID: meeting.id,
                selectedTemplateID: meeting.templateID
            )
            await loadMeetings()
        }
    }

    private func handlePrimaryAction(for item: MeetingTimelineItem) {
        guard let event = item.calendarEvent, !item.isBoundToActiveRecording else { return }
        if appState.meetingRecorderManager?.isRecording == true {
            handleRebind(to: event)
        } else {
            handleRecord(for: event)
        }
    }

    private func handleRecord(for event: MeetingCalendarEvent) {
        let shouldPromote = selectedTimelineItem?.calendarEvent?.occurrenceKey == event.occurrenceKey
            && selectedTimelineItem?.meeting == nil
            && (!userNotesDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || inFlightCalendarPromotions[event.occurrenceKey] != nil)
        let typedTitle = titleDraft
        let typedNotes = userNotesDraft
        let originatingItemID = selectedTimelineItem?.id
        Task {
            var prepEntryID: UUID?
            if shouldPromote {
                prepEntryID = await promoteCalendarEventToMeetingWithNotes(
                    event: event,
                    typedTitle: typedTitle,
                    typedNotes: typedNotes,
                    originatingItemID: originatingItemID
                )
            } else if let inFlight = inFlightCalendarPromotions[event.occurrenceKey] {
                prepEntryID = await inFlight.value
            }
            await appState.startMeetingRecording(
                suggestedTitle: event.title,
                captureContext: event.captureContext(origin: .manual),
                startOrigin: .calendar,
                prepEntryID: prepEntryID
            )
            await loadMeetings()
            await refreshCalendarEvents()
        }
    }

    private func handleRebind(to event: MeetingCalendarEvent) {
        Task {
            await appState.rebindActiveMeeting(to: event)
            await loadMeetings()
        }
    }

    private func startInstantMeetingRecording(
        title: String?,
        captureModeOverride: MeetingCaptureMode?,
        selectedTemplateID: String?
    ) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (trimmed?.isEmpty == false) ? trimmed! : Self.suggestedInstantMeetingTitle()
        Task {
            await appState.startMeetingRecording(
                suggestedTitle: resolvedTitle,
                captureContext: .adHoc(title: resolvedTitle, recordingOrigin: .manual),
                startOrigin: .quickStart,
                captureModeOverride: captureModeOverride,
                selectedTemplateID: selectedTemplateID
            )
            await loadMeetings()
            await refreshCalendarEvents()
        }
    }

    private func createOfflineNotesMeeting(title: String?, templateID: String?) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFolderID: String? = {
            if case .folder(let id) = folderFilter { return id }
            return nil
        }()
        Task {
            let meeting = await appState.createAdHocManualNotesMeeting(
                title: (trimmed?.isEmpty == false) ? trimmed : nil
            )
            if let templateID {
                meeting.templateID = templateID
            }
            if let activeFolderID {
                meeting.folderID = activeFolderID
            }
            _ = appState.dataStore.saveChanges()
            if isSearchActive {
                searchText = ""
            }
            if folderFilter == .pinned {
                folderFilter = .all
            }
            await loadMeetings()
            selectRecordedMeeting(meeting)
        }
    }

    private func createManualNotesMeeting(for event: MeetingCalendarEvent) {
        Task {
            let meeting = await appState.createManualNotesMeeting(for: event)
            await loadMeetings()
            selectRecordedMeeting(meeting)
        }
    }

    private func togglePin(for meeting: MeetingEntry) {
        let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
        meeting.pinned.toggle()
        _ = appState.dataStore.saveChanges()
        refreshSearchMatches()
        reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
    }

    private func assignFolder(_ folderID: String?, to meeting: MeetingEntry) {
        let outgoing = selectedItemID.flatMap { id in timelineItems.first { $0.id == id } }
        appState.meetingFolderStore.assign(folderID: folderID, to: meeting)
        _ = appState.dataStore.saveChanges()
        refreshSearchMatches()
        reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
    }

    private func regenerateNotes(for meeting: MeetingEntry, templateID: String?) {
        guard !isRegeneratingEnhanced else { return }
        isRegeneratingEnhanced = true
        Task {
            if meetingDraftsDiffer(from: meeting) {
                await saveMeetingChanges(for: meeting, reloadTimeline: false)
            }
            _ = await appState.regenerateEnhancedNotes(for: meeting, templateID: templateID)
            isRegeneratingEnhanced = false
        }
    }

    nonisolated static func normalizedChecklistComparisonText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    struct ChecklistLineMetadata: Sendable, Equatable {
        let cleanedText: String
        let normalizedCleanedText: String
        let rawMetadataSegments: [String]
        let metadataSegments: [String]
        let timestampOffsets: [TimeInterval]
    }

    nonisolated static func extractChecklistLineMetadata(_ rawBody: String) -> ChecklistLineMetadata {
        let timestampOffsets = MeetingEnhancedNotes.extractTimestampOffsets(from: rawBody)
        var text = rawBody
            .replacingOccurrences(of: #"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var rawSegments: [String] = []
        // Strip trailing italicized owner/due metadata even when parenthesized text is nested.
        while true {
            let metaRange: Range<String.Index>?
            let closeOffset: Int
            if text.hasSuffix(")*") {
                metaRange = text.range(of: "*(", options: .backwards)
                closeOffset = 2
            } else if text.hasSuffix(")") {
                metaRange = text.range(of: " *(", options: .backwards)
                closeOffset = 1
            } else {
                metaRange = nil
                closeOffset = 0
            }
            guard let metaRange else { break }
            let candidate = String(text[..<metaRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { break }

            let innerStart = metaRange.upperBound
            let innerEnd = text.index(text.endIndex, offsetBy: -closeOffset)
            if innerStart < innerEnd {
                let inner = String(text[innerStart..<innerEnd])
                let parts = inner
                    .components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                rawSegments.insert(contentsOf: parts, at: 0)
            }
            text = candidate
        }

        let cleanedText = text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCleanedText = normalizedChecklistComparisonText(cleanedText)
        let metadataSegments = rawSegments
            .map { normalizedChecklistComparisonText($0) }
            .filter { !$0.isEmpty }
        return ChecklistLineMetadata(
            cleanedText: cleanedText,
            normalizedCleanedText: normalizedCleanedText,
            rawMetadataSegments: rawSegments,
            metadataSegments: metadataSegments,
            timestampOffsets: timestampOffsets
        )
    }

    nonisolated static func cleanedChecklistItemText(_ rawBody: String) -> String {
        extractChecklistLineMetadata(rawBody).cleanedText
    }

    private nonisolated static func metadataSegmentScore(
        expected: String?,
        segments: [String],
        exactWeight: Int
    ) -> Int {
        guard let expected else { return 0 }
        let normalized = normalizedChecklistComparisonText(expected)
        guard !normalized.isEmpty else { return 0 }
        guard !segments.isEmpty else { return -1 }
        if segments.contains(normalized) {
            return exactWeight
        }
        if segments.contains(where: { $0.contains(normalized) || normalized.contains($0) }) {
            return exactWeight / 2
        }
        return -exactWeight
    }

    nonisolated static func timestampSimilarityScore(
        _ lhs: TimeInterval,
        _ rhs: TimeInterval
    ) -> Int {
        let sameDisplayedSecond = max(0, Int(lhs)) == max(0, Int(rhs))
        let delta = abs(lhs - rhs)
        // Prioritize matching rendered `[m:ss]` citation second over sub-second proximity across second boundaries.
        if sameDisplayedSecond {
            return delta < 0.05 ? 5 : 4
        }
        if delta <= 1.0 {
            return 2
        }
        return -3
    }

    nonisolated static func checklistMetadataMatchScore(
        item: MeetingActionItem,
        lineMetadata: ChecklistLineMetadata
    ) -> Int {
        var score = metadataSegmentScore(
            expected: item.owner,
            segments: lineMetadata.metadataSegments,
            exactWeight: 4
        )
        score += metadataSegmentScore(
            expected: item.dueDate,
            segments: lineMetadata.metadataSegments,
            exactWeight: 2
        )
        if let timestamp = item.sourceTimestamp {
            if lineMetadata.timestampOffsets.isEmpty {
                score -= 1
            } else if let bestTimestampScore = lineMetadata.timestampOffsets
                .map({ timestampSimilarityScore(timestamp, $0) })
                .max() {
                score += bestTimestampScore
            }
        }
        return score
    }

    private nonisolated static func actionItemPairSimilarityScore(
        _ lhs: MeetingActionItem,
        _ rhs: MeetingActionItem
    ) -> Int {
        var score = 0
        let lhsOwner = lhs.owner.map(normalizedChecklistComparisonText) ?? ""
        let rhsOwner = rhs.owner.map(normalizedChecklistComparisonText) ?? ""
        if !lhsOwner.isEmpty && !rhsOwner.isEmpty {
            score += (lhsOwner == rhsOwner) ? 4 : -4
        } else if lhsOwner != rhsOwner {
            score -= 1
        }
        let lhsDue = lhs.dueDate.map(normalizedChecklistComparisonText) ?? ""
        let rhsDue = rhs.dueDate.map(normalizedChecklistComparisonText) ?? ""
        if !lhsDue.isEmpty && !rhsDue.isEmpty {
            score += (lhsDue == rhsDue) ? 2 : -2
        } else if lhsDue != rhsDue {
            score -= 1
        }
        if let tsA = lhs.sourceTimestamp, let tsB = rhs.sourceTimestamp {
            score += timestampSimilarityScore(tsA, tsB)
        } else if (lhs.sourceTimestamp == nil) != (rhs.sourceTimestamp == nil) {
            score -= 1
        }
        return score
    }

    private nonisolated static func parseChecklistLine(
        _ line: String
    ) -> (leadingWhitespace: String, isChecked: Bool, remainder: String, metadata: ChecklistLineMetadata)? {
        let leading = String(line.prefix { $0 == " " || $0 == "\t" })
        let rest = line.dropFirst(leading.count)
        let isChecked: Bool
        let afterMarker: Substring
        if rest.hasPrefix("- [ ] ") {
            isChecked = false
            afterMarker = rest.dropFirst(6)
        } else if rest.hasPrefix("- [x] ") || rest.hasPrefix("- [X] ") {
            isChecked = true
            afterMarker = rest.dropFirst(6)
        } else {
            return nil
        }
        let remainder = String(afterMarker)
        let metadata = extractChecklistLineMetadata(remainder)
        return (leading, isChecked, remainder, metadata)
    }

    nonisolated static func setChecklistState(
        for actionItem: MeetingActionItem,
        isCompleted targetCompleted: Bool,
        in enhancedNotes: inout String?
    ) -> Bool {
        guard let md = enhancedNotes else { return false }
        let targetNormalized = normalizedChecklistComparisonText(cleanedChecklistItemText(actionItem.text))
        guard !targetNormalized.isEmpty else { return false }

        var lines = md.components(separatedBy: "\n")
        var bestCandidate: (index: Int, score: Int, needsStateFlip: Bool)?
        for (index, line) in lines.enumerated() {
            guard let parsed = parseChecklistLine(line) else { continue }
            let matches = normalizedChecklistComparisonText(parsed.remainder) == targetNormalized
                || parsed.metadata.normalizedCleanedText == targetNormalized
            guard matches else { continue }
            let score = checklistMetadataMatchScore(item: actionItem, lineMetadata: parsed.metadata)
            let needsStateFlip = parsed.isChecked != targetCompleted
            if let currentBest = bestCandidate {
                let isBetter = score > currentBest.score
                    || (score == currentBest.score && needsStateFlip && !currentBest.needsStateFlip)
                if isBetter {
                    bestCandidate = (index, score, needsStateFlip)
                }
            } else {
                bestCandidate = (index, score, needsStateFlip)
            }
        }

        guard let targetLineIndex = bestCandidate?.index,
              let parsed = parseChecklistLine(lines[targetLineIndex]) else {
            return false
        }

        let box = targetCompleted ? "[x]" : "[ ]"
        lines[targetLineIndex] = "\(parsed.leadingWhitespace)- \(box) \(parsed.remainder)"
        enhancedNotes = lines.joined(separator: "\n")
        return true
    }

    nonisolated static func applyActionItemToggle(
        _ actionItem: MeetingActionItem,
        items: inout [MeetingActionItem],
        enhancedNotes: inout String?
    ) -> Bool {
        let targetCompleted: Bool
        let resolvedChecklistItem: MeetingActionItem
        let resolvedIndex: Int? = {
            if let idMatch = items.firstIndex(where: { $0.id == actionItem.id }) {
                return idMatch
            }
            let targetNormalized = normalizedChecklistComparisonText(cleanedChecklistItemText(actionItem.text))
            guard !targetNormalized.isEmpty else { return nil }
            let textMatches = items.indices.filter {
                normalizedChecklistComparisonText(cleanedChecklistItemText(items[$0].text)) == targetNormalized
            }
            guard !textMatches.isEmpty else { return nil }
            if textMatches.count == 1 {
                let onlyIdx = textMatches[0]
                return actionItemPairSimilarityScore(items[onlyIdx], actionItem) >= -2 ? onlyIdx : nil
            }
            let bestIdx = textMatches.max { lhs, rhs in
                let lhsScore = actionItemPairSimilarityScore(items[lhs], actionItem)
                let rhsScore = actionItemPairSimilarityScore(items[rhs], actionItem)
                if lhsScore != rhsScore {
                    return lhsScore < rhsScore
                }
                let lhsSameCompleted = items[lhs].isCompleted == actionItem.isCompleted
                let rhsSameCompleted = items[rhs].isCompleted == actionItem.isCompleted
                if lhsSameCompleted != rhsSameCompleted {
                    return !lhsSameCompleted && rhsSameCompleted
                }
                return lhs > rhs
            }
            guard let bestIdx, actionItemPairSimilarityScore(items[bestIdx], actionItem) >= 0 else {
                return nil
            }
            return bestIdx
        }()

        if let idx = resolvedIndex {
            items[idx].isCompleted.toggle()
            targetCompleted = items[idx].isCompleted
            resolvedChecklistItem = items[idx]
        } else {
            var copy = actionItem
            copy.isCompleted.toggle()
            items.append(copy)
            targetCompleted = copy.isCompleted
            resolvedChecklistItem = copy
        }

        return setChecklistState(for: resolvedChecklistItem, isCompleted: targetCompleted, in: &enhancedNotes)
    }

    private func toggleActionItem(_ actionItem: MeetingActionItem, for meeting: MeetingEntry) {
        var items = meeting.actionItems
        var md = meeting.enhancedNotes
        let updatedEnhancedInPlace = Self.applyActionItemToggle(
            actionItem,
            items: &items,
            enhancedNotes: &md
        )
        meeting.actionItems = items
        meeting.enhancedNotes = md
        _ = appState.dataStore.saveChanges()

        if let markdownPath = meeting.markdownPath {
            let updatedEnhanced = updatedEnhancedInPlace ? meeting.enhancedNotes : nil
            let actionBody = items.map { item -> String in
                let box = item.isCompleted ? "[x]" : "[ ]"
                var tags: [String] = []
                if let owner = item.owner { tags.append(owner) }
                if let due = item.dueDate { tags.append(due) }
                let meta = tags.isEmpty ? "" : " *(\(tags.joined(separator: " · ")))*"
                return "- \(box) \(item.text)\(meta)"
            }.joined(separator: "\n")
            let writer = appState.archiveWriter
            Task {
                if let updatedEnhanced {
                    _ = await writer.rewriteMeetingSection(
                        markdownPath: markdownPath,
                        heading: "Enhanced Notes",
                        body: updatedEnhanced
                    )
                } else if !actionBody.isEmpty {
                    _ = await writer.rewriteMeetingSection(
                        markdownPath: markdownPath,
                        heading: "Action Items",
                        body: actionBody
                    )
                }
            }
        }
    }

    private func askQuestion(for meeting: MeetingEntry, question: String, recipe: MeetingAskRecipe?) {
        guard !isAskingQuestion else { return }
        isAskingQuestion = true
        Task {
            _ = await appState.askMeetingQuestion(for: meeting, question: question, recipe: recipe)
            isAskingQuestion = false
        }
    }

    private func clearChatHistory(for meeting: MeetingEntry) {
        meeting.chatHistory = []
        _ = appState.dataStore.saveChanges()
    }

    private func exportMeeting(_ meeting: MeetingEntry, format: MeetingExportFormat) {
        let transcript: String? = (meeting.refinedTranscriptPath ?? meeting.markdownPath).flatMap { path in
            let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return MeetingMarkdownExporter.extractTranscript(from: raw)
        }

        let payload = MeetingRichExportBuilder.Payload(
            title: titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? meeting.displayTitle
                : titleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
            startedAt: meeting.startedAt,
            durationSeconds: meeting.durationSeconds,
            attendees: meeting.attendeeNames,
            organizerName: meeting.organizerName,
            enhancedNotes: meeting.enhancedNotes,
            humanNotes: userNotesDraft,
            postMeetingNotes: postNoteDraft,
            actionItems: meeting.actionItems,
            bookmarks: meeting.bookmarks,
            transcript: transcript,
            speakerAliases: speakerAliasDrafts
        )

        let pasteboard = NSPasteboard.general
        switch format {
        case .richNotes:
            MeetingRichExportBuilder.copyRichNotesToPasteboard(payload)
            appState.notchCoordinator.showDone("Rich notes copied")
        case .markdown:
            pasteboard.clearContents()
            pasteboard.setString(MeetingRichExportBuilder.cleanNotesMarkdown(payload), forType: .string)
            appState.notchCoordinator.showDone("Markdown copied")
        case .slack:
            pasteboard.clearContents()
            pasteboard.setString(MeetingRichExportBuilder.slackFormatted(payload), forType: .string)
            appState.notchCoordinator.showDone("Copied for Slack")
        case .plainText:
            pasteboard.clearContents()
            pasteboard.setString(MeetingRichExportBuilder.plainText(payload), forType: .string)
            appState.notchCoordinator.showDone("Text copied")
        case .transcript:
            guard let transcript else {
                appState.notchCoordinator.showError("No transcript found", subtype: .generic)
                return
            }
            pasteboard.clearContents()
            pasteboard.setString(transcript, forType: .string)
            appState.notchCoordinator.showDone("Transcript copied")
        case .localRecap:
            guard let recap = MeetingRecapShareBuilder.localRecapText(for: meeting) else {
                appState.notchCoordinator.showError("Add a summary before copying", subtype: .generic)
                return
            }
            pasteboard.clearContents()
            pasteboard.setString(recap, forType: .string)
            appState.notchCoordinator.showDone("Recap copied")
        }
    }

    // MARK: - Calendar & Lifecycle Actions

    private func refreshCalendarEvents() async {
        calendarRefreshGeneration &+= 1
        let requestGeneration = calendarRefreshGeneration
        let source = appState.calendarHintSource
        let status = source.authorizationStatus
        calendarAuthStatus = status

        guard appState.settingsManager.meetingUseCalendarHints, status == .authorized else {
            let outgoing = selectedTimelineItem
            calendarEvents = []
            hasCompletedCalendarRefresh = true
            calendarRefreshSummary = nil
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
            return
        }
        let result = await source.calendarEventRefreshResultForMeetingsTab()
        let currentStatus = source.authorizationStatus
        calendarAuthStatus = currentStatus
        switch Self.calendarRefreshDisposition(
            requestGeneration: requestGeneration,
            latestGeneration: calendarRefreshGeneration,
            hintsEnabled: appState.settingsManager.meetingUseCalendarHints,
            authorizationStatus: currentStatus
        ) {
        case .clear:
            let outgoing = selectedTimelineItem
            calendarEvents = []
            calendarRefreshSummary = nil
            hasCompletedCalendarRefresh = true
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
        case .ignoreStale:
            return
        case .apply:
            let outgoing = selectedTimelineItem
            calendarEvents = result.events
            calendarRefreshSummary = result.summary
            hasCompletedCalendarRefresh = true
            reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
        }
    }

    private func refreshMeetingList() async {
        guard !isRefreshingMeetingList else { return }
        isRefreshingMeetingList = true
        defer { isRefreshingMeetingList = false }
        await loadMeetings()
        await refreshCalendarEvents()
    }

    private func startCalendarRefreshTimer() {
        calendarRefreshTimer?.invalidate()
        calendarRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in await refreshCalendarEvents() }
        }
    }

    private func stopCalendarRefreshTimer() {
        calendarRefreshTimer?.invalidate()
        calendarRefreshTimer = nil
    }

    private func isAutoRecordArmed(for event: MeetingCalendarEvent) -> Bool {
        appState.settingsManager.meetingTimelineAutoRecordEventIDs.contains(event.id)
    }

    private func toggleAutoRecord(for event: MeetingCalendarEvent) {
        var ids = Set(appState.settingsManager.meetingTimelineAutoRecordEventIDs)
        if ids.contains(event.id) { ids.remove(event.id) } else { ids.insert(event.id) }
        appState.settingsManager.meetingTimelineAutoRecordEventIDs = Array(ids).sorted()
    }

    private func toggleIgnored(for event: MeetingCalendarEvent) {
        var ids = Set(appState.settingsManager.meetingTimelineIgnoredEventIDs)
        if ids.contains(event.id) { ids.remove(event.id) } else { ids.insert(event.id) }
        appState.settingsManager.meetingTimelineIgnoredEventIDs = Array(ids).sorted()
    }

    private func hideEventFromTimeline(_ event: MeetingCalendarEvent) {
        let outgoing = selectedTimelineItem
        var ids = Set(appState.settingsManager.meetingTimelineHiddenEventIDs)
        ids.insert(event.id)
        appState.settingsManager.meetingTimelineHiddenEventIDs = Array(ids).sorted()
        if outgoing?.calendarEvent?.id == event.id {
            selectedItemID = nil
        }
        reconcileSelectionForCurrentFilter(flushingOutgoing: outgoing)
    }

    private func importAudioFile(for event: MeetingCalendarEvent? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Import Meeting Recording"
        panel.allowedContentTypes = [.audio, .mpeg4Audio, .mp3, .wav, .aiff]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let manager = appState.meetingRecorderManager else { return }

        isImporting = true
        Task {
            if let event {
                _ = await appState.importMeetingAudio(for: event, url: url)
            } else {
                _ = await manager.importAudioFile(url: url)
            }
            isImporting = false
            await loadMeetings()
        }
    }

    private func distillMeeting(_ meeting: MeetingEntry, prompt: String) {
        guard let path = meeting.markdownPath else { return }
        let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
        guard let markdown = try? String(contentsOf: url, encoding: .utf8),
              let transcript = MeetingMarkdownExporter.extractTranscript(from: markdown) else { return }

        let decision = appState.premiumFeatureDecision(for: .memoDistillation)
        if case .blocked = decision {
            appState.openProWalkthrough(feature: .memoDistillation, source: "meeting_distill")
            return
        }

        isDistillingMeeting = true
        let allowFree = decision.consumesDailyUseOnSuccess
        let requestText = "\(prompt)\n\nMeeting: \(meeting.displayTitle)\n\nTranscript:\n\(transcript)"
        Task {
            let result = await appState.convexClient.processMemo(text: requestText, allowFreeUsage: allowFree)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let result, !result.isEmpty {
                if allowFree {
                    appState.recordSuccessfulPremiumFeatureUse(feature: .memoDistillation, source: "meeting_distill")
                }
                meeting.distilledSummary = result
                _ = appState.dataStore.saveChanges()
            }
            isDistillingMeeting = false
        }
    }

    private func cachedSharedRecapURL(for meetingID: UUID) -> URL? {
        guard let entry = sharedRecapURLsByMeetingID[meetingID], entry.isValid() else { return nil }
        return entry.url
    }

    nonisolated static func allowsPublicRecapShare(decision: PremiumFeatureAccessDecision) -> Bool {
        if case .unlimited = decision {
            return true
        }
        return false
    }

    private func sharePublicRecap(for meeting: MeetingEntry, delivery: MeetingRecapPublicLinkDelivery) {
        guard sharingRecapMeetingID == nil else { return }
        if let existing = cachedSharedRecapURL(for: meeting.id) {
            deliverSharedRecap(existing, for: meeting, delivery: delivery)
            return
        }
        guard let payload = MeetingRecapShareBuilder.payload(for: meeting) else {
            appState.notchCoordinator.showError("Add a summary before sharing", subtype: .generic)
            return
        }
        let decision = appState.premiumFeatureDecision(for: .meetingSummaries)
        switch decision {
        case .blocked(let reason):
            _ = appState.presentPremiumUpgrade(for: .meetingSummaries, source: "meeting_recap_share", reason: reason)
            return
        case .freeUseAvailable:
            appState.openProWalkthrough(feature: .meetingSummaries, source: "meeting_recap_share")
            return
        case .unlimited:
            break
        }
        sharingRecapMeetingID = meeting.id
        Task {
            do {
                let expiresInDays = MeetingRecapSharePolicy.defaultExpirationDays
                let result = try await appState.convexClient.createMeetingRecapShare(
                    payload: payload,
                    expiresInDays: expiresInDays
                )
                sharedRecapURLsByMeetingID[meeting.id] = SharedRecapURLCacheEntry(
                    url: result.url,
                    expiresAt: Date().addingTimeInterval(TimeInterval(expiresInDays) * 86_400)
                )
                deliverSharedRecap(result.url, for: meeting, delivery: delivery)
            } catch is CancellationError {
                // The account changed while sharing: not an error to show.
            } catch {
                appState.notchCoordinator.showError("Could not share recap", subtype: .generic)
            }
            if sharingRecapMeetingID == meeting.id {
                sharingRecapMeetingID = nil
            }
        }
    }

    private func deliverSharedRecap(
        _ url: URL,
        for meeting: MeetingEntry,
        delivery: MeetingRecapPublicLinkDelivery
    ) {
        switch delivery {
        case .copyLink:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            if selectedTimelineItem?.meeting?.id == meeting.id {
                appState.notchCoordinator.showDone("Recap link copied")
            }
        case .email:
            guard let emailURL = MeetingRecapShareBuilder.emailShareURL(
                meetingTitle: meeting.displayTitle,
                shareURL: url
            ) else {
                appState.notchCoordinator.showError("Could not open email", subtype: .generic)
                return
            }
            NSWorkspace.shared.open(emailURL)
            if selectedTimelineItem?.meeting?.id == meeting.id {
                appState.notchCoordinator.showDone("Recap email opened")
            }
        }
    }

    private func openPrivateLinkRequest(for meeting: MeetingEntry) {
        guard let url = MeetingRecapShareBuilder.privateLinkRequestURL(meetingTitle: meeting.displayTitle) else { return }
        NSWorkspace.shared.open(url)
    }

    private func openWorkspaceSharingContact(for meeting: MeetingEntry) {
        guard let url = MeetingRecapShareBuilder.workspaceSharingContactURL(meetingTitle: meeting.displayTitle) else { return }
        NSWorkspace.shared.open(url)
    }

    private func deleteMeeting(_ meeting: MeetingEntry) {
        if selectedTimelineItem?.meeting?.id == meeting.id { selectedItemID = nil }
        Task {
            await appState.deleteMeetings([meeting])
            await loadMeetings()
        }
    }

    private func clearAllMeetings() {
        selectedItemID = nil
        let all = meetings
        Task {
            await appState.deleteMeetings(all)
            await loadMeetings()
        }
    }

    // MARK: - Formatting & Markdown Patching

    private static let historyDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE, MMM d"
        return f
    }()

    private static func historyDayLabel(for date: Date) -> String {
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return historyDayFormatter.string(from: date)
    }

    private static func suggestedInstantMeetingTitle(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d, h:mm a"
        return "Meeting · \(f.string(from: now))"
    }
}

