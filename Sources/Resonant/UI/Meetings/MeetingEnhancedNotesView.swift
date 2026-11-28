import SwiftUI

/// Granola-style structured Enhanced Notes renderer with clickable `[MM:SS]`
/// timestamp pills, interactive action-item checkboxes, engine badge, and template switcher.
struct MeetingEnhancedNotesView: View {
    let meeting: MeetingEntry
    let templates: [MeetingTemplate]
    let currentTemplate: MeetingTemplate
    let isRegenerating: Bool
    let onSelectTemplate: (String) -> Void
    let onRegenerate: () -> Void
    let onManageTemplates: () -> Void
    let onToggleActionItem: (MeetingActionItem) -> Void
    let onSeekToTimestamp: (TimeInterval) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            toolbar

            if let enhanced = meeting.enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
               !enhanced.isEmpty {
                renderedMarkdown(enhanced)

                if !meeting.actionItems.isEmpty && !MeetingMarkdownExporter.containsChecklistItems(enhanced) {
                    actionItemsCard
                }
            } else {
                emptyState
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(templates) { template in
                    Button {
                        onSelectTemplate(template.id)
                    } label: {
                        Label(template.name, systemImage: template.id == currentTemplate.id ? "checkmark" : template.iconName)
                    }
                }
                Divider()
                Button {
                    onManageTemplates()
                } label: {
                    Label("Manage Templates…", systemImage: "slider.horizontal.3")
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: currentTemplate.iconName)
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(currentTemplate.name)
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(SettingsPalette.mutedCardBackground)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                onRegenerate()
            } label: {
                HStack(spacing: 5) {
                    if isRegenerating {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    Text(isRegenerating ? "Enhancing…" : "Enhance Notes")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(SettingsPalette.infoText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(SettingsPalette.accentFill)
                )
            }
            .buttonStyle(.plain)
            .disabled(isRegenerating)

            Spacer(minLength: 4)

            if let engine = meeting.enhancedNotesEngine, !engine.isEmpty {
                Label(engine, systemImage: "sparkles")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(SettingsPalette.mutedCardBackground)
                    )
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No enhanced notes generated yet")
                .font(.system(size: 15, weight: .semibold))
            Text("Resonant combines your rough notes with the full transcript to produce crisp, cited notes matching any template.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                onRegenerate()
            } label: {
                Label("Generate Enhanced Notes", systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRegenerating)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsPalette.mutedCardBackground)
        )
    }

    private var actionItemsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Action Items")
                .font(.system(size: 14, weight: .semibold))
                .padding(.top, 4)

