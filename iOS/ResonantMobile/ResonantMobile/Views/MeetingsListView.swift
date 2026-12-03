import ResonantSync
import SwiftUI
import UniformTypeIdentifiers

private struct MeetingDayBucket: Identifiable {
    let day: Date
    var meetings: [SyncMeetingRecord]
    var id: Date { day }
}

struct MeetingsListView: View {
    let store: MobileMeetingStore
    let syncController: MobileSyncController
    let calendarService: MobileCalendarService
    let onStartRecording: (UpcomingCalendarMeeting?) -> Void
    let onOpenPairing: () -> Void
    var onOpenSync: () -> Void = {}

    @State private var searchText = ""
    @State private var showingAudioImporter = false
    @State private var importErrorMessage: String?

    private var filteredMeetings: [SyncMeetingRecord] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return store.activeMeetings }
        let query = trimmed.lowercased()
        return store.activeMeetings.filter { meeting in
            (meeting.title?.lowercased().contains(query) ?? false)
                || (meeting.summary?.lowercased().contains(query) ?? false)
                || (meeting.userNotes?.lowercased().contains(query) ?? false)
                || (meeting.postMeetingNotes?.lowercased().contains(query) ?? false)
                || (meeting.transcriptMarkdown?.lowercased().contains(query) ?? false)
        }
    }

    /// Meetings bucketed by calendar day, newest day first (input is already newest first).
    private var meetingsByDay: [MeetingDayBucket] {
        let calendar = Calendar.current
        var buckets: [MeetingDayBucket] = []
        for meeting in filteredMeetings {
            let day = calendar.startOfDay(for: meeting.startedAt)
            if let last = buckets.indices.last, buckets[last].day == day {
                buckets[last].meetings.append(meeting)
            } else {
                buckets.append(MeetingDayBucket(day: day, meetings: [meeting]))
            }
        }
        return buckets
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if !isSearching {
                    syncStatusPill
                        .listRowInsets(EdgeInsets(top: RSpace.s2, leading: RSpace.s4, bottom: RSpace.s2, trailing: RSpace.s4))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)

                    if !calendarService.upcomingMeetings.isEmpty {
                        upNextStrip
                            .listRowInsets(EdgeInsets(top: RSpace.s2, leading: 0, bottom: RSpace.s2, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }

                if filteredMeetings.isEmpty {
                    emptyStateView
                        .listRowInsets(EdgeInsets(top: RSpace.s4, leading: RSpace.s4, bottom: RSpace.s4, trailing: RSpace.s4))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(meetingsByDay) { bucket in
                        Section {
                            ForEach(bucket.meetings) { meeting in
                                NavigationLink {
                                    MeetingDetailView(
                                        meetingID: meeting.id,
                                        store: store,
                                        syncController: syncController
                                    )
                                } label: {
                                    meetingRow(meeting)
                                }
                                .listRowBackground(RColor.bg)
                                .listRowSeparatorTint(RColor.line)
                                .listRowInsets(EdgeInsets(top: RSpace.s3, leading: RSpace.s4, bottom: RSpace.s3, trailing: RSpace.s4))
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        RHaptics.warning()
                                        do {
                                            try store.deleteMeeting(
                                                id: meeting.id,
                                                sourceDeviceID: syncController.localDeviceID
                                            )
                                            Task { await syncController.syncNow() }
                                        } catch {
                                            RHaptics.error()
                                        }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            dayHeader(bucket.day, count: bucket.meetings.count)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(RColor.bg)
            .navigationTitle("Meetings")
            .searchable(text: $searchText, prompt: "Search titles, notes, transcripts")
            .refreshable {
                await syncWithFeedback()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        RHaptics.tap()
                        showingAudioImporter = true
                    } label: {
                        Label("Import Audio", systemImage: "square.and.arrow.down")
                    }
                    .tint(RColor.ink)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        RHaptics.start()
                        onStartRecording(nil)
                    } label: {
                        HStack(spacing: RSpace.s1 + RSpace.half) {
                            Circle().fill(RColor.live).frame(width: 7, height: 7)
                            Text("Record")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .padding(.horizontal, RSpace.s3)
                        .frame(height: 30)
                        .foregroundStyle(RColor.ink)
                        .background(RColor.bg2, in: Capsule())
                        .overlay(Capsule().strokeBorder(RColor.line2, lineWidth: 1))
                    }
                    .buttonStyle(RPressableStyle())
                    .accessibilityLabel("Record a meeting")
                }
            }
            .fileImporter(
                isPresented: $showingAudioImporter,
                allowedContentTypes: [.mpeg4Audio, .wav, .mp3, .audio],
                allowsMultipleSelection: false
            ) { result in
                handleAudioImport(result)
            }
            .alert(
                "Import Failed",
                isPresented: Binding(
                    get: { importErrorMessage != nil },
                    set: { if !$0 { importErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { importErrorMessage = nil }
            } message: {
                Text(importErrorMessage ?? "")
            }
        }
    }

    // MARK: - Sync pill

    private var syncStatusPill: some View {
        HStack(spacing: RSpace.s3) {
            Button {
                RHaptics.tap()
                if syncController.primaryPairedMac == nil {
                    onOpenPairing()
                } else {
                    onOpenSync()
                }
            } label: {
                HStack(spacing: RSpace.s3) {
                    syncGlyph
                    VStack(alignment: .leading, spacing: RSpace.half) {
                        Text(syncPillTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(RColor.ink)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                        Text(syncPillSubtitle)
                            .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(syncController.lastError == nil ? RColor.ink3 : RColor.liveText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RPressableStyle())
            .accessibilityHint(syncController.primaryPairedMac == nil ? "Opens pairing" : "Opens sync settings")

            Button(syncController.primaryPairedMac == nil ? "Pair" : "Sync") {
                if syncController.primaryPairedMac == nil {
                    RHaptics.tap()
                    onOpenPairing()
                } else {
                    Task { await syncWithFeedback() }
                }
            }
            .buttonStyle(.resonant(syncController.primaryPairedMac == nil ? .primary : .secondary, height: RSize.controlSmall))
            .disabled(syncController.isSyncing)
        }
        .padding(.leading, RSpace.s3)
        .padding(.trailing, RSpace.s2)
        .padding(.vertical, RSpace.s2)
        .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RRadius.card, style: .continuous)
                .strokeBorder(RColor.line, lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.2), value: syncController.isSyncing)
    }

    @ViewBuilder
    private var syncGlyph: some View {
        ZStack {
            Circle()
                .fill(RColor.bg)
                .overlay(Circle().strokeBorder(RColor.line2, lineWidth: 1))
            if syncController.isSyncing {
                ProgressView()
                    .controlSize(.mini)
                    .tint(RColor.ink2)
            } else {
                Image(systemName: syncPillIcon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(syncPillColor)
            }
        }
        .frame(width: 32, height: 32)
        .overlay(alignment: .bottomTrailing) {
            if let mac = syncController.primaryPairedMac, syncController.isPeerNearby(mac), !syncController.isSyncing {
                Circle()
                    .fill(RColor.ink)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(RColor.bg2, lineWidth: 2))
                    .offset(x: 1, y: 1)
            }
        }
    }

    private var syncPillIcon: String {
        guard syncController.primaryPairedMac != nil else { return "qrcode.viewfinder" }
        if syncController.lastError != nil { return "exclamationmark.triangle" }
        return "laptopcomputer"
    }

    private var syncPillColor: Color {
        if syncController.lastError != nil { return RColor.liveText }
        guard let mac = syncController.primaryPairedMac else { return RColor.ink2 }
        return syncController.isPeerNearby(mac) ? RColor.ink : RColor.ink3
    }

    private var syncPillTitle: String {
        if syncController.isSyncing {
            switch syncController.progress {
            case .connecting: return "Connecting to Mac…"
            case .authenticating: return "Verifying keys…"
            case .diffing: return "Comparing meetings…"
            case .transferring(let done, let total, _): return "Syncing \(done) of \(total)…"
            default: return "Syncing…"
            }
        }
        guard let mac = syncController.primaryPairedMac else {
            return "Pair with your Mac"
        }
        return mac.deviceName
    }

    private var syncPillSubtitle: String {
        if syncController.isSyncing, case .transferring(_, _, let detail) = syncController.progress {
            return detail
        }
        if let err = syncController.lastError {
            return err
        }
        guard let mac = syncController.primaryPairedMac else {
            return "Offline · Wi-Fi & AWDL · no account"
        }
        let nearby = syncController.isPeerNearby(mac) ? "Nearby" : "Not nearby"
        if let lastSynced = syncController.lastSyncedAt ?? mac.lastSyncedAt {
            return "\(nearby) · synced \(lastSynced.formatted(.relative(presentation: .named)))"
        }
        return "\(nearby) · not synced yet"
    }

    // MARK: - Up next

    private var upNextStrip: some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            REyebrow("Up next")
                .padding(.horizontal, RSpace.s4)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: RSpace.s2) {
                    ForEach(calendarService.upcomingMeetings.prefix(6)) { meeting in
                        upcomingCalendarCard(meeting)
                    }
                }
                .padding(.horizontal, RSpace.s4)
            }
            .scrollClipDisabled()
        }
    }

    private func upcomingCalendarCard(_ meeting: UpcomingCalendarMeeting) -> some View {
        let isNow = meeting.startDate <= Date() && meeting.endDate > Date()
        return VStack(alignment: .leading, spacing: RSpace.s3) {
            VStack(alignment: .leading, spacing: RSpace.s1) {
                HStack(spacing: RSpace.s1 + RSpace.half) {
                    if isNow {
                        Circle().fill(RColor.live).frame(width: 6, height: 6)
                    }
                    Text(isNow ? "NOW" : relativeStart(meeting.startDate).uppercased())
                        .font(.rEyebrow)
                        .tracking(0.6)
                        .foregroundStyle(isNow ? RColor.ink : RColor.ink3)
                }
                Text(meeting.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(RColor.ink)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                Text(meeting.formattedTimeRange)
                    .font(.rMono)
                    .foregroundStyle(RColor.ink3)
                    .lineLimit(1)
            }

            Button {
                RHaptics.start()
                onStartRecording(meeting)
            } label: {
                HStack(spacing: RSpace.s1 + RSpace.half) {
                    Circle().fill(RColor.live).frame(width: 7, height: 7)
                    Text("Record")
                }
            }
            .buttonStyle(.resonant(isNow ? .primary : .secondary, height: RSize.controlSmall, fullWidth: true))
            .accessibilityLabel("Record \(meeting.title)")
        }
        .frame(width: 216, alignment: .leading)
        .rCard(padding: RSpace.s3)
    }

    private func relativeStart(_ date: Date) -> String {
        let minutes = Int(date.timeIntervalSinceNow / 60)
        if minutes < 1 { return "Starting" }
        if minutes < 60 { return "In \(minutes) min" }
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInTomorrow(date) { return "Tomorrow" }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    // MARK: - Rows

    private func dayHeader(_ day: Date, count: Int) -> some View {
        HStack {
            REyebrow(dayLabel(day))
            Spacer()
            Text("\(count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(RColor.ink3)
        }
        .padding(.top, RSpace.s3)
        .padding(.bottom, RSpace.s1)
        .listRowInsets(EdgeInsets(top: 0, leading: RSpace.s4, bottom: 0, trailing: RSpace.s4))
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if calendar.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        }
        return day.formatted(.dateTime.day().month(.abbreviated).year())
    }

    private func meetingRow(_ meeting: SyncMeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            HStack(alignment: .firstTextBaseline, spacing: RSpace.s3) {
                Text(displayTitle(for: meeting))
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(RColor.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(meeting.startedAt.formatted(date: .omitted, time: .shortened))
                    .font(.rMono)
                    .foregroundStyle(RColor.ink3)
            }

            if let preview = previewSnippet(for: meeting) {
                Text(preview)
                    .font(.system(size: 14))
                    .foregroundStyle(RColor.ink2)
                    .lineLimit(2)
                    .lineSpacing(2)
            }

            HStack(spacing: RSpace.s2) {
                if meeting.needsTranscription {
                    RStatusChip(label: "Waiting for Mac", tone: .idle, pulses: true)
                } else if hasTranscript(meeting) {
                    RStatusChip(label: "Transcribed", tone: .on)
                }
                Text(metaLine(for: meeting))
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(RColor.ink3)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, RSpace.half)
        .accessibilityElement(children: .combine)
    }

    private func metaLine(for meeting: SyncMeetingRecord) -> String {
        var parts: [String] = []
        if meeting.durationSeconds >= 1 {
            parts.append(RFormat.duration(meeting.durationSeconds))
        }
        if meeting.wordCount > 0 {
            parts.append("\(meeting.wordCount.formatted()) words")
        }
        if meeting.audioFileName != nil {
            parts.append("audio")
        }
        return parts.joined(separator: " · ")
    }

    private func hasTranscript(_ meeting: SyncMeetingRecord) -> Bool {
        if meeting.wordCount > 0 { return true }
        return !(meeting.transcriptMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    // MARK: - Empty state

    @ViewBuilder
    private var emptyStateView: some View {
        if isSearching {
            VStack(spacing: RSpace.s2) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(RColor.ink3)
                Text("No matches")
                    .font(.rHeadline)
                    .foregroundStyle(RColor.ink)
                Text("Nothing in titles, notes or transcripts matches “\(searchText)”.")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink3)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, RSpace.s10)
        } else {
            VStack(alignment: .leading, spacing: RSpace.s4) {
                RLiveLevelBars(level: 0, isActive: false, barCount: 9, color: RColor.ink3)
                    .frame(width: 60, height: 28)

                VStack(alignment: .leading, spacing: RSpace.s2) {
                    Text("Your meetings live here")
                        .font(.system(size: 20, weight: .semibold))
                        .tracking(-0.3)
                        .foregroundStyle(RColor.ink)
                    Text("Record an in-person meeting on this iPhone. When your Mac is nearby, it transcribes and summarizes it locally and sends the result back. Nothing leaves your devices.")
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: RSpace.s2) {
                    Button {
                        RHaptics.start()
                        onStartRecording(nil)
                    } label: {
                        HStack(spacing: RSpace.s2) {
                            Circle().fill(RColor.live).frame(width: 8, height: 8)
                            Text("Record a meeting")
                        }
                    }
                    .buttonStyle(.resonant(.primary, fullWidth: true))

                    if syncController.primaryPairedMac == nil {
                        Button {
                            RHaptics.tap()
                            onOpenPairing()
                        } label: {
                            Label("Pair with Mac", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(.resonant(.secondary, fullWidth: true))
                    }

                    Button {
                        RHaptics.tap()
                        showingAudioImporter = true
                    } label: {
                        Label("Import audio file", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.resonant(.ghost, fullWidth: true))
                }
            }
            .rCard(padding: RSpace.s5)
        }
    }

    // MARK: - Actions

    private func syncWithFeedback() async {
        guard syncController.primaryPairedMac != nil else { return }
        RHaptics.tap()
        await syncController.syncNow()
        if syncController.lastError == nil {
            RHaptics.success()
        } else {
            RHaptics.warning()
        }
    }

    private func handleAudioImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let firstURL = urls.first else { return }
            Task {
                do {
                    _ = try await store.importAudioFile(
                        from: firstURL,
                        sourceDeviceID: syncController.localDeviceID
                    )
                    RHaptics.success()
                    await syncController.syncNow()
                } catch {
                    RHaptics.error()
                    importErrorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        }
    }

    private func displayTitle(for meeting: SyncMeetingRecord) -> String {
        let trimmed = meeting.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Untitled meeting" : trimmed
    }

    private func previewSnippet(for meeting: SyncMeetingRecord) -> String? {
        for candidate in [meeting.summary, meeting.userNotes, meeting.postMeetingNotes] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }
}
