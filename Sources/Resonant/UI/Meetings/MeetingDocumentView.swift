import SwiftUI

enum MeetingDocumentTab: String, CaseIterable, Identifiable {
    case enhanced = "Enhanced"
    case myNotes = "My Notes"
    case transcript = "Transcript"
    case details = "Details"

    var id: String { rawValue }
}

enum MeetingExportFormat {
    case richNotes
    case markdown
    case slack
    case plainText
    case transcript
    case localRecap
}

/// Spacious Granola-grade meeting document workspace featuring inline editing,
/// folder/template management, enhanced notes with timestamp citations, synced audio
/// playback, interactive action items, transcript search/speaker renaming, rich export,
/// and bottom-docked Ask Meeting Q&A.
struct MeetingDocumentView: View {
    let meeting: MeetingEntry
    @Binding var titleDraft: String
    @Binding var userNotesDraft: String
    @Binding var postNoteDraft: String
    @Binding var speakerAliasDrafts: [String: String]
    @ObservedObject var playbackController: MemoPlaybackController
    let audioURL: URL?
    let folderStore: MeetingFolderStore
    let templateStore: MeetingTemplateStore
    let resolvedUserDisplayName: String?
    let resolvedUserEmail: String?
    let webhookConfigured: Bool
    let isRegeneratingEnhanced: Bool
    let isAskingQuestion: Bool
    let isDistilling: Bool
    let isSharingRecap: Bool
    let sharedRecapURL: URL?
    let isRefiningWithLocalAI: Bool
    let localAIRefinementEnabled: Bool
    let refinementError: String?

    let onSaveChanges: () -> Void
    let onTogglePin: () -> Void
    let onAssignFolder: (String?) -> Void
    let onStartRecordingFromPrep: () -> Void
    let onSelectTemplateAndRegenerate: (String) -> Void
    let onRegenerateEnhanced: () -> Void
    let onRefineWithLocalAI: () -> Void
    let onRevertToOriginal: () -> Void
    let onToggleActionItem: (MeetingActionItem) -> Void
    let onAskQuestion: (String, MeetingAskRecipe?) -> Void
    let onClearChatHistory: () -> Void
    let onExport: (MeetingExportFormat) -> Void
    let onSharePublicRecap: (MeetingRecapPublicLinkDelivery) -> Void
    let onRequestPrivateLink: () -> Void
    let onRequestWorkspaceSharing: () -> Void
    let onDistill: (String) -> Void
    let onOpenSharedRecap: (URL) -> Void
    let onDelete: () -> Void
    let onManageTemplates: () -> Void

