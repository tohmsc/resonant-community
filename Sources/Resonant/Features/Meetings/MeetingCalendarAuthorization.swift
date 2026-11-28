import Foundation

/// Calendar refreshes only inspect permission. Prompting is reserved for an
/// explicit connection/setup action: EventKit can return false while its
/// status stays undetermined and emits another store-change notification.
@MainActor
final class MeetingCalendarAuthorization {
    private let readStatus: () -> MeetingCalendarAuthorizationStatus
    private let requestAccess: () async -> Bool
    private var requestTask: Task<Bool, Never>?

    init(
        readStatus: @escaping () -> MeetingCalendarAuthorizationStatus,
        requestAccess: @escaping () async -> Bool
    ) {
        self.readStatus = readStatus
        self.requestAccess = requestAccess
    }

    var status: MeetingCalendarAuthorizationStatus { readStatus() }

    func requestIfNeeded(userInitiated: Bool = false) async -> Bool {
        // A passive refresh must neither open a prompt nor wait for one.
        guard userInitiated else { return status == .authorized }
        if let requestTask { return await requestTask.value }
        switch status {
        case .authorized: return true
        case .denied: return false
        case .notDetermined:
            let task = Task { await requestAccess() }
            requestTask = task
            let granted = await task.value
            requestTask = nil
            return granted
        }
    }
}
