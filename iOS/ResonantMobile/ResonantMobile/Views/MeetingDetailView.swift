import AVFoundation
import Observation
import ResonantSync
import SwiftUI

struct MeetingDetailView: View {
    enum DetailTab: String, CaseIterable, Identifiable {
        case summary = "Summary"
        case notes = "Notes"
        case transcript = "Transcript"
        var id: String { rawValue }
    }

    private enum SaveState: Equatable {
        case idle
        case pending
        case saved(Date)
        case failed(String)
    }

    let meetingID: UUID
    let store: MobileMeetingStore
    let syncController: MobileSyncController

    @State private var selectedTab: DetailTab = .summary
    @State private var titleDraft = ""
    @State private var userNotesDraft = ""
    @State private var postMeetingNotesDraft = ""
    @State private var didLoadDrafts = false
    @State private var saveState: SaveState = .idle
    @State private var player = MeetingAudioPlayerController()
    @Namespace private var tabNamespace

    private var meeting: SyncMeetingRecord? {
        store.meeting(id: meetingID)
    }

    var body: some View {
        Group {
            if let meeting {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        header(meeting)
                            .padding(.horizontal, RSpace.s4)
                            .padding(.top, RSpace.s2)

                        if let audioURL = store.audioURL(for: meeting.id) {
                            audioCard(url: audioURL)
                                .padding(.horizontal, RSpace.s4)
                                .padding(.top, RSpace.s4)
                        }

                        Section {
                            Group {
                                switch selectedTab {
                                case .summary:
                                    summaryTab(meeting)
                                case .notes:
                                    notesTab(meeting)
                                case .transcript:
                                    transcriptTab(meeting)
                                }
                            }
                            .padding(.horizontal, RSpace.s4)
                            .padding(.bottom, RSpace.s10)
                        } header: {
                            tabSwitcher
                                .padding(.horizontal, RSpace.s4)
                                .padding(.vertical, RSpace.s3)
                                .background(RColor.bg)
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .background(RColor.bg)
                .navigationTitle(displayTitle(meeting))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await saveAndSync() }
                        } label: {
                            if syncController.isSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                        }
                        .tint(RColor.ink)
                        .disabled(syncController.isSyncing || syncController.primaryPairedMac == nil)
                        .accessibilityLabel("Sync this meeting to Mac")
                    }
                }
                .onAppear {
                    if !didLoadDrafts {
                        loadDrafts(from: meeting)
                        didLoadDrafts = true
                    }
                    if let url = store.audioURL(for: meeting.id) {
                        player.load(url: url)
                    }
                }
                .onDisappear {
                    if isDirty { saveEdits() }
                    player.stop()
                }
                // Autosave: each edit restarts this task; it saves once typing pauses.
                .task(id: draftKey) {
                    guard didLoadDrafts, isDirty else {
                        if saveState == .pending { saveState = .idle }
                        return
                    }
                    saveState = .pending
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled, isDirty else { return }
                    saveEdits()
                }
            } else {
                ContentUnavailableView(
                    "Meeting deleted",
                    systemImage: "trash",
                    description: Text("This meeting is no longer on this iPhone.")
                )
            }
        }
    }

    // MARK: - Header

    private func header(_ meeting: SyncMeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            Text(displayTitle(meeting))
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.6)
                .foregroundStyle(RColor.ink)
                .fixedSize(horizontal: false, vertical: true)

            Text(metaLine(meeting))
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(RColor.ink3)

            if !meeting.attendeeNames.isEmpty {
                Text(meeting.attendeeNames.joined(separator: ", "))
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                    .lineLimit(2)
            }

            HStack(spacing: RSpace.s2) {
                if meeting.needsTranscription {
                    RStatusChip(label: "Waiting for Mac", tone: .idle, pulses: true)
                } else if meeting.wordCount > 0 || store.transcriptText(for: meeting.id) != nil {
                    RStatusChip(label: "Transcribed on Mac", tone: .on)
                }
            }
            .padding(.top, RSpace.half)
        }
    }

    private func metaLine(_ meeting: SyncMeetingRecord) -> String {
        var parts = [
            meeting.startedAt.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)),
            meeting.startedAt.formatted(date: .omitted, time: .shortened),
        ]
        if meeting.durationSeconds >= 1 { parts.append(RFormat.duration(meeting.durationSeconds)) }
        if meeting.wordCount > 0 { parts.append("\(meeting.wordCount.formatted()) words") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Tabs

    private var tabSwitcher: some View {
        HStack(spacing: 0) {
            ForEach(DetailTab.allCases) { tab in
                Button {
                    guard selectedTab != tab else { return }
                    RHaptics.selection()
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                        selectedTab = tab
                    }
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 13, weight: selectedTab == tab ? .semibold : .medium))
                        .foregroundStyle(selectedTab == tab ? RColor.ink : RColor.ink3)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background {
                            if selectedTab == tab {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(RColor.bg)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(RColor.line2, lineWidth: 1)
                                    )
                                    .matchedGeometryEffect(id: "tab", in: tabNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
        .padding(RSpace.half)
        .background(RColor.bg3, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - Summary

    private func summaryTab(_ meeting: SyncMeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s5) {
            if meeting.needsTranscription {
                VStack(alignment: .leading, spacing: RSpace.s2) {
                    Text("Your Mac will take it from here")
                        .font(.rHeadline)
                        .foregroundStyle(RColor.ink)
                    Text("Next time this iPhone and your Mac are on the same Wi-Fi, or near each other, Resonant transcribes and summarizes this recording on the Mac and sends the result back. Nothing goes through a server.")
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .rCard()
            }

            if let enhanced = nonEmpty(meeting.enhancedNotes) {
                readingSection("Enhanced notes", text: enhanced)
            } else if let summary = nonEmpty(meeting.summary) {
                readingSection("Summary", text: summary)
            } else if !meeting.needsTranscription {
                quietEmpty("No summary for this meeting yet.")
            }

            if let notes = nonEmpty(meeting.userNotes) {
                readingSection("Your notes", text: notes)
            }
        }
    }

    private func readingSection(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            REyebrow(title)
            ReadingText(markdown: text)
        }
    }

    // MARK: - Notes (autosaving)

    private func notesTab(_ meeting: SyncMeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s5) {
            HStack {
                REyebrow("Edit")
                Spacer()
                saveIndicator
            }

            noteField(label: "Title", placeholder: "Untitled meeting", text: $titleDraft, lines: 1...3, font: .rHeadline)
            noteField(label: "Meeting notes", placeholder: "What you wrote during the meeting", text: $userNotesDraft, lines: 6...40, font: .rReading)
            noteField(label: "After the meeting", placeholder: "Follow-ups, decisions, loose ends", text: $postMeetingNotesDraft, lines: 4...40, font: .rReading)

            VStack(alignment: .leading, spacing: RSpace.s2) {
                Button {
                    Task { await saveAndSync() }
                } label: {
                    Label("Sync edits to Mac", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
                .disabled(syncController.isSyncing || syncController.primaryPairedMac == nil)

                Text("Edits save on this iPhone as you type and merge cleanly with your Mac on the next sync.")
                    .font(.rCaption)
                    .foregroundStyle(RColor.ink3)
            }
        }
    }

    private func noteField(
        label: String,
        placeholder: String,
        text: Binding<String>,
        lines: ClosedRange<Int>,
        font: Font
    ) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(RColor.ink2)
            TextField(placeholder, text: text, axis: .vertical)
                .lineLimit(lines)
                .font(font)
                .lineSpacing(3)
                .foregroundStyle(RColor.ink)
                .padding(RSpace.s3)
                .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.well, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: RRadius.well, style: .continuous)
                        .strokeBorder(RColor.line, lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    private var saveIndicator: some View {
        HStack(spacing: RSpace.s1 + RSpace.half) {
            switch saveState {
            case .idle:
                EmptyView()
            case .pending:
                Circle().fill(RColor.ink3).frame(width: 5, height: 5)
                Text("Editing")
            case .saved(let date):
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                Text("Saved \(date.formatted(date: .omitted, time: .shortened))")
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(RColor.liveText)
                Text("Save failed")
                    .foregroundStyle(RColor.liveText)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(RColor.ink3)
        .animation(.easeOut(duration: 0.2), value: saveState)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Transcript

    @ViewBuilder
    private func transcriptTab(_ meeting: SyncMeetingRecord) -> some View {
        if let transcript = nonEmpty(store.transcriptText(for: meeting.id)) {
            ReadingText(markdown: transcript)
        } else if meeting.needsTranscription {
            quietEmpty("The transcript appears here after your Mac transcribes this recording.")
        } else {
            quietEmpty("This meeting has no transcript.")
        }
    }

    private func quietEmpty(_ text: String) -> some View {
        Text(text)
            .font(.rCallout)
            .foregroundStyle(RColor.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, RSpace.s6)
    }

    // MARK: - Audio

    private func audioCard(url: URL) -> some View {
        VStack(spacing: RSpace.s3) {
            AudioScrubber(
                current: player.currentTime,
                duration: player.duration,
                onSeek: { player.seek(to: $0) }
            )

            HStack(spacing: 0) {
                Button {
                    RHaptics.tap()
                    player.cycleRate()
                } label: {
                    Text(player.rateLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(RColor.ink2)
                        .frame(width: 44, height: 28)
                        .background(RColor.bg3, in: Capsule())
                }
                .buttonStyle(RPressableStyle())
                .accessibilityLabel("Playback speed \(player.rateLabel)")

                Spacer()

                transportButton(systemImage: "gobackward.15", label: "Back 15 seconds") {
                    player.skip(by: -15)
                }

                Button {
                    RHaptics.soft()
                    player.togglePlayPause(url: url)
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(RColor.onFill)
                        .frame(width: 52, height: 52)
                        .background(RColor.fill, in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(RPressableStyle())
                .padding(.horizontal, RSpace.s4)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                transportButton(systemImage: "goforward.15", label: "Forward 15 seconds") {
                    player.skip(by: 15)
                }

                Spacer()

                Color.clear.frame(width: 44, height: 28)
            }
        }
        .rCard(padding: RSpace.s4)
    }

    private func transportButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            RHaptics.soft()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(RColor.ink)
                .frame(width: RSize.touch, height: RSize.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(RPressableStyle())
        .accessibilityLabel(label)
    }

    // MARK: - Drafts

    private var draftKey: Int {
        var hasher = Hasher()
        hasher.combine(titleDraft)
        hasher.combine(userNotesDraft)
        hasher.combine(postMeetingNotesDraft)
        return hasher.finalize()
    }

    private var isDirty: Bool {
        guard didLoadDrafts, let meeting else { return false }
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleChanged = !title.isEmpty && title != (meeting.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return titleChanged
            || trimmed(userNotesDraft) != trimmed(meeting.userNotes)
            || trimmed(postMeetingNotesDraft) != trimmed(meeting.postMeetingNotes)
    }

    private func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func displayTitle(_ meeting: SyncMeetingRecord) -> String {
        let title = meeting.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Untitled meeting" : title
    }

    private func loadDrafts(from meeting: SyncMeetingRecord) {
        titleDraft = meeting.title ?? ""
        userNotesDraft = meeting.userNotes ?? ""
        postMeetingNotesDraft = meeting.postMeetingNotes ?? ""
        saveState = .idle
    }

    private func saveEdits() {
        do {
            try store.updateMeeting(
                id: meetingID,
                title: titleDraft,
                userNotes: userNotesDraft,
                postMeetingNotes: postMeetingNotesDraft,
                sourceDeviceID: syncController.localDeviceID
            )
            saveState = .saved(Date())
        } catch {
            saveState = .failed(error.localizedDescription)
            RHaptics.error()
        }
    }

    private func saveAndSync() async {
        if isDirty { saveEdits() }
        RHaptics.tap()
        await syncController.syncNow()
        if syncController.lastError == nil {
            RHaptics.success()
        } else {
            RHaptics.warning()
        }
    }
}

// MARK: - Reading typography

/// Editorial rendering for summaries, notes and transcripts: paragraphs with generous leading,
/// `#` headings as quiet section titles, `-`/`*` lists with hanging bullets, inline markdown
/// (bold speaker names, emphasis) honoured. Lazy so long transcripts scroll smoothly.
private struct ReadingText: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(Int, String)
        case bullet(Int, String)
        case paragraph(Int, String)

        var id: Int {
            switch self {
            case .heading(let id, _), .bullet(let id, _), .paragraph(let id, _): return id
            }
        }
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var paragraph: [String] = []
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            result.append(.paragraph(index, paragraph.joined(separator: " ")))
            index += 1
            paragraph.removeAll()
        }

        for rawLine in markdown.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("#") {
                flush()
                result.append(.heading(index, line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                index += 1
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                flush()
                result.append(.bullet(index, String(line.dropFirst(2))))
                index += 1
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return result
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RSpace.s3) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let text):
                    Text(inline(text))
                        .font(.system(size: 17, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(RColor.ink)
                        .padding(.top, RSpace.s2)
                case .bullet(_, let text):
                    HStack(alignment: .firstTextBaseline, spacing: RSpace.s2) {
                        Text("–")
                            .foregroundStyle(RColor.ink3)
                        Text(inline(text))
                            .foregroundStyle(RColor.ink)
                    }
                    .font(.rReading)
                    .lineSpacing(5)
                case .paragraph(_, let text):
                    Text(inline(text))
                        .font(.rReading)
                        .lineSpacing(5)
                        .foregroundStyle(RColor.ink)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }
}

// MARK: - Scrubber

/// Tactile scrubber: hairline track, ink progress, a knob that grows while dragging, and tabular
/// elapsed / remaining labels that follow the finger.
private struct AudioScrubber: View {
    let current: TimeInterval
    let duration: TimeInterval
    let onSeek: (TimeInterval) -> Void

    @State private var dragProgress: CGFloat?

    private var progress: CGFloat {
        if let dragProgress { return dragProgress }
        guard duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, current / duration)))
    }

    private var shownTime: TimeInterval {
        Double(progress) * duration
    }

    var body: some View {
        VStack(spacing: RSpace.s1) {
            GeometryReader { geo in
                let width = geo.size.width
                let knob: CGFloat = dragProgress == nil ? 12 : 18
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(RColor.bg3)
                        .frame(height: dragProgress == nil ? 4 : 6)
                    Capsule()
                        .fill(RColor.ink)
                        .frame(width: max(0, width * progress), height: dragProgress == nil ? 4 : 6)
                    Circle()
                        .fill(RColor.ink)
                        .overlay(Circle().strokeBorder(RColor.bg2, lineWidth: 2))
                        .frame(width: knob, height: knob)
                        .offset(x: min(max(0, width * progress - knob / 2), width - knob))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if dragProgress == nil { RHaptics.selection() }
                            dragProgress = min(1, max(0, value.location.x / max(width, 1)))
                        }
                        .onEnded { value in
                            let final = min(1, max(0, value.location.x / max(width, 1)))
                            onSeek(Double(final) * duration)
                            dragProgress = nil
                            RHaptics.soft()
                        }
                )
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dragProgress == nil)
            }
            .frame(height: 28)

            HStack {
                Text(RFormat.shortClock(shownTime))
                Spacer()
                Text("-" + RFormat.shortClock(max(0, duration - shownTime)))
            }
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(RColor.ink3)
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(RFormat.shortClock(shownTime)) of \(RFormat.shortClock(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onSeek(min(duration, current + 15))
            case .decrement: onSeek(max(0, current - 15))
            @unknown default: break
            }
        }
    }
}

// MARK: - Player

@MainActor
@Observable
final class MeetingAudioPlayerController: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var rate: Float = 1

    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var loadedURL: URL?
    @ObservationIgnored private var progressTimer: Timer?

    private static let rates: [Float] = [1, 1.25, 1.5, 2]

    var rateLabel: String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }

    func load(url: URL) {
        guard loadedURL != url else { return }
        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.enableRate = true
            player.rate = rate
            player.prepareToPlay()
            audioPlayer = player
            loadedURL = url
            duration = player.duration
            currentTime = 0
        } catch {
            audioPlayer = nil
            loadedURL = nil
            duration = 0
        }
    }

    func togglePlayPause(url: URL) {
        if audioPlayer == nil || loadedURL != url {
            load(url: url)
        }
        guard let audioPlayer else { return }
        if isPlaying {
            audioPlayer.pause()
            isPlaying = false
            stopTimer()
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            audioPlayer.rate = rate
            if audioPlayer.play() {
                isPlaying = true
                startTimer()
            }
        }
    }

    func seek(to time: TimeInterval) {
        guard let audioPlayer else { return }
        audioPlayer.currentTime = max(0, min(time, duration))
        currentTime = audioPlayer.currentTime
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func cycleRate() {
        let index = Self.rates.firstIndex(of: rate) ?? 0
        rate = Self.rates[(index + 1) % Self.rates.count]
        audioPlayer?.rate = rate
    }

    func stop() {
        stopTimer()
        audioPlayer?.stop()
        isPlaying = false
        currentTime = 0
    }

    private func startTimer() {
        stopTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.audioPlayer else { return }
                self.currentTime = player.currentTime
                self.isPlaying = player.isPlaying
            }
        }
    }

    private func stopTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.isPlaying = false
            self?.currentTime = 0
            self?.stopTimer()
        }
    }
}