    @State private var activeTab: MeetingDocumentTab
    @State private var showDeleteConfirm = false
    @State private var showDistillSheet = false
    @State private var distillPrompt = kDefaultMemoDistillPrompt
    @State private var transcriptScrollTargetOffset: TimeInterval?
    @State private var transcriptScrollNonce: Int = 0
    @State private var pendingPublicLinkDelivery: MeetingRecapPublicLinkDelivery?

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    init(
        meeting: MeetingEntry,
        titleDraft: Binding<String>,
        userNotesDraft: Binding<String>,
        postNoteDraft: Binding<String>,
        speakerAliasDrafts: Binding<[String: String]>,
        playbackController: MemoPlaybackController,
        audioURL: URL?,
        folderStore: MeetingFolderStore,
        templateStore: MeetingTemplateStore,
        resolvedUserDisplayName: String?,
        resolvedUserEmail: String?,
        webhookConfigured: Bool,
        isRegeneratingEnhanced: Bool,
        isAskingQuestion: Bool,
        isDistilling: Bool,
        isSharingRecap: Bool,
        sharedRecapURL: URL?,
        isRefiningWithLocalAI: Bool = false,
        localAIRefinementEnabled: Bool = false,
        refinementError: String? = nil,
        onSaveChanges: @escaping () -> Void,
        onTogglePin: @escaping () -> Void,
        onAssignFolder: @escaping (String?) -> Void,
        onStartRecordingFromPrep: @escaping () -> Void,
        onSelectTemplateAndRegenerate: @escaping (String) -> Void,
        onRegenerateEnhanced: @escaping () -> Void,
        onRefineWithLocalAI: @escaping () -> Void = {},
        onRevertToOriginal: @escaping () -> Void = {},
        onToggleActionItem: @escaping (MeetingActionItem) -> Void,
        onAskQuestion: @escaping (String, MeetingAskRecipe?) -> Void,
        onClearChatHistory: @escaping () -> Void,
        onExport: @escaping (MeetingExportFormat) -> Void,
        onSharePublicRecap: @escaping (MeetingRecapPublicLinkDelivery) -> Void,
        onRequestPrivateLink: @escaping () -> Void,
        onRequestWorkspaceSharing: @escaping () -> Void,
        onDistill: @escaping (String) -> Void,
        onOpenSharedRecap: @escaping (URL) -> Void,
        onDelete: @escaping () -> Void,
        onManageTemplates: @escaping () -> Void
    ) {
        self.meeting = meeting
        self._titleDraft = titleDraft
        self._userNotesDraft = userNotesDraft
        self._postNoteDraft = postNoteDraft
        self._speakerAliasDrafts = speakerAliasDrafts
        self.playbackController = playbackController
        self.audioURL = audioURL
        self.folderStore = folderStore
        self.templateStore = templateStore
        self.resolvedUserDisplayName = resolvedUserDisplayName
        self.resolvedUserEmail = resolvedUserEmail
        self.webhookConfigured = webhookConfigured
        self.isRegeneratingEnhanced = isRegeneratingEnhanced
        self.isAskingQuestion = isAskingQuestion
        self.isDistilling = isDistilling
        self.isSharingRecap = isSharingRecap
        self.sharedRecapURL = sharedRecapURL
        self.isRefiningWithLocalAI = isRefiningWithLocalAI
        self.localAIRefinementEnabled = localAIRefinementEnabled
        self.refinementError = refinementError
        self.onSaveChanges = onSaveChanges
        self.onTogglePin = onTogglePin
        self.onAssignFolder = onAssignFolder
        self.onStartRecordingFromPrep = onStartRecordingFromPrep
        self.onSelectTemplateAndRegenerate = onSelectTemplateAndRegenerate
        self.onRegenerateEnhanced = onRegenerateEnhanced
        self.onRefineWithLocalAI = onRefineWithLocalAI
        self.onRevertToOriginal = onRevertToOriginal
        self.onToggleActionItem = onToggleActionItem
        self.onAskQuestion = onAskQuestion
        self.onClearChatHistory = onClearChatHistory
        self.onExport = onExport
        self.onSharePublicRecap = onSharePublicRecap
        self.onRequestPrivateLink = onRequestPrivateLink
        self.onRequestWorkspaceSharing = onRequestWorkspaceSharing
        self.onDistill = onDistill
        self.onOpenSharedRecap = onOpenSharedRecap
        self.onDelete = onDelete
        self.onManageTemplates = onManageTemplates

        let hasEnhanced = meeting.enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let initial: MeetingDocumentTab = hasEnhanced || meeting.markdownPath != nil ? .enhanced : .myNotes
        self._activeTab = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        documentHeader

                        if !meeting.bookmarks.isEmpty {
                            bookmarkStrip
                        }

                        if let audioURL {
                            CompactAudioPlayerView(
                                playbackController: playbackController,
                                itemID: meeting.id,
                                audioURL: audioURL
                            )
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(SettingsPalette.mutedCardBackground)
                            )
                        }

                        if isPrepOnlyMeeting {
                            prepContinuityBanner
                        }

                        tabBar

