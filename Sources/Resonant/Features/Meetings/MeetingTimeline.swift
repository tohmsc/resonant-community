import Foundation
import os

enum MeetingTimelineSection: String, CaseIterable, Identifiable {
    case now = "Now"
    case upcoming = "Upcoming"
    case recent = "Recent"
    case earlier = "Earlier"
    case recorded = "Recorded"

    var id: String { rawValue }
}

enum MeetingTimelineStatus: Equatable {
    case recording
    case now
    case upcoming
    case missed
    case uncaptured
    case ignored
    case recorded
}

struct MeetingTimelineItem: Identifiable, Equatable {
    let id: String
    let section: MeetingTimelineSection
    let status: MeetingTimelineStatus
    let sortDate: Date
    let meeting: MeetingEntry?
    let calendarEvent: MeetingCalendarEvent?
    let hasActiveRecording: Bool
    let isBoundToActiveRecording: Bool

    var displayTitle: String {
        meeting?.displayTitle ?? calendarEvent?.title ?? "Meeting"
    }

    var organizerName: String? {
        meeting?.organizerName?.trimmedNilIfEmpty ?? calendarEvent?.organizerName?.trimmedNilIfEmpty
    }

    var attendeeNames: [String] {
        if let meeting, !meeting.attendeeNames.isEmpty {
            return meeting.attendeeNames
        }
        return calendarEvent?.attendeeNames ?? []
    }

    var detectedAppName: String? {
        meeting?.detectedApp?.trimmedNilIfEmpty
    }

    var startedAt: Date {
        meeting?.startedAt ?? calendarEvent?.startDate ?? sortDate
    }

    var endedAt: Date? {
        meeting?.endedAt ?? calendarEvent?.endDate
    }

    var durationText: String {
        if let meeting {
            return meeting.hasMeaningfulDuration ? meeting.formattedDuration : ""
        }
        if let calendarEvent {
            return "\(calendarEvent.durationMinutes) min"
        }
        return ""
    }

    var calendarEventID: String? {
        meeting?.calendarEventID ?? calendarEvent?.id
    }

    var conferencingURL: String? {
        meeting?.conferencingURL?.trimmedNilIfEmpty ?? calendarEvent?.conferencingURL?.trimmedNilIfEmpty
    }

    var canStartRecording: Bool {
        calendarEvent != nil && meeting == nil && !hasActiveRecording && !isBoundToActiveRecording
    }

    var canRebindRecording: Bool {
        calendarEvent != nil && meeting == nil && hasActiveRecording && !isBoundToActiveRecording
    }

    var isMissedLike: Bool {
        status == .missed || status == .ignored || status == .uncaptured
    }

    var hasConferencingURL: Bool {
        conferencingURL != nil
    }
}

struct MeetingTimelineIndex: Equatable {
    private struct SearchEntry: Equatable {
        let title: String
        let appName: String?
        let organizerName: String?
        let attendees: [String]
    }

    static let empty = MeetingTimelineIndex(items: [])

    let items: [MeetingTimelineItem]
    let itemsByID: [String: MeetingTimelineItem]
    private let searchEntries: [SearchEntry]

    init(items: [MeetingTimelineItem]) {
        self.items = items
        var byID: [String: MeetingTimelineItem] = [:]
        byID.reserveCapacity(items.count)
        var entries: [SearchEntry] = []
        entries.reserveCapacity(items.count)
        for item in items {
            byID[item.id] = item
            entries.append(SearchEntry(
                title: item.displayTitle.lowercased(),
                appName: item.detectedAppName?.lowercased(),
                organizerName: item.organizerName?.lowercased(),
                attendees: item.attendeeNames.map { $0.lowercased() }
            ))
        }
        self.itemsByID = byID
        self.searchEntries = entries
    }

    func filteredItems(matching rawQuery: String, minimumLength: Int = 2) -> [MeetingTimelineItem] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= minimumLength else { return items }
        let normalized = query.lowercased()
        var results: [MeetingTimelineItem] = []
        results.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let entry = searchEntries[index]
            if entry.title.contains(normalized)
                || (entry.appName?.contains(normalized) == true)
                || (entry.organizerName?.contains(normalized) == true)
                || entry.attendees.contains(where: { $0.contains(normalized) }) {
                results.append(item)
            }
        }
        return results
    }
}

struct MeetingTimelineHistoryGroup: Equatable {
    let weekStart: Date
    let label: String
    let items: [MeetingTimelineItem]
}

