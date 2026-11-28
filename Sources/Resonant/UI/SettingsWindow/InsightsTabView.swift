import AppKit
import SwiftData
import SwiftUI

enum InsightsTimeRange: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case last7Days = "7D"
    case last30Days = "30D"
    case allTime = "All"

    var id: String { rawValue }

    func startDate(relativeTo now: Date, calendar: Calendar) -> Date? {
        let startOfToday = calendar.startOfDay(for: now)
        switch self {
        case .today:
            return startOfToday
        case .last7Days:
            return calendar.date(byAdding: .day, value: -6, to: startOfToday)
        case .last30Days:
            return calendar.date(byAdding: .day, value: -29, to: startOfToday)
        case .allTime:
            return nil
        }
    }
}

struct InsightsMetricsSnapshot: Equatable, Sendable {
    struct AppUsage: Identifiable, Equatable, Sendable {
        let id: String
        let appName: String
        let bundleId: String
        let dictationCount: Int
        let wordCount: Int
        let durationSeconds: TimeInterval
        let shareOfSpeakingTime: Double
    }

    struct MeetingAppUsage: Identifiable, Equatable, Sendable {
        let id: String
        let appName: String
        let meetingCount: Int
        let durationSeconds: TimeInterval
    }

    struct DailyActivity: Identifiable, Equatable, Sendable {
        let id: Date
        let day: Date
        let label: String
        let speakingSeconds: TimeInterval
        let words: Int
        let dictations: Int
        let meetings: Int
    }

    struct DictationSample: Sendable {
        let appName: String
        let bundleId: String
        let wordCount: Int
        let duration: TimeInterval
        let date: Date
    }

    struct MemoSample: Sendable {
        let wordCount: Int
        let duration: TimeInterval
        let date: Date
    }

    struct MeetingSample: Sendable {
        let appName: String?
        let wordCount: Int
        let durationSeconds: Double
        let startedAt: Date
        let isActive: Bool
    }

    let range: InsightsTimeRange
    let totalDictations: Int
    let totalDictationWords: Int
    let totalDictationSeconds: TimeInterval
    let totalMemos: Int
    let totalMemoWords: Int
    let totalMemoSeconds: TimeInterval
    let totalMeetings: Int
    let totalMeetingWords: Int
    let totalMeetingSeconds: TimeInterval
    let averageWordsPerMinute: Int
    let estimatedMinutesSaved: Double
    let topApps: [AppUsage]
    let meetingApps: [MeetingAppUsage]
    let dailyActivity: [DailyActivity]

    var totalTalkingSeconds: TimeInterval {
        totalDictationSeconds + totalMemoSeconds
    }

    var totalCapturedWords: Int {
        totalDictationWords + totalMemoWords + totalMeetingWords
    }

    var averageMeetingDurationSeconds: TimeInterval {
        guard totalMeetings > 0 else { return 0 }
        return totalMeetingSeconds / Double(totalMeetings)
    }

    static let empty = InsightsMetricsSnapshot(
        range: .allTime,
        totalDictations: 0,
        totalDictationWords: 0,
        totalDictationSeconds: 0,
        totalMemos: 0,
        totalMemoWords: 0,
        totalMemoSeconds: 0,
        totalMeetings: 0,
        totalMeetingWords: 0,
        totalMeetingSeconds: 0,
        averageWordsPerMinute: 0,
        estimatedMinutesSaved: 0,
        topApps: [],
        meetingApps: [],
        dailyActivity: []
    )

