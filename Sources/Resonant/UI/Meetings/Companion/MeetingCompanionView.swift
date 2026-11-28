import SwiftUI

/// Expanded Granola-inspired floating meeting companion surface.
/// Focuses on calm, distraction-free bulleted human note-taking alongside live
/// waveform bars, pause/resume, timestamp bookmarking, live transcript, and instant live Q&A.
struct MeetingCompanionView: View {
    private enum DrawerMode: String, CaseIterable, Identifiable {
        case notes = "Notes"
        case transcript = "Transcript"
        case ask = "Ask Live"

        var id: String { rawValue }
    }

    private enum Layout {
        static let inset: CGFloat = 16
        static let sectionSpacing: CGFloat = 12
        static let outerCorner: CGFloat = 22
        static let controlCorner: CGFloat = 8
    }

    @Bindable var state: MeetingCompanionState
    let manager: MeetingRecorderManager?
    @Bindable var notepad: MeetingNotepad
    let onStop: () -> Void
    let onCollapse: () -> Void
    let onClose: () -> Void
    let onTogglePause: () -> Void
    let onAddBookmark: () -> Void
    let onUpdateTitle: (String) -> Void
    let onSelectTemplate: (String) -> Void
    let onOpenSavedMeeting: () -> Void
    let microphoneOptions: [AudioInputDevice]
    let selectedMicrophoneUID: String?
    let onSelectMicrophone: (String?) -> Void
    let onOpenAudioSettings: () -> Void

