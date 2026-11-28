import SwiftUI

// MARK: - Shared Transcript Markdown Parser

enum MeetingTranscriptSupport {

    struct Header: Sendable {
        let speakerKey: String
        let speakerLabel: String
        let timestamp: String
    }

    static func parseHeaderLine(
        _ line: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> Header? {
        guard line.hasPrefix("**"),
              let closeBold = line.range(
                of: "**",
                range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex
              )
        else {
            return nil
        }

        let rawSpeakerLabel = String(
            line[line.index(line.startIndex, offsetBy: 2)..<closeBold.lowerBound]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSpeakerLabel.isEmpty,
              let openParen = line.range(of: "("),
              let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex)
        else {
            return nil
        }

        let timestamp = String(line[openParen.upperBound..<closeParen.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpeakerKey = explicitSpeakerKey(in: line)
            ?? MeetingSpeakerAliasResolver.storageKey(
                forTranscriptLabel: rawSpeakerLabel,
                aliases: speakerAliases
            )
            ?? (parseTimestampSeconds(timestamp) != nil ? "named:\(rawSpeakerLabel.lowercased())" : nil)
        guard let speakerKey = resolvedSpeakerKey else { return nil }

        let speakerLabel = MeetingSpeaker(storageKey: speakerKey)?
            .resolvedDisplayLabel(using: speakerAliases)
            ?? speakerAliases[speakerKey]
            ?? rawSpeakerLabel

        return Header(
            speakerKey: speakerKey,
            speakerLabel: speakerLabel,
            timestamp: timestamp
        )
    }

    static func headerLine(
        speakerKey: String,
        timestamp: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> String {
        let speakerLabel = MeetingSpeaker(storageKey: speakerKey)?
            .resolvedDisplayLabel(using: speakerAliases)
            ?? speakerAliases[speakerKey]
            ?? "Speaker"
        return "**\(speakerLabel)** (\(timestamp)) <!-- speaker:\(speakerKey) -->"
    }

    static func parseTimestampSeconds(_ timestamp: String) -> TimeInterval? {
        let parts = timestamp
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
            .compactMap { Int($0) }
        switch parts.count {
        case 2: return TimeInterval(parts[0] * 60 + parts[1])
        case 3: return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default: return nil
        }
    }

    private static func explicitSpeakerKey(in line: String) -> String? {
        guard let commentRange = line.range(of: "<!-- speaker:") else { return nil }
        guard let endRange = line.range(of: "-->", range: commentRange.upperBound..<line.endIndex) else {
            return nil
        }
        let storageKey = String(line[commentRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return storageKey.isEmpty ? nil : storageKey
    }
}

// MARK: - Interactive Transcript Panel

/// Transcript view supporting full in-transcript search, inline speaker renaming via
/// click-to-edit popover, synchronized audio highlight, and clickable jump timestamps.
struct MeetingTranscriptPanelView: View {
    struct UtteranceLine: Identifiable, Sendable {
        let id: Int
        let speakerKey: String
        let fallbackSpeakerLabel: String
        let timestamp: String
        let offsetSeconds: TimeInterval
        let text: String

        func speakerLabel(using aliases: MeetingSpeakerAliasMap) -> String {
            if let speaker = MeetingSpeaker(storageKey: speakerKey) {
                return speaker.resolvedDisplayLabel(using: aliases)
            }
            return aliases[speakerKey] ?? fallbackSpeakerLabel
        }

        var speakerColor: Color {
            if let speaker = MeetingSpeaker(storageKey: speakerKey) {
                return speaker.color
            }
            if let speaker = MeetingSpeaker.legacySpeaker(forTranscriptLabel: fallbackSpeakerLabel) {
                return speaker.color
            }
            return MeetingSpeaker.them.color
        }
    }

    let meeting: MeetingEntry
    let markdownPath: String
    @Binding var speakerAliases: [String: String]
    let userDisplayName: String?
    let userEmail: String?
    var localAIRefinementEnabled: Bool = false
    var isRefiningWithLocalAI: Bool = false
    var refinementError: String? = nil
    var onRefineWithLocalAI: () -> Void = {}
    var onRevertToOriginal: () -> Void = {}
    var playbackCurrentTime: TimeInterval? = nil
    var isAudioPlaying: Bool = false
    var targetScrollOffset: TimeInterval? = nil
    var scrollNonce: Int = 0
    var onScrollToLineID: ((Int) -> Void)? = nil
    let onSeekToTimestamp: (TimeInterval) -> Void

    @State private var utteranceLines: [UtteranceLine] = []
    @State private var isLoading = false
    @State private var transcriptQuery = ""
    @State private var editingSpeakerKey: String?
    @State private var renameDraft = ""
    @State private var highlightedLineID: Int?
    @State private var viewingOriginal = false

    private var effectiveMarkdownPath: String {
        if !viewingOriginal,
           let refinedPath = meeting.refinedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !refinedPath.isEmpty {
            return refinedPath
        }
        if viewingOriginal,
           let originalPath = meeting.originalTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !originalPath.isEmpty {
            return originalPath
        }
        return markdownPath
    }

    private var reloadToken: String {
        "\(effectiveMarkdownPath)|\(meeting.refinedTranscriptUpdatedAt?.timeIntervalSinceReferenceDate ?? 0)"
    }

    private var candidateAttendees: [String] {
        MeetingSpeakerAliasResolver.candidateAttendeeLabels(
            from: meeting.captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )
    }

    private var detectedSpeakers: [MeetingSpeaker] {
        Array(Set(utteranceLines.compactMap { MeetingSpeaker(storageKey: $0.speakerKey) })).sorted {
            Self.speakerRank($0) < Self.speakerRank($1)
        }
    }

    private var filteredLines: [UtteranceLine] {
        let trimmed = transcriptQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return utteranceLines }
        let lower = trimmed.lowercased()
        return utteranceLines.filter { line in
            line.text.lowercased().contains(lower)
                || line.speakerLabel(using: speakerAliases).lowercased().contains(lower)
        }
    }

    private var activePlaybackLineID: Int? {
        guard isAudioPlaying, let currentTime = playbackCurrentTime else { return nil }
        return utteranceLines.last(where: { $0.offsetSeconds <= currentTime + 0.35 })?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if utteranceLines.isEmpty {
                Text("No transcript recorded for this meeting.")
                    .foregroundStyle(.secondary)
                    .italic()
            } else {
                transcriptRefinementBar
                transcriptToolbar

                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(filteredLines) { line in
                        utteranceRow(line)
                            .id("transcript-line-\(line.id)")
                    }
                }
            }
        }
        .onChange(of: meeting.id) { _, _ in
            viewingOriginal = false
        }
        .onChange(of: scrollNonce) { _, _ in
            scrollToTargetIfNeeded()
        }
        .task(id: reloadToken) {
            await loadTranscript()
        }
    }

    private var transcriptRefinementBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if meeting.hasRefinedTranscript {
                    Picker("Transcript version", selection: $viewingOriginal) {
                        Text("Refined").tag(false)
                        Text("Original").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Original (immutable)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if meeting.hasRefinedTranscript {
                    Button {
                        viewingOriginal = false
                        onRevertToOriginal()
                    } label: {
                        Label("Revert", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRefiningWithLocalAI)
                    .help("Remove the refined overlay and restore the immutable original transcript")
                }

                Button {
                    viewingOriginal = false
                    onRefineWithLocalAI()
                } label: {
                    if isRefiningWithLocalAI {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Refining…")
                                .font(.system(size: 11, weight: .medium))
                        }
                    } else {
                        Label(
                            localAIRefinementEnabled ? "Refine Locally" : "Local AI",
                            systemImage: "cpu"
                        )
                        .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRefiningWithLocalAI)
                .help(
                    localAIRefinementEnabled
                        ? "Refine transcript with your local AI runtime while keeping the original immutable in the vault"
                        : "Configure Ollama, LM Studio, or another local AI runtime in Settings → Meetings"
                )
            }

            if meeting.hasRefinedTranscript {
                HStack(spacing: 5) {
                    Image(systemName: viewingOriginal ? "lock.shield.fill" : "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(viewingOriginal ? .secondary : SettingsPalette.infoText)
                    if viewingOriginal {
                        Text("Viewing read-only immutable original transcript from your vault.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Refined by \(meeting.refinedTranscriptModel ?? "Local AI") · immutable original preserved in vault")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = refinementError?.trimmingCharacters(in: .whitespacesAndNewlines),
               !error.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(SettingsPalette.mutedCardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SettingsPalette.border.opacity(0.4), lineWidth: 0.5)
        )
    }

    nonisolated static func resolveTargetLineID(
        for targetOffset: TimeInterval,
        in lines: [UtteranceLine]
    ) -> Int? {
        guard !lines.isEmpty else { return nil }
        if let exact = lines.first(where: { abs($0.offsetSeconds - targetOffset) < 0.001 }) {
            return exact.id
        }
        if let preceding = lines.last(where: { $0.offsetSeconds <= targetOffset }) {
            return preceding.id
        }
        return lines.min(by: {
            abs($0.offsetSeconds - targetOffset) < abs($1.offsetSeconds - targetOffset)
        })?.id
    }

    private func scrollToTargetIfNeeded() {
        guard let targetScrollOffset,
              let lineID = Self.resolveTargetLineID(for: targetScrollOffset, in: utteranceLines) else {
            return
        }
        if !transcriptQuery.isEmpty && !filteredLines.contains(where: { $0.id == lineID }) {
            transcriptQuery = ""
        }
        highlightedLineID = lineID
        Task { @MainActor in
            await Task.yield()
            onScrollToLineID?(lineID)
        }
    }

    private var transcriptToolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                TextField("Find in transcript…", text: $transcriptQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !transcriptQuery.isEmpty {
                    Text("\(filteredLines.count) matches")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Button {
                        transcriptQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SettingsPalette.mutedCardBackground)
            )

            if !detectedSpeakers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("Speakers:")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                        ForEach(detectedSpeakers, id: \.storageKey) { speaker in
                            speakerRenamePill(for: speaker)
                        }
                    }
                }
            }
        }
    }

    private func speakerRenamePill(for speaker: MeetingSpeaker) -> some View {
        let isPopoverPresented = Binding<Bool>(
            get: { editingSpeakerKey == speaker.storageKey },
            set: { if !$0 { editingSpeakerKey = nil } }
        )

        return Button {
            renameDraft = speaker.resolvedDisplayLabel(using: speakerAliases)
            editingSpeakerKey = speaker.storageKey
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(speaker.color)
                    .frame(width: 6, height: 6)
                Text(speaker.resolvedDisplayLabel(using: speakerAliases))
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "pencil")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(SettingsPalette.mutedCardBackground)
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: isPopoverPresented) {
            speakerRenamePopover(speakerKey: speaker.storageKey, fallback: speaker.legacyDisplayLabel)
        }
    }

    private func utteranceRow(_ line: UtteranceLine) -> some View {
        let isActive = activePlaybackLineID == line.id || highlightedLineID == line.id
        let isEditingInline = editingSpeakerKey == "row:\(line.id):\(line.speakerKey)"

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    renameDraft = line.speakerLabel(using: speakerAliases)
                    editingSpeakerKey = "row:\(line.id):\(line.speakerKey)"
                } label: {
                    Text(line.speakerLabel(using: speakerAliases))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(line.speakerColor)
                }
                .buttonStyle(.plain)
                .help("Click to rename speaker")
                .popover(isPresented: Binding(
                    get: { isEditingInline },
                    set: { if !$0 { editingSpeakerKey = nil } }
                )) {
                    speakerRenamePopover(speakerKey: line.speakerKey, fallback: line.fallbackSpeakerLabel)
                }

                Button {
                    onSeekToTimestamp(line.offsetSeconds)
                } label: {
                    Text(line.timestamp)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(isActive ? SettingsPalette.infoText : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isActive ? SettingsPalette.infoFill : SettingsPalette.mutedCardBackground)
                        )
                }
                .buttonStyle(.plain)
                .help("Jump playback to \(line.timestamp)")
            }

