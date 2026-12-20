import AppKit
import EventKit
import Foundation

/// Settings › Meetings › Calendar: connect, and see which accounts Resonant
/// reads. Google, Exchange and iCloud calendars come in through macOS
/// Calendar (System Settings › Internet Accounts), so they all show here.
extension WebUIBridge {

    struct CalendarAccount: Encodable, Equatable {
        let title: String
        /// google | icloud | exchange | local | other
        let kind: String
        let calendars: Int
    }

    struct CalendarState: Encodable, Equatable {
        /// authorized | notDetermined | denied
        let status: String
        let accounts: [CalendarAccount]
        /// Meetings found today, so you can tell it's really reading them.
        let eventsToday: Int
    }

    func calendarState() async throws -> CalendarState {
        let appState = try requireAppState()
        let source = appState.calendarHintSource
        let status: String
        switch source.authorizationStatus {
        case .authorized: status = "authorized"
        case .notDetermined: status = "notDetermined"
        case .denied: status = "denied"
        }
        guard status == "authorized" else { return CalendarState(status: status, accounts: [], eventsToday: 0) }
        let accounts = await Task.detached(priority: .userInitiated) { Self.calendarAccounts() }.value
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let hidden = Set(appState.settingsManager.meetingTimelineHiddenEventIDs)
        let events = await source.calendarEvents(from: start, to: end)
            .filter { !$0.isHidden(in: hidden) && $0.endDate > $0.startDate }
        return CalendarState(status: status, accounts: accounts, eventsToday: events.count)
    }

    nonisolated static func calendarAccounts() -> [CalendarAccount] {
        let store = EKEventStore()
        let grouped = Dictionary(grouping: store.calendars(for: .event)) { $0.source?.title ?? "On My Mac" }
        return grouped.map { title, calendars in
            let source = calendars.first?.source
            let lower = title.lowercased()
            let kind: String
            if lower.contains("google") || lower.contains("gmail") || lower.hasSuffix("@googlemail.com") || calendars.contains(where: { ($0.source?.sourceIdentifier ?? "").contains("google") }) {
                kind = "google"
            } else if source?.sourceType == .exchange || lower.contains("exchange") || lower.contains("outlook") {
                kind = "exchange"
            } else if lower.contains("icloud") {
                kind = "icloud"
            } else if source?.sourceType == .local {
                kind = "local"
            } else {
                kind = "other"
            }
            return CalendarAccount(title: title, kind: kind, calendars: calendars.count)
        }
        .sorted { $0.calendars == $1.calendars ? $0.title < $1.title : $0.calendars > $1.calendars }
    }

    /// Asks macOS for calendar access. After a "Don't Allow", macOS won't ask
    /// again, so this opens Privacy & Security › Calendars instead.
    func connectCalendar() async throws -> CalendarState {
        let appState = try requireAppState()
        let source = appState.calendarHintSource
        switch source.authorizationStatus {
        case .authorized:
            break
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            _ = await source.requestAuthorizationIfNeeded(userInitiated: true)
        case .denied:
            Self.openCalendarPrivacySettings()
        }
        if source.authorizationStatus == .authorized {
            await appState.refreshMeetingCalendarAfterAuthorization()
        }
        return try await calendarState()
    }

    static func openCalendarPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// System Settings › Internet Accounts, where a Google account adds its calendars.
    static func openInternetAccounts() {
        let urls = [
            "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension",
            "x-apple.systempreferences:com.apple.preferences.internetaccounts",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }
}
