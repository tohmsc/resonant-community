import Foundation
import SwiftData

/// Bridge handler for Insights statistics, 7-day trend, level progress, and top apps.
extension WebUIBridge {

    struct InsightsAppUsageDTO: Encodable, Equatable {
        let id: String
        let appName: String
        let bundleId: String
        let dictationCount: Int
        let wordCount: Int
        let durationSeconds: Double
        let shareOfSpeakingTime: Double
    }

    struct InsightsMeetingAppUsageDTO: Encodable, Equatable {
        let id: String
        let appName: String
        let meetingCount: Int
        let durationSeconds: Double
    }

    struct InsightsDailyActivityDTO: Encodable, Equatable {
        let day: String
        let label: String
        let speakingSeconds: Double
        let words: Int
        let dictations: Int
        let meetings: Int
    }

    struct InsightsSnapshotDTO: Encodable, Equatable {
        let range: String
        let totalDictations: Int
        let totalDictationWords: Int
        let totalDictationSeconds: Double
        let totalMemos: Int
        let totalMemoWords: Int
        let totalMemoSeconds: Double
        let totalTalkingSeconds: Double
        let totalCapturedWords: Int
        let totalMeetings: Int
        let totalMeetingWords: Int
        let totalMeetingSeconds: Double
        let averageWordsPerMinute: Int
        let estimatedMinutesSaved: Double
        let streakDays: Int
        let longestStreakDays: Int
        let currentLevelName: String
        let currentLevelNumber: Int
        let levelProgress: Double
        let wordsToNextLevel: Int?
        let nextLevelName: String?
        let topApps: [InsightsAppUsageDTO]
        let meetingApps: [InsightsMeetingAppUsageDTO]
        let dailyActivity: [InsightsDailyActivityDTO]
    }

    private struct InsightsParams: Decodable {
        var range: String?
    }

    func handleInsights(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        guard method == "insights.snapshot" else {
            throw BridgeError(errorDescription: "Unknown insights method \(method)")
        }

        let p = try BridgeParams.decode(InsightsParams.self, from: params)
        let range = p.range.flatMap(InsightsTimeRange.init(rawValue:)) ?? .allTime

        async let dictationsTask = appState.dataStore.fetchMappedInBackground(
            FetchDescriptor<DictationEntry>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        ) {
            InsightsMetricsSnapshot.DictationSample(
                appName: $0.appName,
                bundleId: $0.bundleId,
                wordCount: $0.wordCount,
                duration: $0.duration,
                date: $0.date
            )
        }

        async let memosTask = appState.dataStore.fetchMappedInBackground(
            FetchDescriptor<MemoEntry>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        ) { memo in
            let words = memo.text.split(whereSeparator: \.isWhitespace).count
            return InsightsMetricsSnapshot.MemoSample(
                wordCount: words,
                duration: memo.duration,
                date: memo.date
            )
        }

        async let meetingsTask = appState.dataStore.fetchMappedInBackground(
            FetchDescriptor<MeetingEntry>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        ) {
            InsightsMetricsSnapshot.MeetingSample(
                appName: $0.detectedApp,
                wordCount: $0.wordCount,
                durationSeconds: $0.durationSeconds,
                startedAt: $0.startedAt,
                isActive: $0.activeJSONLPath != nil
            )
        }

        let (dictations, memos, meetings) = await (dictationsTask, memosTask, meetingsTask)

        let snapshot = InsightsMetricsSnapshot.build(
            dictations: dictations,
            memos: memos,
            meetings: meetings,
            range: range,
            lifetimeTotalDictations: appState.statsTracker.totalDictations,
            lifetimeTotalWords: appState.statsTracker.totalWords,
            calendar: .current
        )

        let tracker = appState.statsTracker
        let currentLevel = tracker.currentLevel
        let currentIdx = LevelSystem.levels.firstIndex(where: { $0.name == currentLevel.name }) ?? 0

        return InsightsSnapshotDTO(
            range: snapshot.range.rawValue,
            totalDictations: snapshot.totalDictations,
            totalDictationWords: snapshot.totalDictationWords,
            totalDictationSeconds: snapshot.totalDictationSeconds,
            totalMemos: snapshot.totalMemos,
            totalMemoWords: snapshot.totalMemoWords,
            totalMemoSeconds: snapshot.totalMemoSeconds,
            totalTalkingSeconds: snapshot.totalTalkingSeconds,
            totalCapturedWords: snapshot.totalCapturedWords,
            totalMeetings: snapshot.totalMeetings,
            totalMeetingWords: snapshot.totalMeetingWords,
            totalMeetingSeconds: snapshot.totalMeetingSeconds,
            averageWordsPerMinute: snapshot.averageWordsPerMinute,
            estimatedMinutesSaved: snapshot.estimatedMinutesSaved,
            streakDays: tracker.streakDays,
            longestStreakDays: tracker.longestStreakDays,
            currentLevelName: currentLevel.name,
            currentLevelNumber: currentIdx + 1,
            levelProgress: tracker.levelProgress,
            wordsToNextLevel: tracker.wordsToNextLevel,
            nextLevelName: tracker.nextLevel?.name,
            topApps: snapshot.topApps.map {
                InsightsAppUsageDTO(
                    id: $0.id,
                    appName: $0.appName,
                    bundleId: $0.bundleId,
                    dictationCount: $0.dictationCount,
                    wordCount: $0.wordCount,
                    durationSeconds: $0.durationSeconds,
                    shareOfSpeakingTime: $0.shareOfSpeakingTime
                )
            },
            meetingApps: snapshot.meetingApps.map {
                InsightsMeetingAppUsageDTO(
                    id: $0.id,
                    appName: $0.appName,
                    meetingCount: $0.meetingCount,
                    durationSeconds: $0.durationSeconds
                )
            },
            dailyActivity: snapshot.dailyActivity.map {
                InsightsDailyActivityDTO(
                    day: Self.iso.string(from: $0.day),
                    label: $0.label,
                    speakingSeconds: $0.speakingSeconds,
                    words: $0.words,
                    dictations: $0.dictations,
                    meetings: $0.meetings
                )
            }
        )
    }
}
