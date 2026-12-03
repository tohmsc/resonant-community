import ResonantSync
import SwiftUI

/// Discreet, notebook-first capture screen: looks like a calm meeting pad on a table, with a
/// single-line monochrome status strip, auto-naming from the matching calendar slot or current
/// location, understated bottom controls, and a one-tap dim curtain while recording.
struct RecordMeetingView: View {
    let store: MobileMeetingStore
    let syncController: MobileSyncController
    let calendarService: MobileCalendarService
    let locationService: MobileLocationService
    let recorder: MobileAudioRecorder
    @Binding var prefilledCalendarMeeting: UpcomingCalendarMeeting?
    let onSavedMeeting: (SyncMeetingRecord) -> Void

    private enum Field: Hashable {
        case title
        case notes
    }

    @State private var titleText = ""
    @State private var liveNotes = ""
    @State private var activeCalendarContext: UpcomingCalendarMeeting?
    @State private var isExplicitCalendarSelection = false
    @State private var dismissedCalendarEventID: String?
    @State private var resolvedPlace: MeetingAutoTitleFormatter.ResolvedPlace?
    @State private var lastAutoSuggestedTitle: String?
    @State private var hasManualTitle = false
    @State private var autoNameTask: Task<Void, Never>?
    @State private var isDiscreetCurtainActive = false
    @State private var showingDiscardAlert = false
    @State private var unsavedRecording: MobileAudioRecorder.CompletedRecording?
    @State private var saveError: String?
    @State private var markToast: String?
    @State private var markToastID = UUID()
    @FocusState private var focusedField: Field?

    private var isLive: Bool { recorder.isRecording && !recorder.isPaused }
    private var isNotesFocused: Bool { focusedField == .notes }