            Text(line.text)
                .font(.system(size: 13.5))
                .foregroundStyle(.primary)
                .lineSpacing(3.5)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? SettingsPalette.infoFill.opacity(0.45) : Color.clear)
        )
    }

    private func speakerRenamePopover(speakerKey: String, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Speaker")
                .font(.system(size: 13, weight: .semibold))
            TextField(fallback, text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .onSubmit {
                    commitSpeakerRename(speakerKey: speakerKey)
                }
            if speakerKey != MeetingSpeaker.you.storageKey, !candidateAttendees.isEmpty {
                Menu("Assign calendar attendee…") {
                    ForEach(candidateAttendees, id: \.self) { attendee in
                        Button(attendee) {
                            speakerAliases[speakerKey] = attendee
                            editingSpeakerKey = nil
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .font(.system(size: 11.5))
            }
            HStack {
                Spacer()
                Button("Reset") {
                    speakerAliases.removeValue(forKey: speakerKey)
                    editingSpeakerKey = nil
                }
                Button("Save") {
                    commitSpeakerRename(speakerKey: speakerKey)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
    }

    private func commitSpeakerRename(speakerKey: String) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            speakerAliases.removeValue(forKey: speakerKey)
        } else {
            speakerAliases[speakerKey] = trimmed
        }
        editingSpeakerKey = nil
    }

    private func loadTranscript() async {
        highlightedLineID = nil
        isLoading = true
        let normalizedAliases = MeetingSpeakerAliasResolver.normalized(speakerAliases)
        let loadedLines = await Self.loadUtteranceLines(
            fromRelativePath: effectiveMarkdownPath,
            speakerAliases: normalizedAliases
        )
        utteranceLines = loadedLines
        let mergedAliases = MeetingSpeakerAliasResolver.mergedAliases(
            existing: normalizedAliases,
            speakers: loadedLines.compactMap { MeetingSpeaker(storageKey: $0.speakerKey) },
            captureContext: meeting.captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )
        if mergedAliases != normalizedAliases {
            speakerAliases = mergedAliases
        }
        isLoading = false
        scrollToTargetIfNeeded()
    }

    nonisolated static func loadUtteranceLines(
        fromRelativePath markdownPath: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) async -> [UtteranceLine] {
        await Task.detached(priority: .utility) {
            let url = AppSupportPaths.resonantRoot().appendingPathComponent(markdownPath)
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return parseUtteranceLines(from: content, speakerAliases: speakerAliases)
        }.value
    }

    nonisolated static func parseUtteranceLines(
        from content: String,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> [UtteranceLine] {
        let lines = content.components(separatedBy: "\n")
        var inTranscript = false
        var results: [UtteranceLine] = []
        var currentSpeakerKey = ""
        var currentSpeakerLabel = ""
        var currentTimestamp = ""
        var currentOffset: TimeInterval = 0
        var currentText = ""
        var unattributedLines: [String] = []
        var index = 0

        func appendCurrentIfNeeded() {
            guard !currentText.isEmpty, !currentSpeakerKey.isEmpty else { return }
            results.append(
                UtteranceLine(
                    id: index,
                    speakerKey: currentSpeakerKey,
                    fallbackSpeakerLabel: currentSpeakerLabel,
                    timestamp: currentTimestamp,
                    offsetSeconds: currentOffset,
                    text: currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            )
            index += 1
            currentText = ""
        }

        for line in lines {
            if line.hasPrefix("## Transcript") {
                inTranscript = true
                continue
            }
            if inTranscript && line.hasPrefix("## ") {
                appendCurrentIfNeeded()
                break
            }
            if !inTranscript { continue }

            if let header = MeetingTranscriptSupport.parseHeaderLine(line, speakerAliases: speakerAliases) {
                appendCurrentIfNeeded()
                currentSpeakerKey = header.speakerKey
                currentSpeakerLabel = header.speakerLabel
                currentTimestamp = header.timestamp
                currentOffset = MeetingTranscriptSupport.parseTimestampSeconds(header.timestamp) ?? 0
            } else {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if currentSpeakerKey.isEmpty {
                        unattributedLines.append(trimmed)
                    } else {
                        currentText += (currentText.isEmpty ? "" : " ") + trimmed
                    }
                }
            }
        }
        appendCurrentIfNeeded()
        if results.isEmpty, !unattributedLines.isEmpty {
            results.append(
                UtteranceLine(
                    id: 0,
                    speakerKey: "transcript",
                    fallbackSpeakerLabel: "Transcript",
                    timestamp: "",
                    offsetSeconds: 0,
                    text: unattributedLines.joined(separator: "\n")
                )
            )
        }
        return results
    }

    private nonisolated static func speakerRank(_ speaker: MeetingSpeaker) -> Int {
        switch speaker {
        case .you: return 0
        case .them: return 1
        case .participant(let id): return 100 + (MeetingSpeaker.participantIndex(for: id) ?? 999)
        }
    }
}