struct MeetingTimelinePresentation: Equatable {
    static let empty = MeetingTimelinePresentation(
        filteredItems: [],
        todayHeroItems: [],
        historyItems: [],
        historyGroups: [],
        isSearchActive: false,
        hasMoreHistory: false
    )

    let filteredItems: [MeetingTimelineItem]
    let todayHeroItems: [MeetingTimelineItem]
    let historyItems: [MeetingTimelineItem]
    let historyGroups: [MeetingTimelineHistoryGroup]
    let isSearchActive: Bool
    let hasMoreHistory: Bool

    private static let weekLabelFormattersLock = OSAllocatedUnfairLock<(sameYear: DateFormatter, withYear: DateFormatter)>(
        uncheckedState: (
            sameYear: {
                let f = DateFormatter()
                f.setLocalizedDateFormatFromTemplate("MMM d")
                return f
            }(),
            withYear: {
                let f = DateFormatter()
                f.setLocalizedDateFormatFromTemplate("MMM d, yyyy")
                return f
            }()
        )
    )

    static func compute(
        from index: MeetingTimelineIndex,
        searchText: String,
        historyDisplayLimit: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> MeetingTimelinePresentation {
        let isSearchActive = searchText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
        let filtered = index.filteredItems(matching: searchText, minimumLength: 2)
        let startOfToday = calendar.startOfDay(for: now)

        let hero = filtered
            .filter { item in
                item.section == .now || calendar.isDate(item.sortDate, inSameDayAs: now)
            }
            .sorted { lhs, rhs in
                if lhs.status == .recording && rhs.status != .recording { return true }
                if rhs.status == .recording && lhs.status != .recording { return false }
                if lhs.section == .now && rhs.section != .now { return true }
                if rhs.section == .now && lhs.section != .now { return false }
                return lhs.sortDate < rhs.sortDate
            }

        let history = filtered
            .filter { item in
                item.section != .now && item.sortDate < startOfToday
            }
            .sorted { $0.sortDate > $1.sortDate }

        let groups = historyGroups(
            from: history,
            isSearchActive: isSearchActive,
            historyDisplayLimit: historyDisplayLimit,
            now: now,
            calendar: calendar
        )

        return MeetingTimelinePresentation(
            filteredItems: filtered,
            todayHeroItems: hero,
            historyItems: history,
            historyGroups: groups,
            isSearchActive: isSearchActive,
            hasMoreHistory: !isSearchActive && history.count > historyDisplayLimit
        )
    }

    static func historyGroups(
        from historyItems: [MeetingTimelineItem],
        isSearchActive: Bool,
        historyDisplayLimit: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingTimelineHistoryGroup] {
        let paginated: ArraySlice<MeetingTimelineItem> = isSearchActive
            ? historyItems[...]
            : historyItems.prefix(historyDisplayLimit)

        var order: [Date] = []
        var groups: [Date: [MeetingTimelineItem]] = [:]

        for item in paginated {
            let weekStart = calendar.dateInterval(of: .weekOfYear, for: item.sortDate)?.start
                ?? calendar.startOfDay(for: item.sortDate)
            if groups[weekStart] == nil {
                order.append(weekStart)
                groups[weekStart] = []
            }
            groups[weekStart]?.append(item)
        }

        return order.map { start in
            MeetingTimelineHistoryGroup(
                weekStart: start,
                label: historyWeekLabel(for: start, now: now, calendar: calendar),
                items: groups[start] ?? []
            )
        }
    }

    static func historyWeekLabel(
        for weekStart: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let nowWeekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start
            ?? calendar.startOfDay(for: now)

        if calendar.isDate(weekStart, inSameDayAs: nowWeekStart) { return "This Week" }
        if let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: nowWeekStart),
           calendar.isDate(weekStart, inSameDayAs: lastWeek) {
            return "Last Week"
        }

        let weekEnd = calendar.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
        let sameYear = calendar.component(.year, from: weekStart) == calendar.component(.year, from: now)
            && calendar.component(.year, from: weekEnd) == calendar.component(.year, from: now)

        return weekLabelFormattersLock.withLock { formatters in
            let formatter = sameYear ? formatters.sameYear : formatters.withYear
            return "\(formatter.string(from: weekStart)) – \(formatter.string(from: weekEnd))"
        }
    }
}

enum MeetingTimelineBuilder {
    static let recentWindow: TimeInterval = 24 * 60 * 60
    static let earlierWindow: TimeInterval = 14 * 24 * 60 * 60