    var body: some View {
        ZStack {
            NavigationStack {
                VStack(alignment: .leading, spacing: RSpace.s3) {
                    titleBlock
                        .padding(.top, RSpace.s2)

                    quietStatusBar

                    messages

                    notesPad
                        .padding(.bottom, RSpace.s2)
                }
                .padding(.horizontal, RSpace.s4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(RColor.bg.ignoresSafeArea())
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if focusedField == nil {
                        controlsBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.32, dampingFraction: 0.9), value: focusedField)
                .animation(.spring(response: 0.28, dampingFraction: 0.86), value: recorder.isRecording)
                .animation(.easeOut(duration: 0.18), value: recorder.isPaused)
                .navigationTitle(recorder.isRecording ? "Notes" : "New Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
                .onAppear {
                    applyPrefillOrCalendarAutoName(at: Date())
                }
                .onChange(of: prefilledCalendarMeeting) { _, _ in
                    applyPrefillOrCalendarAutoName(at: Date())
                }
                .onChange(of: titleText) { _, newValue in
                    if newValue != (lastAutoSuggestedTitle ?? "") {
                        hasManualTitle = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || lastAutoSuggestedTitle != nil
                    }
                }
                .onChange(of: recorder.isRecording) { _, recording in
                    if !recording {
                        isDiscreetCurtainActive = false
                    }
                }
                .alert("Discard this note?", isPresented: $showingDiscardAlert) {
                    Button("Keep", role: .cancel) {}
                    Button("Discard", role: .destructive) {
                        RHaptics.warning()
                        recorder.cancelRecording()
                        resetDraftState()
                    }
                } message: {
                    Text("The audio and notes for this session will be removed from this iPhone.")
                }
            }

            if isDiscreetCurtainActive && recorder.isRecording {
                discreetCurtain
                    .transition(.opacity)
                    .zIndex(20)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isDiscreetCurtainActive)
        .statusBarHidden(isDiscreetCurtainActive && recorder.isRecording)
    }

    // MARK: - Title & Auto-Name Context

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: RSpace.s1 + RSpace.half) {
            TextField("Meeting title", text: $titleText)
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(RColor.ink)
                .submitLabel(.done)
                .focused($focusedField, equals: .title)
                .onSubmit { focusedField = nil }

            if let context = activeCalendarContext {
                HStack(spacing: RSpace.s2) {
                    Image(systemName: "calendar")
                        .font(.system(size: 11, weight: .medium))
                    Text(calendarContextLine(context))
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !recorder.isRecording {
                        Button {
                            RHaptics.tap()
                            dismissedCalendarEventID = context.id
                            activeCalendarContext = nil
                            isExplicitCalendarSelection = false
                            if titleText == lastAutoSuggestedTitle {
                                lastAutoSuggestedTitle = nil
                                titleText = ""
                            }
                            hasManualTitle = true
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Remove calendar match")
                    }
                }
                .foregroundStyle(RColor.ink3)
            } else if let place = resolvedPlace {
                HStack(spacing: RSpace.s2) {
                    Image(systemName: "location")
                        .font(.system(size: 11, weight: .medium))
                    Text("Auto-named from \(place.name)")
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !recorder.isRecording {
                        Button {
                            RHaptics.tap()
                            resolvedPlace = nil
                            if titleText == lastAutoSuggestedTitle {
                                lastAutoSuggestedTitle = nil
                                titleText = ""
                                hasManualTitle = true
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Clear location name")
                    }
                }
                .foregroundStyle(RColor.ink3)
            }
        }
    }

    private func calendarContextLine(_ meeting: UpcomingCalendarMeeting) -> String {
        var parts = [meeting.formattedTimeRange]
        if !meeting.attendeeNames.isEmpty {
            parts.append(meeting.attendeeNames.count == 1 ? "1 person" : "\(meeting.attendeeNames.count) people")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Quiet Status Bar

    private var quietStatusBar: some View {
        HStack(spacing: RSpace.s3) {
            HStack(spacing: RSpace.s2) {
                Circle()
                    .fill(isLive ? RColor.ink.opacity(0.75) : RColor.ink3.opacity(0.4))
                    .frame(width: 6, height: 6)

                Text(statusLabel)
                    .font(.rEyebrow)
                    .tracking(0.5)
                    .foregroundStyle(isLive ? RColor.ink2 : RColor.ink3)

                Text("·")
                    .foregroundStyle(RColor.ink3.opacity(0.5))

                Text(RFormat.clock(recorder.elapsedSeconds))
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(recorder.isPaused ? RColor.ink3 : RColor.ink)
                    .accessibilityLabel("Elapsed \(RFormat.clock(recorder.elapsedSeconds))")
            }

            Spacer(minLength: 0)

            SubtleLevelRibbon(
                levels: recorder.levelHistory,
                tint: isLive ? RColor.ink2 : RColor.ink3,
                isActive: isLive
            )
            .frame(width: 58, height: 14)
        }
        .padding(.horizontal, RSpace.s3)
        .frame(height: 38)
        .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.well, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RRadius.well, style: .continuous)
                .strokeBorder(RColor.line, lineWidth: 1)
        )
    }

    private var statusLabel: String {
        if recorder.isRecording && !recorder.isPaused {
            return "LISTENING"
        }
        if recorder.isPaused {
            return "PAUSED"
        }
        return "ON DEVICE"
    }

    @ViewBuilder
    private var messages: some View {
        if let status = recorder.statusMessage {
            Label(status, systemImage: "info.circle")
                .font(.rCaption)
                .foregroundStyle(RColor.ink3)
        }
        if let error = recorder.errorMessage ?? saveError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.rCaption)
                .foregroundStyle(RColor.liveText)
        }
    }

    // MARK: - Notes Pad

    private var notesPad: some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            HStack {
                REyebrow("Notes")
                Spacer()
                if let markToast {
                    Text(markToast)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(RColor.ink)
                        .transition(.opacity)
                } else {
                    Text("Syncs privately to your Mac")
                        .font(.rCaption)
                        .foregroundStyle(RColor.ink3)
                }
            }
            .animation(.easeOut(duration: 0.2), value: markToast)

            ZStack(alignment: .topLeading) {
                if liveNotes.isEmpty {
                    Text("Decisions, names, follow-ups…")
                        .font(.rReading)
                        .foregroundStyle(RColor.ink3.opacity(0.65))
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $liveNotes)
                    .font(.rReading)
                    .lineSpacing(3)
                    .foregroundStyle(RColor.ink)
                    .scrollContentBackground(.hidden)
                    .focused($focusedField, equals: .notes)
            }
            .padding(.horizontal, RSpace.s2)
            .padding(.vertical, RSpace.s1)
            .frame(maxHeight: .infinity)
            .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: RRadius.card, style: .continuous)
                    .strokeBorder(isNotesFocused ? RColor.line2 : RColor.line, lineWidth: 1)
            )
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - Discreet Bottom Controls

    private var controlsBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(RColor.line)
                .frame(height: 1)

            if recorder.isRecording || unsavedRecording != nil {
                HStack(spacing: RSpace.s2) {
                    if recorder.isRecording {
                        Button(action: addMark) {
                            Label("Mark", systemImage: "bookmark")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .buttonStyle(.resonant(.secondary, height: RSize.control))
                        .accessibilityLabel("Mark this moment in notes")

                        Button(action: togglePause) {
                            Label(
                                recorder.isPaused ? "Resume" : "Pause",
                                systemImage: recorder.isPaused ? "play.fill" : "pause.fill"
                            )
                            .font(.system(size: 14, weight: .medium))
                        }
                        .buttonStyle(.resonant(.secondary, height: RSize.control))
                        .accessibilityLabel(recorder.isPaused ? "Resume listening" : "Pause listening")
                    }

                    Spacer(minLength: 0)

                    Button(action: stopAndSave) {
                        Label(
                            unsavedRecording != nil ? "Retry save" : "Finish",
                            systemImage: unsavedRecording != nil ? "arrow.clockwise" : "checkmark"
                        )
                        .font(.system(size: 14, weight: .semibold))
                    }
                    .buttonStyle(.resonant(.primary, height: RSize.control))
                    .accessibilityLabel(unsavedRecording != nil ? "Retry saving note" : "Finish and save note")
                }
                .padding(.horizontal, RSpace.s4)
                .padding(.vertical, RSpace.s3)
            } else {
                Button(action: startRecording) {
                    Label("Start note", systemImage: "mic")
                        .font(.system(size: 15, weight: .semibold))
                }
                .buttonStyle(.resonant(.primary, height: RSize.control, fullWidth: true))
                .padding(.horizontal, RSpace.s4)
                .padding(.vertical, RSpace.s3)
                .accessibilityLabel("Start meeting note and audio capture")
            }
        }
        .background(RColor.bg)
    }

    // MARK: - Discreet Dim Curtain

    private var discreetCurtain: some View {
        ZStack {
            Color(red: 0.03, green: 0.033, blue: 0.038)
                .ignoresSafeArea()

            VStack(spacing: RSpace.s3) {
                Circle()
                    .fill(Color.white.opacity(isLive ? 0.24 : 0.12))
                    .frame(width: 5, height: 5)

                Text(RFormat.clock(recorder.elapsedSeconds))
                    .font(.system(size: 20, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.24))

                Text("Tap anywhere to show notes")
                    .font(.rCaption)
                    .foregroundStyle(Color.white.opacity(0.16))
                    .padding(.top, RSpace.s2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            RHaptics.soft()
            isDiscreetCurtainActive = false
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Discreet screen mode, elapsed \(RFormat.clock(recorder.elapsedSeconds)). Tap anywhere to show notes.")
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if recorder.isRecording {
                Button {
                    RHaptics.soft()
                    focusedField = nil
                    isDiscreetCurtainActive = true
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(RColor.ink2)
                }
                .accessibilityLabel("Dim screen")
            }
        }

        ToolbarItem(placement: .topBarTrailing) {
            if recorder.isRecording {
                Button("Discard", role: .destructive) {
                    RHaptics.warning()
                    showingDiscardAlert = true
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(RColor.ink3)
            }
        }

        ToolbarItemGroup(placement: .keyboard) {
            if isNotesFocused && recorder.isRecording {
                Button {
                    addMark()
                } label: {
                    Label("Mark", systemImage: "bookmark")
                }
                Button {
                    togglePause()
                } label: {
                    Label(
                        recorder.isPaused ? "Resume" : "Pause",
                        systemImage: recorder.isPaused ? "play.fill" : "pause.fill"
                    )
                }
                Text(RFormat.clock(recorder.elapsedSeconds))
                    .font(.rMono)
                    .monospacedDigit()
                    .foregroundStyle(recorder.isPaused ? RColor.ink3 : RColor.ink)
            }
            Spacer()
            Button("Done") {
                focusedField = nil
            }
            .fontWeight(.semibold)
        }
    }

    // MARK: - Auto-Naming

    /// Applies an explicit calendar prefill from Meetings, or refreshes the automatic on-device
    /// calendar slot suggestion while idle. Never replaces an explicit selection, a manual title,
    /// an active recording, or a pending unsaved recording awaiting retry, and never calls reverse
    /// geocoding passively before recording.
    private func applyPrefillOrCalendarAutoName(at date: Date) {
        guard !recorder.isRecording, unsavedRecording == nil else { return }

        if let meeting = prefilledCalendarMeeting {
            prefilledCalendarMeeting = nil
            applyCalendarAutoTitle(meeting, explicit: true)
            return
        }

        guard !isExplicitCalendarSelection else { return }

        if hasManualTitle {
            // Preserve the user's manual title, while keeping non-explicit calendar metadata fresh
            // so a stale automatic suggestion cannot stick onto a later recording.
            activeCalendarContext = currentAutoMatchedCalendarEvent(at: date)
            return
        }

        if let matched = currentAutoMatchedCalendarEvent(at: date) {
            applyCalendarAutoTitle(matched, explicit: false)
        } else if activeCalendarContext != nil {
            clearAutoSuggestedCalendarContext()
        }
    }

    /// Runs once when recording actually starts: preserves an explicit calendar pick or manual
    /// title, always revalidates non-explicit calendar metadata against the current slot (so a
    /// stale automatic match from earlier never attaches to a later meeting), and falls back to
    /// opt-in location naming when no calendar slot or manual title exists.
    private func resolveAutoNameForRecordingStart(at date: Date) {
        if let meeting = prefilledCalendarMeeting {
            prefilledCalendarMeeting = nil
            applyCalendarAutoTitle(meeting, explicit: true)
            return
        }

        guard !isExplicitCalendarSelection else { return }

        let matched = currentAutoMatchedCalendarEvent(at: date)
        if hasManualTitle {
            activeCalendarContext = matched
            return
        }

        if let matched {
            applyCalendarAutoTitle(matched, explicit: false)
            return
        }

        if activeCalendarContext != nil {
            clearAutoSuggestedCalendarContext()
        }

        guard locationService.isEnabledAndAuthorized else { return }
        autoNameTask?.cancel()
        autoNameTask = Task { @MainActor in
            guard let place = await locationService.resolveCurrentPlace() else { return }
            guard !Task.isCancelled, !hasManualTitle, activeCalendarContext == nil else { return }
            let suggested = MeetingAutoTitleFormatter.formatPlaceTitle(place)
            resolvedPlace = place
            lastAutoSuggestedTitle = suggested
            titleText = suggested
        }
    }

    private func currentAutoMatchedCalendarEvent(at date: Date) -> UpcomingCalendarMeeting? {
        guard let matched = calendarService.matchingEvent(at: date),
              matched.id != dismissedCalendarEventID else {
            return nil
        }
        return matched
    }

    private func applyCalendarAutoTitle(_ meeting: UpcomingCalendarMeeting, explicit: Bool) {
        autoNameTask?.cancel()
        autoNameTask = nil
        resolvedPlace = nil
        activeCalendarContext = meeting
        isExplicitCalendarSelection = explicit
        lastAutoSuggestedTitle = meeting.title
        titleText = meeting.title
        hasManualTitle = false
    }

    private func clearAutoSuggestedCalendarContext() {
        activeCalendarContext = nil
        isExplicitCalendarSelection = false
        if titleText == lastAutoSuggestedTitle {
            lastAutoSuggestedTitle = nil
            titleText = ""
        }
    }

    private func resolvedFinalTitle(startedAt: Date) -> String {
        let trimmed = titleText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let calendarTitle = activeCalendarContext?.title, !calendarTitle.isEmpty {
            return calendarTitle
        }
        if !hasManualTitle, activeCalendarContext == nil, let matched = calendarService.matchingEvent(at: startedAt) {
            activeCalendarContext = matched
            return matched.title
        }
        if let place = resolvedPlace {
            return MeetingAutoTitleFormatter.formatPlaceTitle(place)
        }
        return MeetingAutoTitleFormatter.fallbackTimeOfDayTitle(at: startedAt)
    }

    // MARK: - Actions

    private func startRecording() {
        saveError = nil
        RHaptics.soft()
        resolveAutoNameForRecordingStart(at: Date())
        Task {
            let started = await recorder.startRecording()
            if !started {
                autoNameTask?.cancel()
                autoNameTask = nil
                RHaptics.error()
            }
        }
    }

    private func togglePause() {
        RHaptics.soft()
        if recorder.isPaused {
            recorder.resume()
        } else {
            recorder.pause()
        }
    }

    private func addMark() {
        guard recorder.isRecording else { return }
        let stamp = RFormat.clock(recorder.elapsedSeconds)
        let separator = liveNotes.isEmpty || liveNotes.hasSuffix("\n") ? "" : "\n"
        liveNotes += "\(separator)[\(stamp)] "
        RHaptics.soft()
        let token = UUID()
        markToastID = token
        markToast = "Marked \(stamp)"
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if markToastID == token { markToast = nil }
        }
    }

    private func stopAndSave() {
        RHaptics.soft()
        isDiscreetCurtainActive = false
        guard let completed = unsavedRecording ?? recorder.stopRecording() else {
            RHaptics.error()
            saveError = "Recording could not be finalized."
            return
        }
        let finalTitle = resolvedFinalTitle(startedAt: completed.startedAt)
        do {
            unsavedRecording = completed
            let record = try store.saveRecordedMeeting(
                title: finalTitle,
                startedAt: completed.startedAt,
                endedAt: completed.endedAt,
                durationSeconds: completed.durationSeconds,
                liveNotes: liveNotes,
                recordingURL: completed.fileURL,
                calendarEventID: activeCalendarContext?.id,
                organizerName: activeCalendarContext?.organizerName,
                attendeeNames: activeCalendarContext?.attendeeNames ?? [],
                attendeeEmails: activeCalendarContext?.attendeeEmails ?? [],
                sourceDeviceID: syncController.localDeviceID
            )
            resetDraftState()
            RHaptics.success()
            onSavedMeeting(record)
            Task { await syncController.syncNow() }
        } catch {
            RHaptics.error()
            saveError = error.localizedDescription
        }
    }

    private func resetDraftState() {
        autoNameTask?.cancel()
        autoNameTask = nil
        titleText = ""
        liveNotes = ""
        activeCalendarContext = nil
        isExplicitCalendarSelection = false
        dismissedCalendarEventID = nil
        resolvedPlace = nil
        lastAutoSuggestedTitle = nil
        hasManualTitle = false
        unsavedRecording = nil
        saveError = nil
        focusedField = nil
        isDiscreetCurtainActive = false
    }
}

/// Low-contrast hairline audio ribbon: reassures the user the microphone is live without drawing
/// attention across a meeting table.
private struct SubtleLevelRibbon: View {
    let levels: [Float]
    let tint: Color
    let isActive: Bool

    var body: some View {
        Canvas { context, size in
            let sampleCount = min(levels.count, 16)
            guard sampleCount > 0 else { return }
            let slice = levels.suffix(sampleCount)
            let spacing: CGFloat = 2
            let barWidth = max(1.5, (size.width - spacing * CGFloat(sampleCount - 1)) / CGFloat(sampleCount))
            let midY = size.height / 2

            for (index, level) in slice.enumerated() {
                let clamped = CGFloat(max(0, min(1, level)))
                let shaped = pow(clamped, 0.85)
                let height = isActive ? max(2, shaped * size.height * 0.9) : 2
                let x = CGFloat(index) * (barWidth + spacing)
                let rect = CGRect(x: x, y: midY - height / 2, width: barWidth, height: height)
                let opacity = isActive ? 0.25 + 0.55 * shaped : 0.22
                context.fill(
                    Path(roundedRect: rect, cornerRadius: barWidth / 2, style: .continuous),
                    with: .color(tint.opacity(opacity))
                )
            }
        }
        .accessibilityHidden(true)
    }
}
