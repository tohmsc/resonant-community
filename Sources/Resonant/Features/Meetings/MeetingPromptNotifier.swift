import AppKit
import Foundation
import UserNotifications

@MainActor
final class MeetingPromptNotifier {

    /// Whether the detected-meeting prompt can still be pending or shown, so
    /// a clear that has nothing to remove skips the round trip.
    struct PromptPresence {
        /// Starts true: a prompt can outlive the launch that posted it.
        private(set) var mayBePresent = true
        /// Lets a delivery notice a clear that arrived while it was suspended.
        private(set) var clearCount = 0

        mutating func posted() {
            mayBePresent = true
        }

        /// Returns whether there may be a prompt to remove.
        mutating func clear() -> Bool {
            clearCount += 1
            defer { mayBePresent = false }
            return mayBePresent
        }
    }

    nonisolated static let categoryIdentifier = "meeting_detected_prompt"
    nonisolated static let rejoinCategoryIdentifier = "meeting_rejoin_prompt"
    nonisolated static let requestIdentifier = "meeting_detected_prompt_request"
    nonisolated static let startRecordingActionIdentifier = "meeting_detected_start_recording"
    nonisolated static let startNewRecordingActionIdentifier = "meeting_detected_start_new"
    nonisolated static let skipPromptActionIdentifier = "meeting_detected_skip"
    nonisolated static let calendarPromptCategoryIdentifier = "meeting_calendar_prompt"
    nonisolated static let calendarPromptRequestPrefix = "meeting_calendar_prompt_request_"
    nonisolated static let calendarPromptOpenCallAndStartActionIdentifier = "meeting_calendar_open_call_start_notes"
    nonisolated static let calendarPromptOpenCallOnlyActionIdentifier = "meeting_calendar_open_call_only"
    nonisolated static let calendarPromptSkipActionIdentifier = "meeting_calendar_skip"
    nonisolated static let userInfoBundleIDKey = "meeting_bundle_id"
    nonisolated static let userInfoAppNameKey = "meeting_app_name"
    nonisolated static let userInfoWindowTitleKey = "meeting_window_title"
    nonisolated static let userInfoBrowserURLKey = "meeting_browser_url"
    nonisolated static let userInfoCalendarTitleKey = "meeting_calendar_title"
    nonisolated static let userInfoCalendarIDKey = "meeting_calendar_id"
    nonisolated static let userInfoCalendarStartDateKey = "meeting_calendar_start_date"
    nonisolated static let userInfoCalendarEndDateKey = "meeting_calendar_end_date"
    nonisolated static let userInfoCalendarURLKey = "meeting_calendar_url"
    nonisolated static let userInfoCalendarNameKey = "meeting_calendar_name"
    nonisolated static let userInfoOrganizerNameKey = "meeting_organizer_name"
    nonisolated static let userInfoAttendeeNamesKey = "meeting_attendee_names"
    nonisolated static let userInfoAttendeeEmailsKey = "meeting_attendee_emails"
    nonisolated static let userInfoIsMicOnlyFallbackKey = "meeting_is_mic_only_fallback"
    nonisolated static let userInfoContinuingMeetingIDKey = "meeting_continuing_id"
    nonisolated static let calendarPromptLeadTime: TimeInterval = 90

    nonisolated private static let calendarPromptMinimumDelay: TimeInterval = 5
    nonisolated private static let maxScheduledCalendarPrompts = 24

    /// Removing notifications is a synchronous XPC round trip to the
    /// notification server, and on the main thread it stalled launch
    /// (APPLE-IOS-B6). The center is thread-safe, so removals run here, in
    /// the order they were requested.
    nonisolated private static let removalQueue = DispatchQueue(
        label: "com.resonance.resonant.meeting-prompt-notifier.removal",
        qos: .utility
    )

    private var promptPresence = PromptPresence()
    private var suppressedCalendarPromptDeadlines: [String: Date] = [:]
    private var terminationObserver: NSObjectProtocol?