    @State private var drawerMode: DrawerMode = .notes
    @State private var titleDraft = ""
    @State private var showStopConfirm = false
    @FocusState private var titleFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)
            contentArea
                .layoutPriority(1)
            Divider().opacity(0.45)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassSurface(cornerRadius: Layout.outerCorner, elevation: .floating)
        .onAppear {
            titleDraft = state.title ?? ""
        }
        .onChange(of: state.title) { _, newValue in
            if !titleFieldFocused {
                titleDraft = newValue ?? ""
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let manager, state.phase == .recording || state.phase == .starting {
                    Circle()
                        .fill(manager.isPaused ? Color.orange : Color.red)
                        .frame(width: 8, height: 8)

                    TextField("Untitled meeting", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .semibold))
                        .focused($titleFieldFocused)
                        .onSubmit { commitTitle() }
                        .onChange(of: titleFieldFocused) { _, focused in
                            if !focused { commitTitle() }
                        }
                } else {
                    Text(displayTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }

                chromeButton(systemImage: "sidebar.right", help: "Collapse pill", action: onCollapse)

                if state.phase == .recording || state.phase == .starting {
                    stopButton
                } else {
                    chromeButton(systemImage: "xmark", help: "Close", action: onClose)
                }
            }

            if let manager, state.phase == .recording || state.phase == .starting {
                HStack(spacing: 8) {
                    MeetingWaveformBars(
                        meter: manager.liveAudioMeter,
                        maxBarHeight: 12,
                        barWidth: 2,
                        barSpacing: 1.5,
                        tint: manager.isPaused ? .orange : SettingsPalette.semanticGreen
                    )

                    Text(formattedElapsed(manager.displayedElapsedSeconds))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(manager.isPaused ? Color.orange : Color.secondary)

                    Text(manager.isPaused ? "Paused" : (manager.captureMode == .room ? "Room" : "Call"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)

                    Spacer(minLength: 4)

                    controlChip(
                        icon: manager.isPaused ? "play.fill" : "pause.fill",
                        label: manager.isPaused ? "Resume" : "Pause",
                        tint: manager.isPaused ? SettingsPalette.semanticAmber : .secondary,
                        action: onTogglePause
                    )

                    controlChip(
                        icon: "bookmark.fill",
                        label: "Mark",
                        tint: .secondary,
                        action: onAddBookmark
                    )
                    .help("Drop timestamp bookmark (⌘B)")

                    templateMenu
                }
            } else if let subtitle = state.statusDetail ?? state.subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, Layout.inset)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var templateMenu: some View {
        let templates = MeetingTemplateStore.shared.allTemplates
        let selectedID = manager?.selectedTemplateID ?? SettingsManager.shared.meetingDefaultTemplateID
        let current = MeetingTemplateStore.shared.template(for: selectedID)

        return Menu {
            ForEach(templates) { template in
                Button {
                    onSelectTemplate(template.id)
                } label: {
                    Label(template.name, systemImage: template.id == current.id ? "checkmark" : template.iconName)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: current.iconName)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(current.name)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Template applied to enhanced notes")
    }

    // MARK: - Content

    @ViewBuilder
    private var contentArea: some View {
        if state.phase == .processing || notepad.isProcessing {
            processingView
        } else if state.phase == .error {
            errorView
        } else if state.phase == .saved {
            savedView
        } else {
            activeWorkspaceView
        }
    }

    private var activeWorkspaceView: some View {
        VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
            if let audioHealthMessage = state.audioHealthMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text(audioHealthMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            if !notepad.bookmarks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(notepad.bookmarks) { bookmark in
                            HStack(spacing: 4) {
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(SettingsPalette.infoText)
                                Text(bookmark.formattedTimestamp)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                Text(bookmark.label)
                                    .font(.system(size: 10.5))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(SettingsPalette.infoFill)
                            )
                        }
                    }
                }
            }

            Picker("View", selection: $drawerMode) {
                ForEach(DrawerMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch drawerMode {
            case .notes:
                notesEditorCanvas
                    .frame(maxHeight: .infinity)
            case .transcript:
                liveTranscriptView
                    .frame(maxHeight: .infinity)
            case .ask:
                VStack(alignment: .leading, spacing: 10) {
                    notesEditorCanvas
                        .frame(minHeight: 110, maxHeight: 180)
                    MeetingLiveAskDrawer(
                        title: displayTitle,
                        startedAt: state.startedAt ?? Date(),
                        attendees: manager?.activeSession?.captureContext?.attendeeNames ?? [],
                        humanNotes: notepad.liveNotes,
                        utterances: manager?.liveUtterances ?? [],
                        bookmarks: notepad.bookmarks
                    )
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(Layout.inset)
    }

    private var notesEditorCanvas: some View {
        ZStack(alignment: .topLeading) {
            if notepad.liveNotes.isEmpty {
                Text("Jot brief phrases or key numbers — Resonant will expand them with the transcript after the call.\nPress Return for bullets · ⌘B bookmark · ⌘⇧L checklist")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
            }

            BulletTextView(
                text: $notepad.liveNotes,
                minHeight: 160,
                maintainsBulletList: true,
                fontSize: 13.5,
                onBookmarkShortcut: onAddBookmark
            )
            .padding(.horizontal, 4)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
    }

    private var liveTranscriptView: some View {
        let utterances = manager?.liveUtterances ?? []
        return VStack(alignment: .leading, spacing: 8) {
            if shouldWarnMissingMicTranscript {
                HStack(spacing: 6) {
                    Image(systemName: "mic.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("Hearing other participants clearly, but not your mic yet. Check input below.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            if utterances.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(manager?.isPaused == true ? "Recording is paused" : "Listening for conversation…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(utterances) { utterance in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(utterance.speaker.displayLabel)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(utterance.speaker == .you ? SettingsPalette.infoText : .secondary)
                                        Text(utteranceTimeLabel(utterance))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(utterance.text)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .id(utterance.id)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: utterances.count) { _, _ in
                        if let lastID = utterances.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
    }

    // MARK: - Non-Recording Phases

    private var processingView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(notepad.processingHeadline ?? "Synthesizing your meeting notes")
                    .font(.system(size: 14, weight: .semibold))

                if let detail = notepad.processingDetail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(notepad.processingStages) { stage in
                        HStack(spacing: 8) {
                            switch stage.status {
                            case .pending:
                                Circle()
                                    .stroke(Color.primary.opacity(0.22), lineWidth: 1.2)
                                    .frame(width: 14, height: 14)
                            case .active:
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(width: 14, height: 14)
                            case .complete:
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(SettingsPalette.semanticGreen)
                                    .frame(width: 14, height: 14)
                            }
                            Text(stage.title)
                                .font(.system(size: 12, weight: stage.status == .active ? .semibold : .regular))
                                .foregroundStyle(stage.status == .pending ? .secondary : .primary)
                        }
                    }
                }
                .padding(.top, 4)
            }
            .padding(Layout.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var savedView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(SettingsPalette.semanticGreen)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enhanced notes ready")
                        .font(.system(size: 14, weight: .semibold))
                    if let count = state.lastSavedWordCount {
                        Text("\(count) words transcribed and organized")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                onOpenSavedMeeting()
            } label: {
                Label("Open Enhanced Notes", systemImage: "doc.richtext")
                    .font(.system(size: 12.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
            }
            .buttonStyle(.borderedProminent)

            Spacer()
        }
        .padding(Layout.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var errorView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                Text("Meeting needs attention")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            Text(state.errorMessage ?? "Audio capture stopped unexpectedly.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(Layout.inset)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Menu {
                Button {
                    onSelectMicrophone(nil)
                } label: {
                    Label("Use \(systemDefaultMicrophoneName)", systemImage: selectedMicrophoneUID == nil ? "checkmark" : "mic")
                }
                if !microphoneOptions.isEmpty {
                    Divider()
                    ForEach(microphoneOptions) { device in
                        Button {
                            onSelectMicrophone(device.id)
                        } label: {
                            Label(
                                device.isSystemDefault ? "\(device.name) (Default)" : device.name,
                                systemImage: selectedMicrophoneUID == device.id ? "checkmark" : "mic"
                            )
                        }
                    }
                }
                Divider()
                Button("Audio Settings…", action: onOpenAudioSettings)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10))
                    Text(microphoneStatusText)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 9.5))
                Text("Hidden from screen share")
                    .font(.system(size: 10.5))
            }
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Layout.inset)
        .padding(.vertical, 10)
    }

    // MARK: - Controls & Helpers

    private func chromeButton(systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Layout.controlCorner, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func controlChip(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
    }

    private var stopButton: some View {
        Button {
            if (manager?.effectiveRecordingElapsed() ?? 0) < 5 {
                onStop()
            } else {
                showStopConfirm = true
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 8.5, weight: .bold))
                Text("Done")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(red: 0.92, green: 0.22, blue: 0.22))
            )
        }
        .buttonStyle(.plain)
        .help("Stop meeting recording & enhance notes")
        .confirmationDialog("Finish recording and generate notes?", isPresented: $showStopConfirm) {
            Button("Finish & Enhance", role: .destructive) { onStop() }
            Button("Keep Recording", role: .cancel) {}
        }
    }

    private func commitTitle() {
        onUpdateTitle(titleDraft)
    }

    private var displayTitle: String {
        let trimmed = state.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? (state.detectedAppName ?? "Meeting") : trimmed
    }

    private var microphoneStatusText: String {
        guard let manager else { return systemDefaultMicrophoneName }
        let name = manager.activeMicrophoneName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? systemDefaultMicrophoneName : name
    }

    private var systemDefaultMicrophoneName: String {
        microphoneOptions.first(where: \.isSystemDefault)?.name ?? "Mac mic"
    }

    private var isRoomMode: Bool {
        manager?.captureMode == .room
    }

    private var shouldWarnMissingMicTranscript: Bool {
        guard state.phase == .recording,
              !isRoomMode,
              let startedAt = state.startedAt,
              Date().timeIntervalSince(startedAt) > 20,
              let utterances = manager?.liveUtterances else { return false }
        return utterances.contains(where: { $0.speaker != .you })
            && !utterances.contains(where: { $0.speaker == .you })
    }

    private func utteranceTimeLabel(_ utterance: MeetingUtterance) -> String {
        guard let startedAt = state.startedAt else { return "0:00" }
        return formattedElapsed(max(0, utterance.timestamp.timeIntervalSince(startedAt)))
    }

    private func formattedElapsed(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}