            ForEach(meeting.actionItems) { item in
                actionItemRow(item: item)
            }
        }
    }

    private func renderedMarkdown(_ markdown: String) -> some View {
        let lines = markdown.components(separatedBy: .newlines)
        return VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                renderLine(rawLine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func renderLine(_ rawLine: String) -> some View {
        let leadingSpaces = rawLine.prefix(while: { $0 == " " }).count
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

        if trimmed.isEmpty {
            Spacer().frame(height: 2)
        } else if trimmed.hasPrefix("## ") {
            Text(String(trimmed.dropFirst(3)))
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.top, 10)
                .padding(.bottom, 2)
        } else if trimmed.hasPrefix("### ") {
            Text(String(trimmed.dropFirst(4)))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
        } else if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
            let isChecked = trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
            let body = String(trimmed.dropFirst(6))
            let matchingItem = matchingStoredActionItem(forLineBody: body, fallbackCompleted: isChecked)
            actionItemRow(item: matchingItem)
        } else if trimmed.hasPrefix("- ") {
            let body = String(trimmed.dropFirst(2))
            let isIndented = leadingSpaces >= 2
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(isIndented ? Color.secondary.opacity(0.45) : Color.primary.opacity(0.65))
                    .frame(width: isIndented ? 4 : 5, height: isIndented ? 4 : 5)
                    .padding(.top, 7)

                inlineFormattedLine(body, isSecondaryEvidence: isIndented)
            }
            .padding(.leading, isIndented ? 18 : 2)
        } else {
            inlineFormattedLine(trimmed, isSecondaryEvidence: false)
        }
    }

    private func inlineFormattedLine(_ text: String, isSecondaryEvidence: Bool) -> some View {
        let timestamps = MeetingEnhancedNotes.extractTimestampOffsets(from: text)
        let stripped = text
            .replacingOccurrences(of: #"\s*\[\d{1,2}:?\d{1,3}:\d{2}\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let attributed = try? AttributedString(markdown: stripped) {
                Text(attributed)
                    .font(.system(size: isSecondaryEvidence ? 13 : 13.5))
                    .foregroundStyle(isSecondaryEvidence ? .secondary : .primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(stripped)
                    .font(.system(size: isSecondaryEvidence ? 13 : 13.5))
                    .foregroundStyle(isSecondaryEvidence ? .secondary : .primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let firstOffset = timestamps.first {
                Button {
                    onSeekToTimestamp(firstOffset)
                } label: {
                    Text(MeetingEnhancedNotes.formatCitation(firstOffset))
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(SettingsPalette.infoText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(SettingsPalette.infoFill)
                        )
                }
                .buttonStyle(.plain)
                .help("Jump playback & transcript to \(MeetingEnhancedNotes.formatCitation(firstOffset))")
            }
        }
    }

    private func actionItemRow(item: MeetingActionItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Button {
                onToggleActionItem(item)
            } label: {
                Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(item.isCompleted ? SettingsPalette.semanticGreen : .secondary)
                    .padding(.top, 2)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.text)
                        .font(.system(size: 13.5))
                        .strikethrough(item.isCompleted, color: .secondary)
                        .foregroundStyle(item.isCompleted ? .secondary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if let offset = item.sourceTimestamp {
                        Button {
                            onSeekToTimestamp(offset)
                        } label: {
                            Text(MeetingEnhancedNotes.formatCitation(offset))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(SettingsPalette.infoText)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(SettingsPalette.infoFill)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if item.owner != nil || item.dueDate != nil {
                    Text([item.owner, item.dueDate].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    nonisolated static func resolveMatchingStoredActionItem(
        forLineBody body: String,
        fallbackCompleted: Bool,
        in storedItems: [MeetingActionItem]
    ) -> MeetingActionItem {
        let lineMetadata = MeetingsTabView.extractChecklistLineMetadata(body)
        let rawCleaned = lineMetadata.cleanedText
        let normalizedCleaned = lineMetadata.normalizedCleanedText
        let normalizedBody = MeetingsTabView.normalizedChecklistComparisonText(body)

        if !normalizedCleaned.isEmpty {
            let exactMatches = storedItems.filter { item in
                let candidate = MeetingsTabView.normalizedChecklistComparisonText(
                    MeetingsTabView.cleanedChecklistItemText(item.text)
                )
                return candidate == normalizedCleaned || candidate == normalizedBody
            }
            if exactMatches.count == 1, let singleMatch = exactMatches.first {
                return singleMatch
            }
            if exactMatches.count > 1,
               let bestMatch = exactMatches.max(by: { lhs, rhs in
                   let lhsScore = MeetingsTabView.checklistMetadataMatchScore(item: lhs, lineMetadata: lineMetadata)
                   let rhsScore = MeetingsTabView.checklistMetadataMatchScore(item: rhs, lineMetadata: lineMetadata)
                   if lhsScore != rhsScore {
                       return lhsScore < rhsScore
                   }
                   return lhs.isCompleted != fallbackCompleted && rhs.isCompleted == fallbackCompleted
               }),
               MeetingsTabView.checklistMetadataMatchScore(item: bestMatch, lineMetadata: lineMetadata) >= 0 {
                return bestMatch
            }
        }

        if !normalizedCleaned.isEmpty {
            let substringMatches = storedItems.filter { item in
                let candidate = MeetingsTabView.normalizedChecklistComparisonText(
                    MeetingsTabView.cleanedChecklistItemText(item.text)
                )
                guard !candidate.isEmpty else { return false }
                return normalizedCleaned.contains(candidate) || candidate.contains(normalizedCleaned)
            }
            if substringMatches.count == 1, let uniqueMatch = substringMatches.first {
                return uniqueMatch
            }
        }

        return MeetingActionItem(
            text: rawCleaned,
            owner: lineMetadata.rawMetadataSegments.first,
            dueDate: lineMetadata.rawMetadataSegments.dropFirst().first,
            isCompleted: fallbackCompleted,
            sourceTimestamp: lineMetadata.timestampOffsets.first
        )
    }

    private func matchingStoredActionItem(forLineBody body: String, fallbackCompleted: Bool) -> MeetingActionItem {
        Self.resolveMatchingStoredActionItem(
            forLineBody: body,
            fallbackCompleted: fallbackCompleted,
            in: meeting.actionItems
        )
    }
}