    static func build(
        dictations: [DictationSample],
        memos: [MemoSample],
        meetings: [MeetingSample],
        range: InsightsTimeRange,
        lifetimeTotalDictations: Int = 0,
        lifetimeTotalWords: Int = 0,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> InsightsMetricsSnapshot {
        let cutoff = range.startDate(relativeTo: now, calendar: calendar)

        let filteredDictations = dictations.filter { sample in
            guard let cutoff else { return true }
            return sample.date >= cutoff
        }
        let filteredMemos = memos.filter { sample in
            guard let cutoff else { return true }
            return sample.date >= cutoff
        }
        let completedMeetings = meetings.filter { sample in
            guard !sample.isActive else { return false }
            guard let cutoff else { return true }
            return sample.startedAt >= cutoff
        }

        let storedDictationCount = filteredDictations.count
        let storedDictationWords = filteredDictations.reduce(0) { $0 + max(0, $1.wordCount) }
        let totalDictationSeconds = filteredDictations.reduce(0.0) { $0 + max(0, $1.duration) }

        let totalDictations = range == .allTime
            ? max(storedDictationCount, lifetimeTotalDictations)
            : storedDictationCount
        let totalDictationWords = range == .allTime
            ? max(storedDictationWords, lifetimeTotalWords)
            : storedDictationWords

        let totalMemos = filteredMemos.count
        let totalMemoWords = filteredMemos.reduce(0) { $0 + max(0, $1.wordCount) }
        let totalMemoSeconds = filteredMemos.reduce(0.0) { $0 + max(0, $1.duration) }

        let totalMeetings = completedMeetings.count
        let totalMeetingWords = completedMeetings.reduce(0) { $0 + max(0, $1.wordCount) }
        let totalMeetingSeconds = completedMeetings.reduce(0.0) { $0 + max(0, $1.durationSeconds) }

        let speakingSeconds = totalDictationSeconds + totalMemoSeconds
        let spokenWords = storedDictationWords + totalMemoWords
        let averageWPM: Int
        if speakingSeconds > 0, spokenWords > 0 {
            averageWPM = Int(round((Double(spokenWords) / speakingSeconds) * 60.0))
        } else {
            averageWPM = 0
        }

        // Standard 40 WPM typing baseline vs time spent speaking.
        let typingMinutes = Double(totalDictationWords + totalMemoWords) / 40.0
        let speakingMinutes = speakingSeconds / 60.0
        let estimatedMinutesSaved = max(0, typingMinutes - speakingMinutes)

        // Per-app breakdown for dictations.
        struct MutableAppBucket {
            var appName: String
            var bundleId: String
            var count: Int
            var words: Int
            var duration: TimeInterval
        }
        var appBuckets: [String: MutableAppBucket] = [:]
        for entry in filteredDictations {
            let trimmedName = entry.appName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedBundle = entry.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = trimmedName.isEmpty ? "Unknown App" : trimmedName
            let key = trimmedBundle.isEmpty ? resolvedName.lowercased() : trimmedBundle.lowercased()

            var bucket = appBuckets[key] ?? MutableAppBucket(
                appName: resolvedName,
                bundleId: trimmedBundle,
                count: 0,
                words: 0,
                duration: 0
            )
            if bucket.appName == "Unknown App", resolvedName != "Unknown App" {
                bucket.appName = resolvedName
            }
            bucket.count += 1
            bucket.words += max(0, entry.wordCount)
            bucket.duration += max(0, entry.duration)
            appBuckets[key] = bucket
        }

        let totalTrackedAppDuration = appBuckets.values.reduce(0.0) { $0 + $1.duration }
        let totalTrackedAppCount = max(1, filteredDictations.count)
        let topApps: [AppUsage] = appBuckets.map { key, bucket in
            let share: Double
            if totalTrackedAppDuration > 0 {
                share = bucket.duration / totalTrackedAppDuration
            } else {
                share = Double(bucket.count) / Double(totalTrackedAppCount)
            }
            return AppUsage(
                id: key,
                appName: bucket.appName,
                bundleId: bucket.bundleId,
                dictationCount: bucket.count,
                wordCount: bucket.words,
                durationSeconds: bucket.duration,
                shareOfSpeakingTime: min(max(share, 0), 1)
            )
        }
        .sorted { lhs, rhs in
            if lhs.durationSeconds != rhs.durationSeconds {
                return lhs.durationSeconds > rhs.durationSeconds
            }
            if lhs.dictationCount != rhs.dictationCount {
                return lhs.dictationCount > rhs.dictationCount
            }
            return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
        }

        // Meeting app breakdown.
        struct MutableMeetingBucket {
            var appName: String
            var count: Int
            var duration: TimeInterval
        }
        var meetingBuckets: [String: MutableMeetingBucket] = [:]
        for meeting in completedMeetings {
            let trimmed = meeting.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let resolvedName = trimmed.isEmpty ? "In-person / Other" : trimmed
            let key = resolvedName.lowercased()
            var bucket = meetingBuckets[key] ?? MutableMeetingBucket(appName: resolvedName, count: 0, duration: 0)
            bucket.count += 1
            bucket.duration += max(0, meeting.durationSeconds)
            meetingBuckets[key] = bucket
        }
        let meetingApps: [MeetingAppUsage] = meetingBuckets.map { key, bucket in
            MeetingAppUsage(
                id: key,
                appName: bucket.appName,
                meetingCount: bucket.count,
                durationSeconds: bucket.duration
            )
        }
        .sorted { lhs, rhs in
            if lhs.durationSeconds != rhs.durationSeconds {
                return lhs.durationSeconds > rhs.durationSeconds
            }
            if lhs.meetingCount != rhs.meetingCount {
                return lhs.meetingCount > rhs.meetingCount
            }
            return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
        }

        // Last 7 days daily talking activity (always shows the trailing 7 days for trend context).
        let startOfToday = calendar.startOfDay(for: now)
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = calendar
        dayFormatter.dateFormat = "EEE"

        var dailyPoints: [DailyActivity] = []
        dailyPoints.reserveCapacity(7)
        for dayOffset in stride(from: -6, through: 0, by: 1) {
            guard let dayStart = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }

            let dayDictations = dictations.filter { $0.date >= dayStart && $0.date < dayEnd }
            let dayMemos = memos.filter { $0.date >= dayStart && $0.date < dayEnd }
            let dayMeetings = meetings.filter { !$0.isActive && $0.startedAt >= dayStart && $0.startedAt < dayEnd }

            let daySpeakingSeconds =
                dayDictations.reduce(0.0) { $0 + max(0, $1.duration) }
                + dayMemos.reduce(0.0) { $0 + max(0, $1.duration) }
            let dayWords =
                dayDictations.reduce(0) { $0 + max(0, $1.wordCount) }
                + dayMemos.reduce(0) { $0 + max(0, $1.wordCount) }

            dailyPoints.append(DailyActivity(
                id: dayStart,
                day: dayStart,
                label: dayFormatter.string(from: dayStart),
                speakingSeconds: daySpeakingSeconds,
                words: dayWords,
                dictations: dayDictations.count,
                meetings: dayMeetings.count
            ))
        }

        return InsightsMetricsSnapshot(
            range: range,
            totalDictations: totalDictations,
            totalDictationWords: totalDictationWords,
            totalDictationSeconds: totalDictationSeconds,
            totalMemos: totalMemos,
            totalMemoWords: totalMemoWords,
            totalMemoSeconds: totalMemoSeconds,
            totalMeetings: totalMeetings,
            totalMeetingWords: totalMeetingWords,
            totalMeetingSeconds: totalMeetingSeconds,
            averageWordsPerMinute: averageWPM,
            estimatedMinutesSaved: estimatedMinutesSaved,
            topApps: topApps,
            meetingApps: meetingApps,
            dailyActivity: dailyPoints
        )
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        if totalSeconds == 0 { return "0m" }
        if totalSeconds < 60 { return "\(totalSeconds)s" }
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remSeconds = totalSeconds % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return remSeconds > 0 && minutes < 10 ? "\(minutes)m \(remSeconds)s" : "\(minutes)m"
    }
}