    private struct FallbackMeetingKey: Hashable {
        let startedAt: Date
        let displayTitle: String
    }

    static func build(
        calendarEvents: [MeetingCalendarEvent],
        meetings: [MeetingEntry],
        activeSession: MeetingSessionInfo?,
        hiddenCalendarEventIDs: Set<String>,
        ignoredCalendarEventIDs: Set<String>,
        now: Date = Date()
    ) -> [MeetingTimelineItem] {
        let recordedMeetings = meetings.sorted { $0.startedAt > $1.startedAt }
        var meetingsByCalendarID: [String: [MeetingEntry]] = [:]
        var meetingsByFallbackKey: [FallbackMeetingKey: MeetingEntry] = [:]
        meetingsByFallbackKey.reserveCapacity(recordedMeetings.count)

        for meeting in recordedMeetings {
            if let calendarEventID = meeting.calendarEventID?.trimmedNilIfEmpty {
                meetingsByCalendarID[calendarEventID, default: []].append(meeting)
            }
            let fallbackKey = FallbackMeetingKey(startedAt: meeting.startedAt, displayTitle: meeting.displayTitle)
            if meetingsByFallbackKey[fallbackKey] == nil {
                meetingsByFallbackKey[fallbackKey] = meeting
            }
        }

        let activeCalendarEventID = activeSession?.captureContext?.calendarEventID?.trimmedNilIfEmpty
        let hasActiveRecording = activeSession != nil
        let recentCutoff = now.addingTimeInterval(-recentWindow)
        let earlierCutoff = now.addingTimeInterval(-earlierWindow)

        let visibleSortedEvents = calendarEvents
            .filter { !$0.isHidden(in: hiddenCalendarEventIDs) }
            .sorted(by: { $0.startDate < $1.startDate })
        let legacyRecurringByOccurrenceKey = Self.assignLegacyRecurringMeetings(
            visibleSortedEvents: visibleSortedEvents,
            meetingsByCalendarID: meetingsByCalendarID
        )

        var items: [MeetingTimelineItem] = []
        items.reserveCapacity(visibleSortedEvents.count + recordedMeetings.count)

        for event in visibleSortedEvents {
            let linkedMeeting = Self.linkedMeeting(
                for: event,
                meetingsByCalendarID: meetingsByCalendarID,
                legacyRecurringByOccurrenceKey: legacyRecurringByOccurrenceKey,
                meetingsByFallbackKey: meetingsByFallbackKey
            )

            if let linkedMeeting {
                if activeCalendarEventID == event.id {
                    items.append(MeetingTimelineItem(
                        id: "event:\(event.occurrenceKey)",
                        section: .now,
                        status: .recording,
                        sortDate: event.startDate,
                        meeting: linkedMeeting,
                        calendarEvent: event,
                        hasActiveRecording: hasActiveRecording,
                        isBoundToActiveRecording: true
                    ))
                }
                continue
            }

            let isBoundToActiveRecording = activeCalendarEventID == event.id
            let status: MeetingTimelineStatus
            let section: MeetingTimelineSection

            if isBoundToActiveRecording {
                status = .recording
                section = .now
            } else if now >= event.startDate && now <= event.endDate {
                status = .now
                section = .now
            } else if now < event.startDate {
                status = .upcoming
                section = .upcoming
            } else if event.endDate >= recentCutoff {
                status = ignoredCalendarEventIDs.contains(event.id) ? .ignored : .missed
                section = .recent
            } else if event.endDate >= earlierCutoff,
                      event.conferencingURL?.trimmedNilIfEmpty != nil {
                // Beyond the 24h "recent" window we only surface calls that had a
                // real conferencing URL — otherwise every social lunch shows up.
                if ignoredCalendarEventIDs.contains(event.id) { continue }
                status = .uncaptured
                section = .earlier
            } else {
                continue
            }

            items.append(MeetingTimelineItem(
                id: "event:\(event.occurrenceKey)",
                section: section,
                status: status,
                sortDate: event.startDate,
                meeting: nil,
                calendarEvent: event,
                hasActiveRecording: hasActiveRecording,
                isBoundToActiveRecording: isBoundToActiveRecording
            ))
        }

        for meeting in recordedMeetings where meeting.activeJSONLPath == nil {
            items.append(MeetingTimelineItem(
                id: "meeting:\(meeting.id.uuidString)",
                section: .recorded,
                status: .recorded,
                sortDate: meeting.startedAt,
                meeting: meeting,
                calendarEvent: nil,
                hasActiveRecording: hasActiveRecording,
                isBoundToActiveRecording: false
            ))
        }

        return items.sorted { lhs, rhs in
            if lhs.section != rhs.section {
                return sectionRank(lhs.section) < sectionRank(rhs.section)
            }
            switch lhs.section {
            case .now, .upcoming:
                return lhs.sortDate < rhs.sortDate
            case .recent, .earlier, .recorded:
                return lhs.sortDate > rhs.sortDate
            }
        }
    }