    func configure() {
        guard AppRuntime.supportsUserNotifications else { return }
        observeTermination()

        let startAction = UNNotificationAction(
            identifier: Self.startRecordingActionIdentifier,
            title: "Start recording"
        )
        let skipAction = UNNotificationAction(
            identifier: Self.skipPromptActionIdentifier,
            title: "Not now"
        )
        let detectedCategory = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [startAction, skipAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let continueAction = UNNotificationAction(
            identifier: Self.startRecordingActionIdentifier,
            title: "Continue recording"
        )
        let startNewAction = UNNotificationAction(
            identifier: Self.startNewRecordingActionIdentifier,
            title: "Start new"
        )
        let rejoinCategory = UNNotificationCategory(
            identifier: Self.rejoinCategoryIdentifier,
            actions: [continueAction, startNewAction, skipAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let openCallAndStartAction = UNNotificationAction(
            identifier: Self.calendarPromptOpenCallAndStartActionIdentifier,
            title: "Open call & notes",
            options: [.foreground]
        )
        let openCallOnlyAction = UNNotificationAction(
            identifier: Self.calendarPromptOpenCallOnlyActionIdentifier,
            title: "Open call",
            options: [.foreground]
        )
        let skipCalendarPromptAction = UNNotificationAction(
            identifier: Self.calendarPromptSkipActionIdentifier,
            title: "Not now"
        )
        let calendarCategory = UNNotificationCategory(
            identifier: Self.calendarPromptCategoryIdentifier,
            actions: [openCallAndStartAction, openCallOnlyAction, skipCalendarPromptAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        // Single registration point: setNotificationCategories replaces the
        // whole set, so every category the app uses must be included here.
        UNUserNotificationCenter.current().setNotificationCategories([
            detectedCategory,
            rejoinCategory,
            calendarCategory,
            WordLearnPromptNotifier.category,
        ])
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        guard AppRuntime.supportsUserNotifications else { return false }

        let center = UNUserNotificationCenter.current()
        let settings = await notificationSettings(for: center)

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    func deliverPrompt(
        for meeting: MeetingContextDetector.DetectedMeeting,
        continuingMeetingID: UUID? = nil,
        continuingMeetingTitle: String? = nil,
        shouldContinue: (@MainActor () -> Bool)? = nil
    ) async {
        guard AppRuntime.supportsUserNotifications else { return }
        let clearCount = promptPresence.clearCount
        guard await requestAuthorizationIfNeeded() else { return }
        guard promptPresence.clearCount == clearCount, shouldContinue?() != false else { return }

        let content = UNMutableNotificationContent()
        var userInfo = Self.notificationUserInfo(for: meeting)
        if let continuingTitle = continuingMeetingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !continuingTitle.isEmpty {
            content.title = "Continue recording?"
            content.body = "Back in \"\(continuingTitle)\". Continue recording into the same meeting."
            content.categoryIdentifier = Self.rejoinCategoryIdentifier
        } else {
            content.title = "Record this meeting?"
            if let calendarTitle = meeting.calendarHint?.title.trimmingCharacters(in: .whitespacesAndNewlines),
               !calendarTitle.isEmpty {
                content.body = "\"\(calendarTitle)\" looks active. Start recording to capture notes and transcript."
            } else {
                content.body = "\(meeting.app.name) looks active. Start recording to capture notes and transcript."
            }
            content.categoryIdentifier = Self.categoryIdentifier
        }
        if let continuingMeetingID {
            userInfo[Self.userInfoContinuingMeetingIDKey] = continuingMeetingID.uuidString
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: Self.requestIdentifier,
            content: content,
            trigger: nil
        )

        let center = UNUserNotificationCenter.current()
        await Self.removeNotificationsAndWait(withIdentifiers: [Self.requestIdentifier])
        // The removal used to run synchronously right before the add, so a
        // clear could only arrive after the add, and won. Keep that: a clear
        // during authorization or removal cancels this prompt.
        guard promptPresence.clearCount == clearCount, shouldContinue?() != false else { return }
        promptPresence.posted()
        try? await center.add(request)
    }

    func scheduleCalendarPrompts(for events: [MeetingCalendarEvent], now: Date = Date()) async {
        guard AppRuntime.supportsUserNotifications else { return }
        guard await requestAuthorizationIfNeeded() else { return }

        let scheduledEntries = events
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate {
                    return lhs.startDate < rhs.startDate
                }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            .compactMap { event -> (event: MeetingCalendarEvent, request: UNNotificationRequest)? in
                guard let request = Self.calendarPromptRequest(for: event, now: now) else {
                    return nil
                }
                return (event, request)
            }
            .prefix(Self.maxScheduledCalendarPrompts)

        let desiredIdentifiers = Set(scheduledEntries.map(\.request.identifier))
        let center = UNUserNotificationCenter.current()
        let pendingRequests = await pendingNotificationRequests(from: center)
        let deliveredNotifications = await deliveredNotifications(from: center)
        let staleCalendarPromptIdentifiers = pendingRequests
            .map(\.identifier)
            + deliveredNotifications.map(\.request.identifier)
        let staleIdentifiers = staleCalendarPromptIdentifiers
            .filter(Self.isCalendarPromptIdentifier)
            .filter { !desiredIdentifiers.contains($0) }

        if !staleIdentifiers.isEmpty {
            await Self.removeNotificationsAndWait(withIdentifiers: staleIdentifiers)
        }

        guard !scheduledEntries.isEmpty else { return }

        let deliveredIdentifiers = Set(deliveredNotifications.map(\.request.identifier))
        let pendingIdentifiers = Set(pendingRequests.map(\.identifier))
        suppressedCalendarPromptDeadlines = suppressedCalendarPromptDeadlines.filter { $0.value > now }

        for entry in scheduledEntries {
            let identifier = entry.request.identifier
            suppressedCalendarPromptDeadlines = suppressedCalendarPromptDeadlines.filter { $0.value > now }
            let suppressedIdentifiers = Set(suppressedCalendarPromptDeadlines.keys)
            guard Self.shouldScheduleCalendarPromptRequest(
                identifier: identifier,
                eventStartDate: entry.event.startDate,
                pendingIdentifiers: pendingIdentifiers,
                deliveredIdentifiers: deliveredIdentifiers,
                suppressedIdentifiers: suppressedIdentifiers,
                now: now
            ) else {
                continue
            }
            try? await center.add(entry.request)
            if let deadline = suppressedCalendarPromptDeadlines[identifier], deadline > now {
                Self.removeNotifications(withIdentifiers: [identifier])
            }
        }
    }

    nonisolated static func shouldScheduleCalendarPromptRequest(
        identifier: String,
        eventStartDate: Date,
        pendingIdentifiers: Set<String>,
        deliveredIdentifiers: Set<String>,
        suppressedIdentifiers: Set<String> = [],
        now: Date = Date()
    ) -> Bool {
        if suppressedIdentifiers.contains(identifier) || deliveredIdentifiers.contains(identifier) {
            return false
        }
        if pendingIdentifiers.contains(identifier),
           eventStartDate.addingTimeInterval(-calendarPromptLeadTime) <= now {
            return false
        }
        return true
    }

    /// Launch and every meeting-detection sync call this; only the first call
    /// after a prompt went out has anything to remove.
    func clearPrompt() {
        guard AppRuntime.supportsUserNotifications else { return }
        guard promptPresence.clear() else { return }
        Self.removeNotifications(withIdentifiers: [Self.requestIdentifier])
    }

    func clearCalendarPrompt(for meeting: MeetingContextDetector.DetectedMeeting) {
        guard let hint = meeting.calendarHint else { return }

        let identifier = Self.calendarPromptRequestIdentifier(
            calendarEventID: hint.id,
            startDate: hint.startDate
        )
        suppressedCalendarPromptDeadlines[identifier] = max(
            hint.endDate,
            Date().addingTimeInterval(2 * 60 * 60)
        )
        guard AppRuntime.supportsUserNotifications else { return }
        Self.removeNotifications(withIdentifiers: [identifier])
    }

    func clearCalendarPrompts() {
        guard AppRuntime.supportsUserNotifications else { return }

        Task { [weak self] in
            guard let self else { return }
            let center = UNUserNotificationCenter.current()
            let requests = await self.pendingNotificationRequests(from: center)
            let delivered = await self.deliveredNotifications(from: center)
            let identifiers = (requests.map(\.identifier) + delivered.map(\.request.identifier))
                .filter(Self.isCalendarPromptIdentifier)
            Self.removeNotifications(withIdentifiers: identifiers)
        }
    }

    nonisolated static func isCalendarPromptIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(calendarPromptRequestPrefix)
    }

    nonisolated static func calendarPromptRequestIdentifier(for event: MeetingCalendarEvent) -> String {
        calendarPromptRequestIdentifier(calendarEventID: event.id, startDate: event.startDate)
    }

    nonisolated static func calendarPromptTriggerDate(
        for event: MeetingCalendarEvent,
        now: Date = Date()
    ) -> Date? {
        guard event.conferencingURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return nil
        }
        guard event.startDate > now else { return nil }

        let desiredTriggerDate = event.startDate.addingTimeInterval(-calendarPromptLeadTime)
        let minimumTriggerDate = now.addingTimeInterval(calendarPromptMinimumDelay)
        return max(desiredTriggerDate, minimumTriggerDate)
    }

    /// Queues removal of these notifications, pending and delivered.
    private nonisolated static func removeNotifications(
        withIdentifiers identifiers: [String],
        completion: (@Sendable () -> Void)? = nil
    ) {
        removalQueue.async {
            if !identifiers.isEmpty {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: identifiers)
                center.removeDeliveredNotifications(withIdentifiers: identifiers)
            }
            completion?()
        }
    }

    private nonisolated static func removeNotificationsAndWait(withIdentifiers identifiers: [String]) async {
        await withCheckedContinuation { continuation in
            removeNotifications(withIdentifiers: identifiers) { continuation.resume() }
        }
    }

    /// Quit calls `clearPrompt()` from `applicationWillTerminate`, and the
    /// process exits as soon as that returns. Finish queued removals first so
    /// a stale prompt can't outlive the app, whichever observer runs first.
    private func observeTermination() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // NSApplication posts this on the main thread, from `terminate(_:)`.
            MainActor.assumeIsolated {
                self?.finishRemovalsBeforeExit()
            }
        }
    }

    private func finishRemovalsBeforeExit() {
        if promptPresence.clear() {
            Self.removeNotifications(withIdentifiers: [Self.requestIdentifier])
        }
        Self.removalQueue.sync {}
    }

    private nonisolated static func calendarPromptRequestIdentifier(
        calendarEventID: String,
        startDate: Date
    ) -> String {
        let occurrenceKey = "\(calendarEventID)#\(Int(startDate.timeIntervalSince1970))"
        return calendarPromptRequestPrefix + sanitizedIdentifierComponent(occurrenceKey)
    }

    private nonisolated static func sanitizedIdentifierComponent(_ value: String) -> String {
        value.unicodeScalars
            .map { scalar in
                CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : "_"
            }
            .joined()
    }

    nonisolated static func notificationUserInfo(
        for meeting: MeetingContextDetector.DetectedMeeting
    ) -> [AnyHashable: Any] {
        [
            userInfoBundleIDKey: meeting.app.bundleID,
            userInfoAppNameKey: meeting.app.name,
            userInfoWindowTitleKey: meeting.windowTitle ?? "",
            userInfoBrowserURLKey: meeting.browserURL ?? "",
            userInfoCalendarTitleKey: meeting.calendarHint?.title ?? "",
            userInfoCalendarIDKey: meeting.calendarHint?.id ?? "",
            userInfoCalendarStartDateKey: meeting.calendarHint?.startDate.timeIntervalSince1970 ?? 0,
            userInfoCalendarEndDateKey: meeting.calendarHint?.endDate.timeIntervalSince1970 ?? 0,
            userInfoCalendarURLKey: meeting.calendarHint?.conferencingURL ?? "",
            userInfoCalendarNameKey: meeting.calendarHint?.calendarName ?? "",
            userInfoOrganizerNameKey: meeting.calendarHint?.organizerName ?? "",
            userInfoAttendeeNamesKey: meeting.calendarHint?.attendeeNames ?? [],
            userInfoAttendeeEmailsKey: meeting.calendarHint?.attendeeEmails ?? [],
            userInfoIsMicOnlyFallbackKey: meeting.isMicOnlyFallback,
        ]
    }

    nonisolated static func detectedMeeting(
        from userInfo: [AnyHashable: Any]
    ) -> MeetingContextDetector.DetectedMeeting? {
        guard let appName = userInfo[userInfoAppNameKey] as? String,
              let bundleID = userInfo[userInfoBundleIDKey] as? String
        else {
            return nil
        }

        let windowTitle =
            (userInfo[userInfoWindowTitleKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let browserURL =
            (userInfo[userInfoBrowserURLKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let calendarTitle =
            (userInfo[userInfoCalendarTitleKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let calendarID =
            (userInfo[userInfoCalendarIDKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let calendarStartTime =
            userInfo[userInfoCalendarStartDateKey] as? Double
        let calendarEndTime =
            userInfo[userInfoCalendarEndDateKey] as? Double
        let calendarURL =
            (userInfo[userInfoCalendarURLKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let calendarName =
            (userInfo[userInfoCalendarNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let organizerName =
            (userInfo[userInfoOrganizerNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let attendeeNames =
            userInfo[userInfoAttendeeNamesKey] as? [String] ?? []
        let attendeeEmails =
            userInfo[userInfoAttendeeEmailsKey] as? [String] ?? []
        let isMicOnlyFallback =
            (userInfo[userInfoIsMicOnlyFallbackKey] as? Bool) ?? false

        let calendarHint: MeetingCalendarHint?
        if let calendarTitle, !calendarTitle.isEmpty,
           let calendarStartTime, let calendarEndTime {
            let resolvedCalendarID = (calendarID?.isEmpty == false ? calendarID : nil) ?? UUID().uuidString
            calendarHint = MeetingCalendarHint(
                id: resolvedCalendarID,
                title: calendarTitle,
                startDate: Date(timeIntervalSince1970: calendarStartTime),
                endDate: Date(timeIntervalSince1970: calendarEndTime),
                organizerName: organizerName?.isEmpty == false ? organizerName : nil,
                attendeeNames: attendeeNames,
                attendeeEmails: attendeeEmails,
                conferencingURL: calendarURL?.isEmpty == false ? calendarURL : nil,
                calendarName: calendarName?.isEmpty == false ? calendarName : nil,
                searchableText: [calendarTitle.lowercased(), calendarURL?.lowercased()]
                    .compactMap { $0 }
                    .joined(separator: " ")
            )
        } else {
            calendarHint = nil
        }

        return MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: bundleID, name: appName),
            windowTitle: windowTitle?.isEmpty == false ? windowTitle : nil,
            browserURL: browserURL?.isEmpty == false ? browserURL : nil,
            calendarHint: calendarHint,
            autoStartEligible: false,
            isMicOnlyFallback: isMicOnlyFallback
        )
    }

    private nonisolated static func calendarPromptRequest(
        for event: MeetingCalendarEvent,
        now: Date
    ) -> UNNotificationRequest? {
        guard let triggerDate = calendarPromptTriggerDate(for: event, now: now) else {
            return nil
        }

        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: event.title,
            browserURL: event.conferencingURL,
            calendarHint: event.hint,
            autoStartEligible: false
        )

        let content = UNMutableNotificationContent()
        content.title = "\(event.title) starts soon"
        content.body = "Open the call and start live notes with transcript."
        content.categoryIdentifier = calendarPromptCategoryIdentifier
        content.userInfo = notificationUserInfo(for: meeting)

        let delay = max(calendarPromptMinimumDelay, triggerDate.timeIntervalSince(now))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        return UNNotificationRequest(
            identifier: calendarPromptRequestIdentifier(for: event),
            content: content,
            trigger: trigger
        )
    }

    private func pendingNotificationRequests(from center: UNUserNotificationCenter) async -> [UNNotificationRequest] {
        await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                continuation.resume(returning: requests)
            }
        }
    }

    private func deliveredNotifications(from center: UNUserNotificationCenter) async -> [UNNotification] {
        await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications)
            }
        }
    }

    private func notificationSettings(for center: UNUserNotificationCenter) async -> UNNotificationSettings {
        await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings)
            }
        }
    }
}
