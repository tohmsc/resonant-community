import Foundation
import XCTest
@testable import Resonant

final class InsightsMetricsSnapshotTests: XCTestCase {

    func testBuildAggregatesDictationsAppSpeakingTimeMemosAndMeetings() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let dictations = [
            InsightsMetricsSnapshot.DictationSample(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                wordCount: 120,
                duration: 45,
                date: now.addingTimeInterval(-300)
            ),
            InsightsMetricsSnapshot.DictationSample(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                wordCount: 80,
                duration: 35,
                date: now.addingTimeInterval(-600)
            ),
            InsightsMetricsSnapshot.DictationSample(
                appName: "Cursor",
                bundleId: "com.todesktop.230313mzl4w4u92",
                wordCount: 50,
                duration: 20,
                date: now.addingTimeInterval(-900)
            ),
            InsightsMetricsSnapshot.DictationSample(
                appName: "Mail",
                bundleId: "com.apple.mail",
                wordCount: 200,
                duration: 90,
                date: now.addingTimeInterval(-10 * 86_400)
            ),
        ]

        let memos = [
            InsightsMetricsSnapshot.MemoSample(wordCount: 60, duration: 30, date: now.addingTimeInterval(-400)),
        ]

        let meetings = [
            InsightsMetricsSnapshot.MeetingSample(
                appName: "Google Meet",
                wordCount: 1500,
                durationSeconds: 1800,
                startedAt: now.addingTimeInterval(-3600),
                isActive: false
            ),
            InsightsMetricsSnapshot.MeetingSample(
                appName: "Zoom",
                wordCount: 200,
                durationSeconds: 300,
                startedAt: now.addingTimeInterval(-120),
                isActive: true
            ),
        ]

        let todaySnapshot = InsightsMetricsSnapshot.build(
            dictations: dictations,
            memos: memos,
            meetings: meetings,
            range: .today,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(todaySnapshot.totalDictations, 3)
        XCTAssertEqual(todaySnapshot.totalDictationWords, 250)
        XCTAssertEqual(todaySnapshot.totalDictationSeconds, 100, accuracy: 0.001)
        XCTAssertEqual(todaySnapshot.totalMemos, 1)
        XCTAssertEqual(todaySnapshot.totalTalkingSeconds, 130, accuracy: 0.001)
        // Active in-flight meeting is excluded.
        XCTAssertEqual(todaySnapshot.totalMeetings, 1)
        XCTAssertEqual(todaySnapshot.totalMeetingSeconds, 1800, accuracy: 0.001)
        XCTAssertEqual(todaySnapshot.meetingApps.first?.appName, "Google Meet")

        // Slack (80s) leads Cursor (20s) by 80% vs 20%.
        XCTAssertEqual(todaySnapshot.topApps.count, 2)
        XCTAssertEqual(todaySnapshot.topApps[0].appName, "Slack")
        XCTAssertEqual(todaySnapshot.topApps[0].dictationCount, 2)
        XCTAssertEqual(todaySnapshot.topApps[0].durationSeconds, 80, accuracy: 0.001)
        XCTAssertEqual(todaySnapshot.topApps[0].shareOfSpeakingTime, 0.8, accuracy: 0.001)
        XCTAssertEqual(todaySnapshot.topApps[1].appName, "Cursor")
        XCTAssertEqual(todaySnapshot.topApps[1].shareOfSpeakingTime, 0.2, accuracy: 0.001)
        XCTAssertEqual(todaySnapshot.dailyActivity.count, 7)

        let allTimeSnapshot = InsightsMetricsSnapshot.build(
            dictations: dictations,
            memos: memos,
            meetings: meetings,
            range: .allTime,
            lifetimeTotalDictations: 10,
            lifetimeTotalWords: 1_000,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(allTimeSnapshot.totalDictations, 10)
        XCTAssertEqual(allTimeSnapshot.totalDictationWords, 1_000)
        XCTAssertEqual(allTimeSnapshot.topApps.first?.appName, "Mail")
    }
}