    private static func sectionRank(_ section: MeetingTimelineSection) -> Int {
        switch section {
        case .now: 0
        case .upcoming: 1
        case .recent: 2
        case .earlier: 3
        case .recorded: 4
        }
    }

    /// Tolerance for matching a recorded meeting to a recurring-event occurrence by start time.
    /// Wide enough to cover "started recording a few minutes late" but bounded on both sides
    /// so an adjacent recurring occurrence never steals a neighboring slot's recording.
    static let recurringOccurrenceMatchTolerance: TimeInterval = 60 * 60
    static let recurringOccurrenceEarlyStartTolerance: TimeInterval = 10 * 60
    static let recurringOccurrenceRescheduleTolerance: TimeInterval = 15 * 60

    static func existingLinkedMeeting(
        for event: MeetingCalendarEvent,
        in meetings: [MeetingEntry],
        calendarEvents: [MeetingCalendarEvent] = []
    ) -> MeetingEntry? {
        let sameSeries = meetings.filter {
            $0.activeJSONLPath == nil && $0.calendarEventID == event.id
        }
        guard event.isRecurring else {
            return sameSeries.first
        }
        if let scheduledMatch = exactScheduledMatch(for: event, in: sameSeries) {
            return scheduledMatch
        }

        var seriesEventsByKey: [String: MeetingCalendarEvent] = [event.occurrenceKey: event]
        for sibling in calendarEvents where sibling.isRecurring && sibling.id == event.id {
            seriesEventsByKey[sibling.occurrenceKey] = sibling
        }
        let sortedSeriesEvents = seriesEventsByKey.values.sorted { $0.startDate < $1.startDate }
        let assignments = assignLegacyRecurringMeetings(
            visibleSortedEvents: sortedSeriesEvents,
            meetingsByCalendarID: [event.id: sameSeries]
        )
        return assignments[event.occurrenceKey]
    }

    private static func linkedMeeting(
        for event: MeetingCalendarEvent,
        meetingsByCalendarID: [String: [MeetingEntry]],
        legacyRecurringByOccurrenceKey: [String: MeetingEntry],
        meetingsByFallbackKey: [FallbackMeetingKey: MeetingEntry]
    ) -> MeetingEntry? {
        let sameSeries = meetingsByCalendarID[event.id] ?? []
        if event.isRecurring {
            return exactScheduledMatch(for: event, in: sameSeries)
                ?? legacyRecurringByOccurrenceKey[event.occurrenceKey]
        }
        if let first = sameSeries.first {
            return first
        }
        return meetingsByFallbackKey[FallbackMeetingKey(startedAt: event.startDate, displayTitle: event.title)]
    }

    private static func exactScheduledMatch(
        for event: MeetingCalendarEvent,
        in sameSeries: [MeetingEntry]
    ) -> MeetingEntry? {
        sameSeries.first { meeting in
            guard let scheduledStartAt = meeting.scheduledStartAt else { return false }
            return abs(scheduledStartAt.timeIntervalSince(event.startDate)) <= 1
        }
    }

    private static func isLegacyOccurrenceMatch(
        _ candidate: MeetingEntry,
        for event: MeetingCalendarEvent
    ) -> Bool {
        guard candidate.scheduledStartAt == nil else { return false }

        let delta = candidate.startedAt.timeIntervalSince(event.startDate)
        guard delta >= -recurringOccurrenceEarlyStartTolerance,
              delta < recurringOccurrenceMatchTolerance
        else {
            return false
        }

        if event.endDate > event.startDate, candidate.startedAt >= event.endDate {
            return false
        }

        if let endedAt = candidate.endedAt, endedAt > candidate.startedAt, endedAt <= event.startDate {
            return false
        }

        return true
    }

