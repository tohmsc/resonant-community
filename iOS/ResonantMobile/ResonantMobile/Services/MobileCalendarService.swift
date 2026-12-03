import EventKit
import Foundation
import Observation

/// Lightweight upcoming calendar meeting snapshot for pre-filling Room Mode recordings.
struct UpcomingCalendarMeeting: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let startDate: Date
    let endDate: Date
    let organizerName: String?
    let attendeeNames: [String]
    let attendeeEmails: [String]
    let calendarName: String?

    var formattedTimeRange: String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return "\(formatter.string(from: startDate)) – \(formatter.string(from: endDate))"
    }
}

/// Optional EventKit reader to show upcoming meetings and auto-name recordings matching the current slot.
@MainActor
@Observable
final class MobileCalendarService {
    private(set) var authorizationStatus: EKAuthorizationStatus = EKEventStore.authorizationStatus(for: .event)
    private(set) var upcomingMeetings: [UpcomingCalendarMeeting] = []

    @ObservationIgnored private let eventStore = EKEventStore()

    var isAuthorized: Bool {
        authorizationStatus == .fullAccess
    }

    func refreshIfAuthorized() {
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
        guard isAuthorized else {
            upcomingMeetings = []
            return
        }
        loadUpcomingEvents()
    }

    func requestAccessAndLoad() async {
        do {
            let granted = try await eventStore.requestFullAccessToEvents()
            authorizationStatus = EKEventStore.authorizationStatus(for: .event)
            if granted {
                loadUpcomingEvents()
            }
        } catch {
            authorizationStatus = EKEventStore.authorizationStatus(for: .event)
        }
    }

    /// Returns the best calendar meeting matching `date` (active right now, starting within 15 min,
    /// or ended within the last 5 min), or `nil` if unauthorized or no slot matches.
    func matchingEvent(at date: Date = Date()) -> UpcomingCalendarMeeting? {
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
        guard isAuthorized else { return nil }
        let start = date.addingTimeInterval(-4 * 60 * 60)
        let end = date.addingTimeInterval(20 * 60)
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let candidates = eventStore.events(matching: predicate)
            .filter { !$0.isAllDay }
            .map(Self.snapshot(from:))
        return Self.selectMatchingEvent(from: candidates, at: date)
    }

    nonisolated static func selectMatchingEvent(
        from events: [UpcomingCalendarMeeting],
        at date: Date
    ) -> UpcomingCalendarMeeting? {
        let active = events
            .filter { $0.startDate <= date && $0.endDate >= date }
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate {
                    return lhs.startDate > rhs.startDate
                }
                return lhs.endDate < rhs.endDate
            }
        if let current = active.first {
            return current
        }

        let imminentCutoff = date.addingTimeInterval(15 * 60)
        let imminent = events
            .filter { $0.startDate > date && $0.startDate <= imminentCutoff }
            .sorted { $0.startDate < $1.startDate }
        if let upcoming = imminent.first {
            return upcoming
        }

        let graceCutoff = date.addingTimeInterval(-5 * 60)
        let recentlyEnded = events
            .filter { $0.endDate < date && $0.endDate >= graceCutoff }
            .sorted { $0.endDate > $1.endDate }
        return recentlyEnded.first
    }

    private func loadUpcomingEvents() {
        let now = Date()
        let start = now.addingTimeInterval(-15 * 60)
        let end = now.addingTimeInterval(24 * 60 * 60)
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = eventStore.events(matching: predicate)
            .filter { !$0.isAllDay }
            .sorted { $0.startDate < $1.startDate }

        upcomingMeetings = events.prefix(5).map(Self.snapshot(from:))
    }

    private static func snapshot(from event: EKEvent) -> UpcomingCalendarMeeting {
        let attendees = event.attendees ?? []
        let names = attendees.compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let emails = attendees.compactMap { participant -> String? in
            let raw = participant.url.absoluteString
            if raw.lowercased().hasPrefix("mailto:") {
                return String(raw.dropFirst("mailto:".count))
            }
            return nil
        }
        return UpcomingCalendarMeeting(
            id: event.eventIdentifier ?? UUID().uuidString,
            title: event.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? (event.title ?? "Meeting")
                : "Meeting",
            startDate: event.startDate,
            endDate: event.endDate,
            organizerName: event.organizer?.name,
            attendeeNames: names,
            attendeeEmails: emails,
            calendarName: event.calendar?.title
        )
    }
}
