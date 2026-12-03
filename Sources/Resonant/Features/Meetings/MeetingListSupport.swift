import Foundation
import SwiftData

/// Pure query, selection, and calendar refresh disposition helpers for meeting lists.
enum MeetingListSupport {

    enum CalendarRefreshDisposition: Equatable, Sendable {
        case apply
        case clear
        case ignoreStale
    }

    static var archivedMeetingsDescriptor: FetchDescriptor<MeetingEntry> {
        var descriptor = archivedMeetingIDsDescriptor
        descriptor.sortBy = [SortDescriptor(\.startedAt, order: .reverse)]
        return descriptor
    }

    private static var archivedMeetingIDsDescriptor: FetchDescriptor<MeetingEntry> {
        FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.activeJSONLPath == nil })
    }

    @MainActor
    static func archivedMeetingIDs(in context: ModelContext?) -> Set<PersistentIdentifier>? {
        (try? context?.fetchIdentifiers(archivedMeetingIDsDescriptor)).map(Set.init)
    }

    @MainActor
    static func listableMeetings(
        _ meetings: [MeetingEntry],
        liveIDs: Set<PersistentIdentifier>?
    ) -> [MeetingEntry] {
        meetings.filter { meeting in
            !meeting.isDeleted
                && meeting.modelContext != nil
                && liveIDs?.contains(meeting.persistentModelID) != false
        }
    }

    static func resolvedSelectedTimelineItem(
        selectedItemID: String?,
        filteredItems: [MeetingTimelineItem]
    ) -> MeetingTimelineItem? {
        guard let selectedItemID else { return nil }
        return filteredItems.first { $0.id == selectedItemID }
    }

    static func calendarRefreshDisposition(
        requestGeneration: UInt64,
        latestGeneration: UInt64,
        hintsEnabled: Bool,
        authorizationStatus: MeetingCalendarAuthorizationStatus
    ) -> CalendarRefreshDisposition {
        guard hintsEnabled && authorizationStatus == .authorized else {
            return .clear
        }
        return requestGeneration == latestGeneration ? .apply : .ignoreStale
    }

    static func shouldApplyCalendarRefreshResult(
        requestGeneration: UInt64,
        latestGeneration: UInt64,
        hintsEnabled: Bool,
        authorizationStatus: MeetingCalendarAuthorizationStatus
    ) -> Bool {
        calendarRefreshDisposition(
            requestGeneration: requestGeneration,
            latestGeneration: latestGeneration,
            hintsEnabled: hintsEnabled,
            authorizationStatus: authorizationStatus
        ) == .apply
    }

    static func reconciledSelectionID(
        currentSelectedItemID: String?,
        filteredItemIDs: [String],
        promotedItemIDByOriginatingID: [String: String] = [:]
    ) -> String? {
        if let currentSelectedItemID,
           let promotedID = promotedItemIDByOriginatingID[currentSelectedItemID],
           filteredItemIDs.contains(promotedID) {
            return promotedID
        }
        if let currentSelectedItemID, filteredItemIDs.contains(currentSelectedItemID) {
            return currentSelectedItemID
        }
        return filteredItemIDs.first
    }
}