struct InsightsTabView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.calendar) private var calendar

    @State private var selectedRange: InsightsTimeRange = .allTime
    @State private var snapshot: InsightsMetricsSnapshot = .empty
    @State private var showAllApps = false

    private var visibleApps: [InsightsMetricsSnapshot.AppUsage] {
        showAllApps ? snapshot.topApps : Array(snapshot.topApps.prefix(8))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                SettingsPageHeader(
                    title: "Insights",
                    subtitle: "Total dictations, time spent talking by app, and recorded meetings."
                ) {
                    Picker("Range", selection: $selectedRange) {
                        ForEach(InsightsTimeRange.allCases) { range in
                            Text(range.rawValue).tag(range)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }

                summaryGrid

                weeklyActivityCard

                appsBreakdownCard

                meetingsBreakdownCard
            }
            .frame(maxWidth: SettingsLayout.pageWidth, alignment: .leading)
            .padding(.horizontal, SettingsLayout.pageHorizontalPadding)
            .padding(.vertical, SettingsLayout.pageVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollContentBackground(.hidden)
        .background(SettingsPalette.warmBackdrop)
        .task(id: reloadTriggerKey) {
            reloadMetrics()
        }
    }

    private var reloadTriggerKey: String {
        "\(selectedRange.rawValue)-\(appState.feedManager.version)-\(appState.meetingDataVersion)"
    }

    private func reloadMetrics() {
        let dictations = appState.dataStore.fetch(
            FetchDescriptor<DictationEntry>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        ).map {
            InsightsMetricsSnapshot.DictationSample(
                appName: $0.appName,
                bundleId: $0.bundleId,
                wordCount: $0.wordCount,
                duration: $0.duration,
                date: $0.date
            )
        }

        let memos = appState.dataStore.fetch(
            FetchDescriptor<MemoEntry>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        ).map { memo in
            let words = memo.text.split(whereSeparator: \.isWhitespace).count
            return InsightsMetricsSnapshot.MemoSample(
                wordCount: words,
                duration: memo.duration,
                date: memo.date
            )
        }

        let meetings = appState.dataStore.fetch(
            FetchDescriptor<MeetingEntry>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        ).map {
            InsightsMetricsSnapshot.MeetingSample(
                appName: $0.detectedApp,
                wordCount: $0.wordCount,
                durationSeconds: $0.durationSeconds,
                startedAt: $0.startedAt,
                isActive: $0.activeJSONLPath != nil
            )
        }

        snapshot = InsightsMetricsSnapshot.build(
            dictations: dictations,
            memos: memos,
            meetings: meetings,
            range: selectedRange,
            lifetimeTotalDictations: appState.statsTracker.totalDictations,
            lifetimeTotalWords: appState.statsTracker.totalWords,
            calendar: calendar
        )
    }

    // MARK: - KPI Grid

    private var summaryGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
        ]

        return LazyVGrid(columns: columns, spacing: 12) {
            InsightsMetricCard(
                title: "Total Dictations",
                value: snapshot.totalDictations.formatted(),
                detail: snapshot.averageWordsPerMinute > 0
                    ? "\(snapshot.totalDictationWords.formatted()) words · \(snapshot.averageWordsPerMinute) WPM"
                    : "\(snapshot.totalDictationWords.formatted()) words",
                systemImage: "waveform",
                tint: SettingsPalette.semanticBlue
            )

            InsightsMetricCard(
                title: "Time Talking",
                value: InsightsMetricsSnapshot.formatDuration(snapshot.totalTalkingSeconds),
                detail: snapshot.estimatedMinutesSaved >= 1
                    ? "~\(InsightsMetricsSnapshot.formatDuration(snapshot.estimatedMinutesSaved * 60)) saved vs typing"
                    : "Dictations & voice memos",
                systemImage: "clock.fill",
                tint: SettingsPalette.semanticGreen
            )

            InsightsMetricCard(
                title: "Meetings",
                value: snapshot.totalMeetings.formatted(),
                detail: snapshot.totalMeetings > 0
                    ? "\(InsightsMetricsSnapshot.formatDuration(snapshot.totalMeetingSeconds)) recorded · \(snapshot.totalMeetingWords.formatted()) words"
                    : "No meetings recorded yet",
                systemImage: "video.fill",
                tint: SettingsPalette.semanticAmber
            )

            InsightsMetricCard(
                title: "Voice Memos",
                value: snapshot.totalMemos.formatted(),
                detail: appState.statsTracker.streakDays > 0
                    ? "\(InsightsMetricsSnapshot.formatDuration(snapshot.totalMemoSeconds)) · \(appState.statsTracker.streakDays)-day streak"
                    : "\(InsightsMetricsSnapshot.formatDuration(snapshot.totalMemoSeconds)) captured",
                systemImage: "mic.fill",
                tint: SettingsPalette.semanticRed
            )
        }
    }

    // MARK: - Last 7 Days Activity

    private var weeklyActivityCard: some View {
        SettingsCardSection("Speaking Activity (Last 7 Days)") {
            SettingsSectionBody {
                let maxSeconds = max(snapshot.dailyActivity.map(\.speakingSeconds).max() ?? 0, 1)
                let hasAnyActivity = snapshot.dailyActivity.contains { $0.speakingSeconds > 0 || $0.dictations > 0 }

                if hasAnyActivity {
                    HStack(alignment: .bottom, spacing: 10) {
                        ForEach(snapshot.dailyActivity) { point in
                            let ratio = point.speakingSeconds > 0
                                ? max(0.08, point.speakingSeconds / maxSeconds)
                                : 0.03
                            let isToday = calendar.isDateInToday(point.day)

                            VStack(spacing: 6) {
                                Text(point.speakingSeconds > 0 ? InsightsMetricsSnapshot.formatDuration(point.speakingSeconds) : "")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .frame(height: 14)

                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isToday ? SettingsPalette.semanticBlue : SettingsPalette.accentFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .stroke(isToday ? SettingsPalette.semanticBlue : SettingsPalette.accentBorder, lineWidth: 0.5)
                                    )
                                    .frame(height: max(6, CGFloat(ratio) * 96))
                                    .frame(height: 96, alignment: .bottom)

                                Text(point.label)
                                    .font(.system(size: 11, weight: isToday ? .semibold : .regular))
                                    .foregroundStyle(isToday ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .help("\(point.label): \(InsightsMetricsSnapshot.formatDuration(point.speakingSeconds)) · \(point.dictations) dictations · \(point.words.formatted()) words")
                        }
                    }
                } else {
                    Text("Start dictating in any app to see your daily speaking time.")
                        .font(SettingsTypography.body)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Time Talking by App

    private var appsBreakdownCard: some View {
        SettingsCardSection(
            "Time Talking by App",
            footer: "Shows where you spend the most time talking across macOS apps."
        ) {
            if snapshot.topApps.isEmpty {
                SettingsSectionBody {
                    Text("No app dictation data for this time range yet.")
                        .font(SettingsTypography.body)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(Array(visibleApps.enumerated()), id: \.element.id) { index, app in
                    if index > 0 {
                        SettingsRowDivider()
                    }
                    InsightsAppUsageRow(app: app)
                }

                if snapshot.topApps.count > 8 {
                    SettingsRowDivider()
                    SettingsSectionBody {
                        Button(showAllApps ? "Show fewer apps" : "Show all \(snapshot.topApps.count) apps") {
                            showAllApps.toggle()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12, weight: .medium))
                    }
                }
            }
        }
    }

    // MARK: - Meetings Breakdown

    private var meetingsBreakdownCard: some View {
        SettingsCardSection(
            "Meetings",
            headerAccessory: {
                Button("Open Meetings") {
                    appState.isShowingSettings = false
                    appState.selectedSettingsTab = .meetings
                }
                .buttonStyle(.link)
                .font(.system(size: 12, weight: .medium))
            }
        ) {
            if snapshot.totalMeetings == 0 {
                SettingsSectionBody {
                    Text("No recorded meetings in this time range.")
                        .font(SettingsTypography.body)
                        .foregroundStyle(.secondary)
                }
            } else {
                SettingsValueRow("Total recorded time") {
                    Text(InsightsMetricsSnapshot.formatDuration(snapshot.totalMeetingSeconds))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                SettingsRowDivider()
                SettingsValueRow("Average meeting length") {
                    Text(InsightsMetricsSnapshot.formatDuration(snapshot.averageMeetingDurationSeconds))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                SettingsRowDivider()
                SettingsValueRow("Transcript words captured") {
                    Text(snapshot.totalMeetingWords.formatted())
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                if !snapshot.meetingApps.isEmpty {
                    SettingsRowDivider()
                    ForEach(Array(snapshot.meetingApps.prefix(5).enumerated()), id: \.element.id) { index, app in
                        if index > 0 {
                            SettingsRowDivider()
                        }
                        SettingsValueRow(app.appName) {
                            Text("\(app.meetingCount) · \(InsightsMetricsSnapshot.formatDuration(app.durationSeconds))")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
    }
}

private struct InsightsMetricCard: View {
    let title: String
    let value: String
    let detail: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
                .monospacedDigit()

            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
                .fill(SettingsPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsLayout.cardRadius, style: .continuous)
                .stroke(SettingsPalette.border, lineWidth: 0.5)
        )
        .resonantShadow(.resting)
    }
}

private struct InsightsAppUsageRow: View {
    let app: InsightsMetricsSnapshot.AppUsage

    private var appIcon: NSImage? {
        guard !app.bundleId.isEmpty,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleId) else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: appURL.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 24, height: 24)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(SettingsPalette.mutedCardBackground)
                        Image(systemName: "app.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 24, height: 24)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(app.appName)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text("\(app.dictationCount.formatted()) \(app.dictationCount == 1 ? "dictation" : "dictations") · \(app.wordCount.formatted()) words")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(InsightsMetricsSnapshot.formatDuration(app.durationSeconds))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .monospacedDigit()

                    Text("\(Int((app.shareOfSpeakingTime * 100).rounded()))%")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(SettingsPalette.mutedCardBackground)
                    Capsule()
                        .fill(SettingsPalette.semanticBlue.opacity(0.75))
                        .frame(width: max(6, proxy.size.width * CGFloat(app.shareOfSpeakingTime)))
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
        .padding(.vertical, 12)
    }
}