                        tabContent(scrollProxy: scrollProxy)
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 28)
                    .padding(.top, 18)
                    .padding(.bottom, 28)
                }
                .background(SettingsPalette.warmBackdrop)
            }

            MeetingAskBarView(
                chatHistory: meeting.chatHistory,
                isAsking: isAskingQuestion,
                onSubmitQuestion: onAskQuestion,
                onSeekToTimestamp: { offset in
                    seekAudioOrTranscript(to: offset)
                },
                onClearHistory: onClearChatHistory
            )
        }
        .sheet(isPresented: $showDistillSheet) {
            DistillPromptSheet(
                prompt: $distillPrompt,
                isProcessing: isDistilling,
                error: nil,
                onCancel: { showDistillSheet = false },
                onSubmit: {
                    onDistill(distillPrompt)
                    showDistillSheet = false
                }
            )
        }
        .confirmationDialog(
            "Delete this meeting?",
            isPresented: $showDeleteConfirm
        ) {
            Button("Delete", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the notes, transcript, and audio file for \"\(meeting.displayTitle)\".")
        }
        .alert(
            "Share Public Recap Link?",
            isPresented: Binding(
                get: { pendingPublicLinkDelivery != nil },
                set: { if !$0 { pendingPublicLinkDelivery = nil } }
            )
        ) {
            Button("Share Recap Link") {
                if let delivery = pendingPublicLinkDelivery {
                    onSharePublicRecap(delivery)
                }
                pendingPublicLinkDelivery = nil
            }
            Button("Cancel", role: .cancel) {
                pendingPublicLinkDelivery = nil
            }
        } message: {
            Text("Anyone with the public link can view this meeting summary until it expires.")
        }
        .onChange(of: meeting.id) { _, _ in
            transcriptScrollTargetOffset = nil
        }
    }

    // MARK: - Header

    private var documentHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                folderMenu

                Spacer(minLength: 4)

                Button(action: onTogglePin) {
                    Image(systemName: meeting.pinned ? "star.fill" : "star")
                        .font(.system(size: 13))
                        .foregroundStyle(meeting.pinned ? SettingsPalette.semanticAmber : .secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(SettingsPalette.mutedCardBackground)
                        )
                }
                .buttonStyle(.plain)
                .help(meeting.pinned ? "Unpin meeting" : "Pin meeting")

                exportMenu

                Button {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(SettingsPalette.mutedCardBackground)
                        )
                }
                .buttonStyle(.plain)
                .help("Delete meeting")
            }

            TextField(meeting.fallbackTitle, text: $titleDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 24, weight: .bold))
                .lineLimit(1...3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: titleDraft) { _, newValue in
                    let sanitized = Self.sanitizedSingleLineTitle(newValue)
                    if sanitized != newValue {
                        titleDraft = sanitized
                        onSaveChanges()
                    }
                }
                .onSubmit { onSaveChanges() }

            HStack(spacing: 8) {
                if let provider = MeetingProvider.from(url: meeting.conferencingURL)
                    ?? MeetingProvider.from(appName: meeting.detectedApp) {
                    MeetingProviderBadge(provider: provider, size: 18)
                }

                Text(Self.dateFormatter.string(from: meeting.startedAt))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)

                if meeting.hasMeaningfulDuration {
                    Text("·").foregroundStyle(.tertiary)
                    Text(meeting.formattedDuration)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }

                if meeting.wordCount > 0 {
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(meeting.wordCount) words")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }

            if !meeting.attendeeNames.isEmpty || meeting.organizerName != nil {
                MeetingFlowLayout(spacing: 6) {
                    if let org = meeting.organizerName, !org.isEmpty {
                        MeetingAttendeeChip(name: org, isOrganizer: true)
                    }
                    ForEach(meeting.attendeeNames.filter { $0 != meeting.organizerName }, id: \.self) { attendee in
                        MeetingAttendeeChip(name: attendee)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    static func sanitizedSingleLineTitle(_ raw: String) -> String {
        guard raw.contains(where: \.isNewline) else { return raw }
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var folderMenu: some View {
        let currentFolder = folderStore.folder(for: meeting.folderID)
        return Menu {
            Button {
                onAssignFolder(nil)
            } label: {
                Label("No Folder", systemImage: meeting.folderID == nil ? "checkmark" : "folder")
            }
            Divider()
            ForEach(folderStore.folders) { folder in
                Button {
                    onAssignFolder(folder.id)
                } label: {
                    Label(folder.name, systemImage: meeting.folderID == folder.id ? "checkmark" : folder.iconName)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: currentFolder?.iconName ?? "folder")
                    .font(.system(size: 11))
                Text(currentFolder?.name ?? "Folder")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(SettingsPalette.mutedCardBackground)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var exportMenu: some View {
        Menu {
            Button("Copy Rich Notes (Notion / Docs)") { onExport(.richNotes) }
            Button("Copy Clean Markdown") { onExport(.markdown) }
            Button("Copy for Slack") { onExport(.slack) }
            Button("Copy Plain Text") { onExport(.plainText) }
            Divider()
            Button("Copy Full Transcript") { onExport(.transcript) }
            Button("Copy Local Recap") { onExport(.localRecap) }
            Divider()
            Button("Custom AI Distill…") { showDistillSheet = true }
            Button("Share Public Recap Link…") {
                pendingPublicLinkDelivery = .copyLink
            }
            if let sharedRecapURL {
                Button("Open Shared Recap") { onOpenSharedRecap(sharedRecapURL) }
            }
            if let path = meeting.markdownPath {
                Divider()
                Button("Show Markdown in Finder") {
                    let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11, weight: .semibold))
                Text("Share & Export")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(SettingsPalette.mutedCardBackground)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var bookmarkStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(meeting.bookmarks) { bookmark in
                    Button {
                        seekAudioOrTranscript(to: bookmark.timestampSeconds)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 9.5))
                                .foregroundStyle(SettingsPalette.infoText)
                            Text(bookmark.formattedTimestamp)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            Text(bookmark.label)
                                .font(.system(size: 11))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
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

    private var isPrepOnlyMeeting: Bool {
        meeting.isPrepEligible
    }

    private var prepContinuityBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ready to record into this note")
                    .font(.system(size: 13, weight: .semibold))
                Text("Your prep bullets will carry straight into live meeting recording and stay anchored in Enhanced Notes.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onStartRecordingFromPrep) {
                Label("Start Recording", systemImage: "record.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsPalette.accentFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SettingsPalette.accentBorder, lineWidth: 1)
        )
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(MeetingDocumentTab.allCases) { tab in
                Button {
                    activeTab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 12.5, weight: activeTab == tab ? .semibold : .medium))
                        .foregroundStyle(activeTab == tab ? .primary : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(activeTab == tab ? SettingsPalette.cardBackground : Color.clear)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(activeTab == tab ? SettingsPalette.border.opacity(0.24) : Color.clear, lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsPalette.mutedCardBackground)
        )
    }

    @ViewBuilder
    private func tabContent(scrollProxy: ScrollViewProxy) -> some View {
        switch activeTab {
        case .enhanced:
            MeetingEnhancedNotesView(
                meeting: meeting,
                templates: templateStore.allTemplates,
                currentTemplate: templateStore.template(for: meeting.templateID),
                isRegenerating: isRegeneratingEnhanced,
                onSelectTemplate: onSelectTemplateAndRegenerate,
                onRegenerate: onRegenerateEnhanced,
                onManageTemplates: onManageTemplates,
                onToggleActionItem: onToggleActionItem,
                onSeekToTimestamp: { offset in
                    seekAudioOrTranscript(to: offset)
                }
            )

        case .myNotes:
            myNotesEditor

        case .transcript:
            if let path = meeting.markdownPath {
                MeetingTranscriptPanelView(
                    meeting: meeting,
                    markdownPath: path,
                    speakerAliases: $speakerAliasDrafts,
                    userDisplayName: resolvedUserDisplayName,
                    userEmail: resolvedUserEmail,
                    localAIRefinementEnabled: localAIRefinementEnabled,
                    isRefiningWithLocalAI: isRefiningWithLocalAI,
                    refinementError: refinementError,
                    onRefineWithLocalAI: onRefineWithLocalAI,
                    onRevertToOriginal: onRevertToOriginal,
                    playbackCurrentTime: playbackController.playingMemoID == meeting.id ? playbackController.currentTime : nil,
                    isAudioPlaying: playbackController.playingMemoID == meeting.id && playbackController.isPlaying,
                    targetScrollOffset: transcriptScrollTargetOffset,
                    scrollNonce: transcriptScrollNonce,
                    onScrollToLineID: { lineID in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            scrollProxy.scrollTo("transcript-line-\(lineID)", anchor: .center)
                        }
                    },
                    onSeekToTimestamp: { offset in
                        seekAudioOrTranscript(to: offset)
                    }
                )
            } else {
                Text("No transcript attached to this meeting yet.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            }

        case .details:
            detailsView
        }
    }

    private var myNotesEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("LIVE & PREP NOTES")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.4)

                ZStack(alignment: .topLeading) {
                    if userNotesDraft.isEmpty {
                        Text("Write shorthand bullets during the call · Press Return to continue bullets · ⌘⇧L checklist")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                    BulletTextView(
                        text: $userNotesDraft,
                        minHeight: 170,
                        maintainsBulletList: true,
                        fontSize: 13.5
                    )
                    .frame(minHeight: 170)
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

            VStack(alignment: .leading, spacing: 6) {
                Text("POST-MEETING ADDITIONS")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.4)

                BulletTextView(
                    text: $postNoteDraft,
                    minHeight: 110,
                    maintainsBulletList: true,
                    fontSize: 13.5
                )
                .frame(minHeight: 110)
                .padding(4)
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
    }

    private var detailsView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let distilled = meeting.distilledSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !distilled.isEmpty {
                detailBox(title: "Custom Distill") {
                    Text(distilled)
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                }
            }

            detailBox(title: "Metadata") {
                detailRow("Started", meeting.startedAt.formatted(date: .abbreviated, time: .standard))
                if let ended = meeting.endedAt {
                    detailRow("Ended", ended.formatted(date: .abbreviated, time: .standard))
                }
                detailRow("Words", "\(meeting.wordCount)")
                if let origin = meeting.recordingOrigin {
                    detailRow("Origin", origin.detailDisplayLabel)
                }
                if let engine = meeting.enhancedNotesEngine {
                    detailRow("Synthesis", engine)
                }
                detailRow("Webhook", webhookConfigured ? "Enabled" : "Not configured")
            }

            if let path = meeting.markdownPath {
                detailBox(title: "Files") {
                    let mdURL = AppSupportPaths.resonantRoot().appendingPathComponent(path)
                    HStack {
                        Text(mdURL.lastPathComponent)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([mdURL])
                        }
                        .controlSize(.small)
                    }
                    if let audioPath = meeting.audioPath {
                        let aURL = AppSupportPaths.resonantRoot().appendingPathComponent(audioPath)
                        HStack {
                            Text(aURL.lastPathComponent)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Show Audio") {
                                NSWorkspace.shared.activateFileViewerSelecting([aURL])
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button("Request Private Link…", action: onRequestPrivateLink)
                Button("Workspace Sharing…", action: onRequestWorkspaceSharing)
            }
            .controlSize(.small)
        }
    }

    private func detailBox<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .tracking(0.4)
            VStack(alignment: .leading, spacing: 6) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SettingsPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(SettingsPalette.border.opacity(0.18), lineWidth: 0.75)
            )
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .textSelection(.enabled)
            Spacer()
        }
    }

    private func seekAudioOrTranscript(to offset: TimeInterval) {
        transcriptScrollTargetOffset = offset
        transcriptScrollNonce &+= 1
        if let audioURL {
            playbackController.play(for: meeting.id, audioURL: audioURL, at: offset)
        } else {
            activeTab = .transcript
        }
    }
}