    private static func isRescheduledOccurrenceMatch(
        _ candidate: MeetingEntry,
        for event: MeetingCalendarEvent
    ) -> Bool {
        guard let scheduledStartAt = candidate.scheduledStartAt else { return false }
        guard abs(scheduledStartAt.timeIntervalSince(event.startDate)) <= recurringOccurrenceRescheduleTolerance else {
            return false
        }

        if event.endDate > event.startDate, candidate.startedAt >= event.endDate {
            return false
        }

        if let endedAt = candidate.endedAt, endedAt > candidate.startedAt, endedAt <= event.startDate {
            return false
        }

        return true
    }

    private static func assignLegacyRecurringMeetings(
        visibleSortedEvents: [MeetingCalendarEvent],
        meetingsByCalendarID: [String: [MeetingEntry]]
    ) -> [String: MeetingEntry] {
        var recurringEventsByID: [String: [MeetingCalendarEvent]] = [:]
        for event in visibleSortedEvents where event.isRecurring {
            recurringEventsByID[event.id, default: []].append(event)
        }

        var legacyAssignmentsByOccurrenceKey: [String: MeetingEntry] = [:]
        for (seriesID, seriesEvents) in recurringEventsByID {
            let seriesMeetings = meetingsByCalendarID[seriesID] ?? []
            var exactMatchedMeetingIDs = Set<UUID>()
            var unmatchedEvents: [MeetingCalendarEvent] = []

            for event in seriesEvents {
                if let exactMatch = exactScheduledMatch(for: event, in: seriesMeetings) {
                    exactMatchedMeetingIDs.insert(exactMatch.id)
                } else {
                    unmatchedEvents.append(event)
                }
            }
            guard !unmatchedEvents.isEmpty else { continue }

            let fallbackCandidates = seriesMeetings.filter {
                !exactMatchedMeetingIDs.contains($0.id)
            }
            var bestScoreByOccurrenceKey: [String: TimeInterval] = [:]

            for meeting in fallbackCandidates {
                var bestMatch: (event: MeetingCalendarEvent, delta: TimeInterval)?
                for event in unmatchedEvents {
                    let delta: TimeInterval
                    if let scheduledStartAt = meeting.scheduledStartAt {
                        guard isRescheduledOccurrenceMatch(meeting, for: event) else { continue }
                        delta = abs(scheduledStartAt.timeIntervalSince(event.startDate))
                    } else {
                        guard isLegacyOccurrenceMatch(meeting, for: event) else { continue }
                        delta = abs(meeting.startedAt.timeIntervalSince(event.startDate))
                    }
                    if let current = bestMatch {
                        if delta < current.delta || (delta == current.delta && event.startDate < current.event.startDate) {
                            bestMatch = (event, delta)
                        }
                    } else {
                        bestMatch = (event, delta)
                    }
                }
                guard let chosen = bestMatch else { continue }
                if let existingDelta = bestScoreByOccurrenceKey[chosen.event.occurrenceKey] {
                    if chosen.delta < existingDelta {
                        bestScoreByOccurrenceKey[chosen.event.occurrenceKey] = chosen.delta
                        legacyAssignmentsByOccurrenceKey[chosen.event.occurrenceKey] = meeting
                    }
                } else {
                    bestScoreByOccurrenceKey[chosen.event.occurrenceKey] = chosen.delta
                    legacyAssignmentsByOccurrenceKey[chosen.event.occurrenceKey] = meeting
                }
            }
        }
        return legacyAssignmentsByOccurrenceKey
    }
}

enum HomeUpcomingMeetingsFilter {
    /// Returns calendar meetings happening now or still upcoming today,
    /// excluding hidden events and events that already have a completed recording.
    static func todayUpcoming(
        calendarEvents: [MeetingCalendarEvent],
        recordedMeetings: [MeetingEntry],
        activeSession: MeetingSessionInfo?,
        hiddenCalendarEventIDs: Set<String>,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingTimelineItem] {
        let timeline = MeetingTimelineBuilder.build(
            calendarEvents: calendarEvents,
            meetings: recordedMeetings.filter { !$0.isPrepEligible },
            activeSession: activeSession,
            hiddenCalendarEventIDs: hiddenCalendarEventIDs,
            ignoredCalendarEventIDs: [],
            now: now
        )

        return timeline.filter { item in
            guard item.calendarEvent != nil else { return false }
            switch item.section {
            case .now:
                return true
            case .upcoming:
                return calendar.isDate(item.startedAt, inSameDayAs: now)
                    && (item.endedAt.map { $0 > now } ?? true)
            case .recent, .earlier, .recorded:
                return false
            }
        }
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
