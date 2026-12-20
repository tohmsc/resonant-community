import Foundation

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

        struct MutableDayBucket {
            let dayStart: Date
            let dayEnd: Date
            let label: String
            var speakingSeconds: TimeInterval = 0
            var words: Int = 0
            var dictations: Int = 0
            var meetings: Int = 0
        }

        var dailyBuckets: [MutableDayBucket] = []
        dailyBuckets.reserveCapacity(7)
        for dayOffset in stride(from: -6, through: 0, by: 1) {
            guard let dayStart = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }
            dailyBuckets.append(MutableDayBucket(
                dayStart: dayStart,
                dayEnd: dayEnd,
                label: Self.dayLabel(for: dayStart, calendar: calendar)
            ))
        }

        if let windowStart = dailyBuckets.first?.dayStart,
           let windowEnd = dailyBuckets.last?.dayEnd {
            func bucketIndex(for date: Date) -> Int? {
                guard date >= windowStart, date < windowEnd else { return nil }
                for index in dailyBuckets.indices {
                    if date >= dailyBuckets[index].dayStart && date < dailyBuckets[index].dayEnd {
                        return index
                    }
                }
                return nil
            }

            for entry in dictations {
                guard let idx = bucketIndex(for: entry.date) else { continue }
                dailyBuckets[idx].speakingSeconds += max(0, entry.duration)
                dailyBuckets[idx].words += max(0, entry.wordCount)
                dailyBuckets[idx].dictations += 1
            }
            for entry in memos {
                guard let idx = bucketIndex(for: entry.date) else { continue }
                dailyBuckets[idx].speakingSeconds += max(0, entry.duration)
                dailyBuckets[idx].words += max(0, entry.wordCount)
            }
            for entry in meetings where !entry.isActive {
                guard let idx = bucketIndex(for: entry.startedAt) else { continue }
                dailyBuckets[idx].meetings += 1
            }
        }

        let dailyPoints: [DailyActivity] = dailyBuckets.map { bucket in
            DailyActivity(
                id: bucket.dayStart,
                day: bucket.dayStart,
                label: bucket.label,
                speakingSeconds: bucket.speakingSeconds,
                words: bucket.words,
                dictations: bucket.dictations,
                meetings: bucket.meetings
            )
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

    private static let dayFormatterLock = NSLock()
    private nonisolated(unsafe) static var cachedDayFormatters: [String: DateFormatter] = [:]

    private static func dayLabel(for date: Date, calendar: Calendar) -> String {
        let key = "\(calendar.identifier)|\(calendar.timeZone.identifier)|\(calendar.locale?.identifier ?? "")"
        return dayFormatterLock.withLock {
            let formatter: DateFormatter
            if let existing = cachedDayFormatters[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.calendar = calendar
                created.dateFormat = "EEE"
                if cachedDayFormatters.count >= 8 {
                    cachedDayFormatters.removeAll()
                }
                cachedDayFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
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
